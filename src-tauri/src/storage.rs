//! 存储层 v3：索引 + 单条文件 + 外置图片
//!
//! 数据目录布局：
//! ```text
//! index.json            元数据（文件夹树 + 每条待办/笔记的元数据），体积很小
//! index.json.bak        上一次的索引备份
//! items/todo/<id>.html  单条待办正文
//! items/note/<id>.html  单条笔记正文
//! images/<hash>.<ext>   外置图片（内容寻址，同图天然去重）
//! data.json             v2 旧库，首次迁移后改名 data.v2-backup.json
//! ```
//!
//! 为什么不用单一大 JSON（v2）：
//! - v2 每次保存都重写整库，库到几十 MB 时每次改动都要几百毫秒到几秒；
//! - 图片以 base64 内嵌在正文里，体积膨胀约 1.33 倍，还让单篇正文变得巨大。
//! v3 只写「改动的那一条」和很小的 index.json，图片跑独立文件，HTML 里只留
//! `jotter-img://<name>` 标记（由前端换成自定义协议 URL 显示）。
//!
//! 写入方式沿用分块 IPC（Windows 下 WebView2 自定义协议请求体约 2MB 上限）：
//! begin -> append(多块) -> commit，写临时文件后原子替换，绝不留下半截文件。

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use base64::Engine as _;
use serde::Serialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use tauri::{Manager, State};

/// 单次写入分块的安全上限（字符数）。前端按 96k 切块，这里只做兜底防御。
const MAX_CHUNK_CHARS: usize = 1_000_000;
const INDEX_FILE: &str = "index.json";
const INDEX_BAK: &str = "index.json.bak";
const ITEMS_DIR: &str = "items";
const IMAGES_DIR: &str = "images";
/// 一次性修复标记：早期版本曾把 base64 文本当成图片字节落盘
const IMAGES_REPAIRED: &str = ".images-repaired";
const STORE_VERSION: u32 = 3;

// ---------- 路径 ----------

/// 数据目录：默认 %APPDATA%\Jotter_xiaoji；可用 JOTTER_DATA_DIR 覆盖（便携 / 测试）
pub fn data_dir(app: &tauri::AppHandle) -> Result<PathBuf, String> {
    let dir = match std::env::var("JOTTER_DATA_DIR") {
        Ok(custom) if !custom.trim().is_empty() => PathBuf::from(custom.trim()),
        _ => app
            .path()
            .data_dir()
            .map_err(|e| format!("无法定位应用数据目录: {e}"))?
            .join("Jotter_xiaoji"),
    };
    fs::create_dir_all(&dir).map_err(|e| format!("无法创建数据目录: {e}"))?;
    Ok(dir)
}

/// 旧版本数据目录（旧 identifier 时代），仅用于首次迁移
fn legacy_data_file(app: &tauri::AppHandle) -> Option<PathBuf> {
    let base = app.path().data_dir().ok()?;
    Some(base.join("com.zhuaf.sticky-notes").join("data.json"))
}

fn validate_kind(kind: &str) -> Result<(), String> {
    if kind == "todo" || kind == "note" {
        Ok(())
    } else {
        Err("非法的条目类型".to_string())
    }
}

/// 条目 id 只允许字母数字和短横线，避免任何路径穿越
fn validate_id(id: &str) -> Result<(), String> {
    if !id.is_empty()
        && id.len() <= 128
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        Ok(())
    } else {
        Err("非法的条目 id".to_string())
    }
}

fn validate_image_name(name: &str) -> Result<(), String> {
    let ok = !name.is_empty()
        && name.len() <= 128
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_')
        && !name.contains("..")
        && name.contains('.');
    if ok {
        Ok(())
    } else {
        Err("非法的图片名".to_string())
    }
}

fn item_path(dir: &Path, kind: &str, id: &str) -> PathBuf {
    dir.join(ITEMS_DIR).join(kind).join(format!("{id}.html"))
}

/// 读取并校验 JSON；缺失 / 空 / 非法返回 None（会剥掉 BOM）
fn read_valid(path: &Path) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    let text = text.strip_prefix('\u{feff}').unwrap_or(&text).to_string();
    if text.trim().is_empty() {
        return None;
    }
    match serde_json::from_str::<Value>(&text) {
        Ok(_) => Some(text),
        Err(_) => None,
    }
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("创建目录失败: {e}"))?;
    }
    let tmp = path.with_extension(format!(
        "{}.tmp",
        path.extension().and_then(|e| e.to_str()).unwrap_or("dat")
    ));
    fs::write(&tmp, bytes).map_err(|e| format!("写入临时文件失败: {e}"))?;
    fs::rename(&tmp, path).map_err(|e| format!("替换文件失败: {e}"))
}

fn empty_index() -> String {
    json!({
        "version": STORE_VERSION,
        "todos": [],
        "notes": [],
        "folders": [],
    })
    .to_string()
}

/// 判断一段字节是否像「base64 文本」，并能解码出真实图片
fn decode_if_base64_image(bytes: &[u8]) -> Option<Vec<u8>> {
    if bytes.is_empty() || bytes.len() % 4 != 0 {
        return None;
    }
    // 必须全是 base64 字符（允许结尾换行空白）
    if !bytes
        .iter()
        .all(|b| matches!(b, b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'+' | b'/' | b'=' | b'\r' | b'\n'))
    {
        return None;
    }
    let text = std::str::from_utf8(bytes).ok()?;
    let decoded = base64::engine::general_purpose::STANDARD
        .decode(text.trim())
        .ok()?;
    let magic_ok = decoded.starts_with(&[0x89, b'P', b'N', b'G'])
        || decoded.starts_with(&[0xFF, 0xD8, 0xFF])
        || decoded.starts_with(b"GIF8")
        || (decoded.len() > 12 && &decoded[0..4] == b"RIFF" && &decoded[8..12] == b"WEBP")
        || decoded.starts_with(b"BM");
    if magic_ok {
        Some(decoded)
    } else {
        None
    }
}

/// 一次性修复：把历史上被误存成 base64 文本的图片文件解码回真实字节。
/// 文件名保持不变（正文引用的是这个名字），所以修完图片就能正常显示了。
fn repair_base64_images(dir: &Path) -> u32 {
    let images = dir.join(IMAGES_DIR);
    let marker = dir.join(IMAGES_REPAIRED);
    if marker.exists() || !images.exists() {
        return 0;
    }
    let mut fixed = 0u32;
    if let Ok(entries) = fs::read_dir(&images) {
        for entry in entries.flatten() {
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with('.') || !path.is_file() {
                continue;
            }
            let Ok(bytes) = fs::read(&path) else { continue };
            if let Some(decoded) = decode_if_base64_image(&bytes) {
                if write_atomic(&path, &decoded).is_ok() {
                    fixed += 1;
                }
            }
        }
    }
    let _ = fs::write(&marker, fixed.to_string());
    fixed
}

// ---------- 读取 ----------

#[derive(Serialize)]
pub struct ItemContent {
    pub kind: String,
    pub id: String,
    pub content: String,
}

#[derive(Serialize)]
pub struct StorePayload {
    /// 索引 JSON 原文（前端直接 JSON.parse）
    pub index: String,
    /// 每条正文；索引里有但文件缺失的条目会返回空内容并带 warning
    pub items: Vec<ItemContent>,
    /// 本次是否由旧版 data.json 迁移而来
    pub migrated: bool,
    pub warning: String,
}

fn load_store_at(dir: &Path) -> Result<StorePayload, String> {
    // 早前版本把图片存成了 base64 文本，这里一次性修回真实字节
    let repaired = repair_base64_images(dir);
    if let Some(index) = read_valid(&dir.join(INDEX_FILE)) {
        let mut warning = String::new();
        if repaired > 0 {
            warning = format!("已修复 {repaired} 张历史图片");
        }
        let items = read_items(dir, &index, &mut warning)?;
        return Ok(StorePayload {
            index,
            items,
            migrated: false,
            warning,
        });
    }
    // 旧版单文件
    if let Some(raw) = read_valid(&dir.join("data.json")) {
        return migrate_v2_at(dir, &raw);
    }
    Ok(StorePayload {
        index: empty_index(),
        items: Vec::new(),
        migrated: false,
        warning: String::new(),
    })
}

fn read_items(dir: &Path, index: &str, warning: &mut String) -> Result<Vec<ItemContent>, String> {
    let value: Value = serde_json::from_str(index).map_err(|e| format!("索引格式错误: {e}"))?;
    let mut out = Vec::new();
    let mut missing = 0usize;
    for (kind, field) in [("todo", "todos"), ("note", "notes")] {
        let Some(list) = value[field].as_array() else {
            continue;
        };
        for item in list {
            let Some(id) = item["id"].as_str() else { continue };
            if validate_id(id).is_err() {
                continue;
            }
            let path = item_path(dir, kind, id);
            let content = match fs::read_to_string(&path) {
                Ok(text) => text,
                Err(_) => {
                    missing += 1;
                    String::new()
                }
            };
            out.push(ItemContent {
                kind: kind.to_string(),
                id: id.to_string(),
                content,
            });
        }
    }
    if missing > 0 {
        *warning = format!("有 {missing} 条内容文件缺失，已按空白处理");
    }
    Ok(out)
}

// ---------- v2 -> v3 迁移 ----------

fn num_or(value: &Value, key: &str, fallback: i64) -> i64 {
    value[key]
        .as_i64()
        .or_else(|| value[key].as_f64().map(|f| f as i64))
        .unwrap_or(fallback)
}

fn migrate_v2_at(dir: &Path, raw: &str) -> Result<StorePayload, String> {
    let value: Value = serde_json::from_str(raw).map_err(|e| format!("旧数据解析失败: {e}"))?;
    let now = now_ms();
    let images = dir.join(IMAGES_DIR);
    fs::create_dir_all(&images).map_err(|e| format!("创建图片目录失败: {e}"))?;

    // 1) 文件夹：补齐 parentId / order，并修正非法层级
    let mut folders: Vec<Value> = Vec::new();
    let mut folder_kind: HashMap<String, String> = HashMap::new();
    if let Some(list) = value["folders"].as_array() {
        for (i, f) in list.iter().enumerate() {
            let Some(id) = f["id"].as_str() else { continue };
            let kind = match f["kind"].as_str() {
                Some("todo") => "todo",
                Some("note") => "note",
                _ => continue,
            };
            folder_kind.insert(id.to_string(), kind.to_string());
            folders.push(json!({
                "id": id,
                "name": f["name"].as_str().unwrap_or("文件夹"),
                "kind": kind,
                "parentId": f["parentId"].as_str(),
                "order": f["order"].as_i64().unwrap_or(i as i64),
                "createdAt": num_or(f, "createdAt", now),
            }));
        }
    }
    // 只保留「父级存在 + 同类型 + 父级本身是顶层」的关系
    let top_ids: HashSet<String> = folders
        .iter()
        .filter(|f| f["parentId"].is_null())
        .filter_map(|f| f["id"].as_str().map(|s| s.to_string()))
        .collect();
    for f in folders.iter_mut() {
        if let Some(parent) = f["parentId"].as_str().map(|s| s.to_string()) {
            let ok = top_ids.contains(&parent)
                && folder_kind.get(&parent) == f["kind"].as_str().map(|s| s.to_string()).as_ref();
            if !ok {
                f["parentId"] = Value::Null;
            }
        }
    }

    // 2) 条目：抽图片 -> 写正文文件 -> 收集元数据
    let mut items: Vec<ItemContent> = Vec::new();
    let mut todo_meta: Vec<Value> = Vec::new();
    let mut note_meta: Vec<Value> = Vec::new();
    let mut extracted = 0usize;

    for (kind, field) in [("todo", "todos"), ("note", "notes")] {
        let Some(list) = value[field].as_array() else {
            continue;
        };
        for (idx, item) in list.iter().enumerate() {
            let id = item["id"]
                .as_str()
                .map(|s| s.to_string())
                .unwrap_or_else(|| format!("{kind}-{idx}-{}", now));
            let id = if validate_id(&id).is_ok() {
                id
            } else {
                format!("{kind}-{idx}-{}", now)
            };
            let raw_content = item["content"].as_str().unwrap_or("");
            let (content, n) = extract_images(raw_content, &images)?;
            extracted += n;
            if let Err(e) = write_atomic(&item_path(dir, kind, &id), content.as_bytes()) {
                return Err(format!("写入条目失败: {e}"));
            }
            // folderId 必须指向同类型且存在的文件夹
            let folder_id = item["folderId"]
                .as_str()
                .filter(|f| folder_kind.get(*f).map(|k| k == kind).unwrap_or(false));
            let created = num_or(item, "createdAt", now);
            let updated = num_or(item, "updatedAt", created);
            let meta = if kind == "todo" {
                let status = match item["status"].as_str() {
                    Some("active") => "active",
                    Some("done") => "done",
                    Some("pending") => "pending",
                    _ => {
                        if item["completed"].as_bool().unwrap_or(false) {
                            "done"
                        } else {
                            "pending"
                        }
                    }
                };
                json!({
                    "id": id,
                    "title": item["title"].as_str().unwrap_or(""),
                    "folderId": folder_id,
                    "status": status,
                    "dueAt": item["dueAt"].as_i64(),
                    "order": item["order"].as_i64(),
                    "createdAt": created,
                    "updatedAt": updated,
                })
            } else {
                json!({
                    "id": id,
                    "title": item["title"].as_str().unwrap_or(""),
                    "folderId": folder_id,
                    "order": item["order"].as_i64(),
                    "createdAt": created,
                    "updatedAt": updated,
                })
            };
            if kind == "todo" {
                todo_meta.push(meta);
            } else {
                note_meta.push(meta);
            }
            items.push(ItemContent {
                kind: kind.to_string(),
                id,
                content,
            });
        }
    }

    // 3) 写索引
    let index = json!({
        "version": STORE_VERSION,
        "todos": todo_meta,
        "notes": note_meta,
        "folders": folders,
    })
    .to_string();
    write_atomic(&dir.join(INDEX_FILE), index.as_bytes())?;

    // 4) 旧库改名留档
    let old = dir.join("data.json");
    if old.exists() {
        let _ = fs::rename(&old, dir.join("data.v2-backup.json"));
    }

    let warning = if extracted > 0 {
        format!("已从旧版数据迁移（{extracted} 张内嵌图片已转为外部文件）")
    } else {
        "已从旧版数据迁移到新的分文件存储".to_string()
    };
    Ok(StorePayload {
        index,
        items,
        migrated: true,
        warning,
    })
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn ext_of_mime(mime: &str) -> &'static str {
    match mime.trim().to_ascii_lowercase().as_str() {
        "image/jpeg" | "image/jpg" => "jpg",
        "image/webp" => "webp",
        "image/gif" => "gif",
        "image/svg+xml" => "svg",
        "image/bmp" => "bmp",
        _ => "png",
    }
}

fn hash_name(bytes: &[u8], ext: &str) -> String {
    let digest = Sha256::digest(bytes);
    let mut hex = String::with_capacity(32);
    for b in digest.iter().take(16) {
        hex.push_str(&format!("{b:02x}"));
    }
    format!("{hex}.{ext}")
}

/// 把正文里 `src="data:image/...;base64,..."` 抽成图片文件，替换为 `jotter-img://<name>`
fn extract_images(content: &str, images: &Path) -> Result<(String, usize), String> {
    const MARK: &str = "data:image/";
    let mut out = String::with_capacity(content.len());
    let mut pos = 0usize;
    let mut count = 0usize;

    while let Some(rel) = content[pos..].find(MARK) {
        let start = pos + rel;
        let Some(semi_rel) = content[start..].find(';') else {
            break;
        };
        let semi = start + semi_rel;
        let mime = &content[start + 5..semi];
        if !content[semi..].starts_with(";base64,") {
            pos = semi + 1;
            continue;
        }
        let data_start = semi + 8;
        let Some(end_rel) = content[data_start..].find('"') else {
            break;
        };
        let data_end = data_start + end_rel;
        let b64 = content[data_start..data_end].trim();
        // 属性起点必须在本轮已拷贝范围之后
        let attr_start = match content[..start].rfind("src=\"") {
            Some(p) if p >= pos => p,
            _ => {
                pos = data_end + 1;
                continue;
            }
        };
        let bytes = match base64::engine::general_purpose::STANDARD.decode(b64) {
            Ok(b) if !b.is_empty() => b,
            _ => {
                pos = data_end + 1;
                continue;
            }
        };
        let name = hash_name(&bytes, ext_of_mime(mime));
        write_atomic(&images.join(&name), &bytes)?;
        out.push_str(&content[pos..attr_start]);
        out.push_str(&format!("src=\"jotter-img://{name}\""));
        pos = data_end + 1;
        count += 1;
    }
    out.push_str(&content[pos..]);
    Ok((out, count))
}

// ---------- 写入会话 ----------

enum Target {
    Index,
    Item(String, String),
    Image(String),
}

struct Pending {
    tmp: PathBuf,
    target: Target,
    writer: BufWriter<fs::File>,
}

#[derive(Default)]
pub struct WriteState(Mutex<Option<Pending>>);

fn parse_target(target: &str) -> Result<Target, String> {
    let parts: Vec<&str> = target.split(':').collect();
    match parts.as_slice() {
        ["index"] => Ok(Target::Index),
        ["item", kind, id] => {
            validate_kind(kind)?;
            validate_id(id)?;
            Ok(Target::Item(kind.to_string(), id.to_string()))
        }
        ["image", ext] => {
            let ext = ext.to_ascii_lowercase();
            let ok = matches!(ext.as_str(), "png" | "jpg" | "jpeg" | "webp" | "gif" | "svg" | "bmp");
            if !ok {
                return Err("不支持的图片格式".to_string());
            }
            Ok(Target::Image(if ext == "jpeg" {
                "jpg".to_string()
            } else {
                ext
            }))
        }
        _ => Err(format!("未知的写入目标: {target}")),
    }
}

#[tauri::command]
pub fn write_begin(
    app: tauri::AppHandle,
    state: State<'_, WriteState>,
    target: String,
) -> Result<(), String> {
    let dir = data_dir(&app)?;
    let parsed = parse_target(&target)?;
    let tmp = match &parsed {
        Target::Index => dir.join(".index.json.tmp"),
        Target::Item(kind, id) => {
            let sub = dir.join(ITEMS_DIR).join(kind);
            fs::create_dir_all(&sub).map_err(|e| format!("创建目录失败: {e}"))?;
            sub.join(format!(".{id}.tmp"))
        }
        Target::Image(_) => {
            let sub = dir.join(IMAGES_DIR);
            fs::create_dir_all(&sub).map_err(|e| format!("创建目录失败: {e}"))?;
            sub.join(".upload.tmp")
        }
    };
    let mut guard = state.0.lock().map_err(|_| "写入状态异常".to_string())?;
    if let Some(stale) = guard.take() {
        drop(stale);
    }
    let file = fs::File::create(&tmp).map_err(|e| format!("创建临时文件失败: {e}"))?;
    *guard = Some(Pending {
        tmp,
        target: parsed,
        writer: BufWriter::with_capacity(128 * 1024, file),
    });
    Ok(())
}

#[tauri::command]
pub fn write_append(state: State<'_, WriteState>, chunk: String) -> Result<(), String> {
    if chunk.len() > MAX_CHUNK_CHARS {
        return Err("单次写入分块过大".to_string());
    }
    let mut guard = state.0.lock().map_err(|_| "写入状态异常".to_string())?;
    let pending = guard.as_mut().ok_or("写入会话尚未开始")?;
    pending
        .writer
        .write_all(chunk.as_bytes())
        .map_err(|e| format!("写入失败: {e}"))
}

#[tauri::command]
pub fn write_abort(state: State<'_, WriteState>) -> Result<(), String> {
    let mut guard = state.0.lock().map_err(|_| "写入状态异常".to_string())?;
    if let Some(pending) = guard.take() {
        let tmp = pending.tmp.clone();
        drop(pending);
        let _ = fs::remove_file(tmp);
    }
    Ok(())
}

/// 提交写入。图片写入返回最终文件名（内容寻址），其它返回空串。
#[tauri::command]
pub fn write_commit(app: tauri::AppHandle, state: State<'_, WriteState>) -> Result<String, String> {
    let dir = data_dir(&app)?;
    let pending = {
        let mut guard = state.0.lock().map_err(|_| "写入状态异常".to_string())?;
        guard.take().ok_or("写入会话尚未开始")?
    };
    commit_at(&dir, pending)
}

fn commit_at(dir: &Path, pending: Pending) -> Result<String, String> {
    let Pending {
        tmp,
        target,
        writer,
    } = pending;
    let mut writer = writer;
    writer.flush().map_err(|e| format!("刷新缓冲失败: {e}"))?;
    let file = writer
        .into_inner()
        .map_err(|_| "刷新写入缓冲失败".to_string())?;
    file.sync_all().map_err(|e| format!("同步磁盘失败: {e}"))?;
    drop(file);

    match target {
        Target::Index => {
            let text = fs::read_to_string(&tmp).map_err(|e| format!("读取临时文件失败: {e}"))?;
            if serde_json::from_str::<Value>(&text).is_err() {
                let _ = fs::remove_file(&tmp);
                return Err("索引数据校验失败，本次保存已取消（原数据未受影响）".to_string());
            }
            let index = dir.join(INDEX_FILE);
            let bak = dir.join(INDEX_BAK);
            if index.exists() {
                let _ = fs::rename(&index, &bak);
            }
            if let Err(e) = fs::rename(&tmp, &index) {
                // 替换失败就把备份还原，别让索引消失
                let _ = fs::rename(&bak, &index);
                return Err(format!("替换索引失败: {e}"));
            }
            Ok(String::new())
        }
        Target::Item(kind, id) => {
            let dest = item_path(dir, &kind, &id);
            if let Some(parent) = dest.parent() {
                fs::create_dir_all(parent).map_err(|e| format!("创建目录失败: {e}"))?;
            }
            fs::rename(&tmp, &dest).map_err(|e| format!("保存条目失败: {e}"))?;
            Ok(String::new())
        }
        Target::Image(ext) => {
            // 前端按块送来的是 base64 文本，这里必须解码成真正的图片字节再落盘，
            // 否则文件里存的是一串 base64 字符，浏览器无法解码（表现为破图）。
            let text = fs::read_to_string(&tmp).map_err(|e| format!("读取图片数据失败: {e}"))?;
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(text.trim())
                .map_err(|e| format!("图片数据不是合法的 base64: {e}"))?;
            if bytes.is_empty() {
                let _ = fs::remove_file(&tmp);
                return Err("图片内容为空".to_string());
            }
            let name = hash_name(&bytes, &ext);
            let dest = dir.join(IMAGES_DIR).join(&name);
            // 注意：要写「解码后的字节」，不能直接把 base64 临时文件改名过去
            if !dest.exists() {
                write_atomic(&dest, &bytes)?;
            }
            let _ = fs::remove_file(&tmp);
            Ok(name)
        }
    }
}

// ---------- 其它命令 ----------

#[tauri::command]
pub fn load_store(app: tauri::AppHandle) -> Result<StorePayload, String> {
    let dir = data_dir(&app)?;
    // 首次启动：旧 identifier 目录里的 data.json 先拷进来再迁移
    if !dir.join(INDEX_FILE).exists() && !dir.join("data.json").exists() {
        if let Some(old) = legacy_data_file(&app) {
            if old.exists() && read_valid(&old).is_some() {
                let _ = fs::copy(&old, dir.join("data.json"));
            }
        }
    }
    load_store_at(&dir)
}

#[tauri::command]
pub fn item_delete(app: tauri::AppHandle, kind: String, id: String) -> Result<(), String> {
    validate_kind(&kind)?;
    validate_id(&id)?;
    let dir = data_dir(&app)?;
    let path = item_path(&dir, &kind, &id);
    if path.exists() {
        fs::remove_file(&path).map_err(|e| format!("删除条目文件失败: {e}"))?;
    }
    Ok(())
}

/// 读取图片原始字节（base64），供「完整复制（含图片）」内联用
#[tauri::command]
pub fn image_read(app: tauri::AppHandle, name: String) -> Result<String, String> {
    validate_image_name(&name)?;
    let dir = data_dir(&app)?;
    let bytes = fs::read(dir.join(IMAGES_DIR).join(&name)).map_err(|e| format!("读取图片失败: {e}"))?;
    Ok(base64::engine::general_purpose::STANDARD.encode(bytes))
}

// ---------- 自定义协议：把 images 目录暴露给 WebView ----------

fn mime_of_name(name: &str) -> &'static str {
    match name.rsplit('.').next().unwrap_or("").to_ascii_lowercase().as_str() {
        "jpg" | "jpeg" => "image/jpeg",
        "webp" => "image/webp",
        "gif" => "image/gif",
        "svg" => "image/svg+xml",
        "bmp" => "image/bmp",
        _ => "image/png",
    }
}

/// 处理 `jotterimg://` 请求：只允许 images 目录下的文件名，杜绝任意路径读取
pub fn serve_image(app: &tauri::AppHandle, path: &str) -> tauri::http::Response<Vec<u8>> {
    match data_dir(app) {
        Ok(dir) => serve_image_at(&dir, path),
        Err(_) => tauri::http::Response::builder()
            .status(500)
            .body(Vec::new())
            .unwrap_or_else(|_| tauri::http::Response::new(Vec::new())),
    }
}

fn serve_image_at(dir: &Path, path: &str) -> tauri::http::Response<Vec<u8>> {
    let name = path.trim_start_matches('/');
    // 排查图片显示问题时可用 JOTTER_DEBUG_IMAGES=1 启动，看是否真的走到这里
    if std::env::var_os("JOTTER_DEBUG_IMAGES").is_some() {
        eprintln!("[jotterimg] {name}");
    }
    let plain = |code: u16| {
        tauri::http::Response::builder()
            .status(code)
            .body(Vec::new())
            .unwrap_or_else(|_| tauri::http::Response::new(Vec::new()))
    };
    if validate_image_name(name).is_err() {
        return plain(400);
    }
    match fs::read(dir.join(IMAGES_DIR).join(name)) {
        Ok(bytes) => tauri::http::Response::builder()
            .status(200)
            .header("Content-Type", mime_of_name(name))
            // 文件名是内容哈希，可长期缓存
            .header("Cache-Control", "max-age=31536000, immutable")
            .body(bytes)
            .unwrap_or_else(|_| tauri::http::Response::new(Vec::new())),
        Err(_) => plain(404),
    }
}

/// 清理没有被任何正文引用的图片，返回删除数量
#[tauri::command]
pub fn images_gc(app: tauri::AppHandle, keep: Vec<String>) -> Result<u32, String> {
    let dir = data_dir(&app)?;
    let images = dir.join(IMAGES_DIR);
    if !images.exists() {
        return Ok(0);
    }
    let keep: HashSet<String> = keep.into_iter().collect();
    let mut removed = 0u32;
    let entries = fs::read_dir(&images).map_err(|e| format!("读取图片目录失败: {e}"))?;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with('.') || keep.contains(&name) {
            continue;
        }
        if fs::remove_file(entry.path()).is_ok() {
            removed += 1;
        }
    }
    Ok(removed)
}

/// 供「设置」面板展示数据目录
#[tauri::command]
pub fn data_path(app: tauri::AppHandle) -> Result<String, String> {
    data_dir(&app).map(|p| p.to_string_lossy().into_owned())
}

#[derive(Serialize)]
pub struct DataStats {
    pub path: String,
    /// 索引文件大小
    pub index_size: u64,
    /// 所有条目文件合计
    pub items_size: u64,
    /// 所有图片合计
    pub images_size: u64,
    pub item_count: u64,
    pub image_count: u64,
}

#[tauri::command]
pub fn data_stats(app: tauri::AppHandle) -> Result<DataStats, String> {
    let dir = data_dir(&app)?;
    let index_size = fs::metadata(dir.join(INDEX_FILE)).map(|m| m.len()).unwrap_or(0);

    let mut items_size = 0u64;
    let mut item_count = 0u64;
    let items_root = dir.join(ITEMS_DIR);
    if items_root.exists() {
        for kind in ["todo", "note"] {
            let sub = items_root.join(kind);
            if let Ok(rd) = fs::read_dir(&sub) {
                for e in rd.flatten() {
                    if e.path().extension().and_then(|x| x.to_str()) == Some("html") {
                        items_size += e.metadata().map(|m| m.len()).unwrap_or(0);
                        item_count += 1;
                    }
                }
            }
        }
    }

    let mut images_size = 0u64;
    let mut image_count = 0u64;
    let images = dir.join(IMAGES_DIR);
    if images.exists() {
        if let Ok(rd) = fs::read_dir(&images) {
            for e in rd.flatten() {
                let name = e.file_name().to_string_lossy().to_string();
                if name.starts_with('.') {
                    continue;
                }
                images_size += e.metadata().map(|m| m.len()).unwrap_or(0);
                image_count += 1;
            }
        }
    }

    Ok(DataStats {
        path: dir.to_string_lossy().into_owned(),
        index_size,
        items_size,
        images_size,
        item_count,
        image_count,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 测试沙箱放在 target/ 下：TEMP 目录在某些受限环境里不可写
    fn sandbox(name: &str) -> PathBuf {
        let base = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("test-tmp");
        let _ = fs::create_dir_all(&base);
        let dir = base.join(format!("{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        if let Err(e) = fs::create_dir_all(&dir) {
            panic!("建测试目录失败 dir={:?} err={e}", dir);
        }
        dir
    }

    fn write_all(dir: &Path, target: &str, data: &str) -> Result<String, String> {
        parse_target(target)?;
        // 直接构造 Pending，避免依赖 tauri::State
        let tmp = dir.join(".test.tmp");
        let file = fs::File::create(&tmp).unwrap();
        let mut writer = BufWriter::new(file);
        for chunk in data.as_bytes().chunks(96_000) {
            writer.write_all(chunk).unwrap();
        }
        let pending = Pending {
            tmp,
            target: parse_target(target).unwrap(),
            writer,
        };
        commit_at(dir, pending)
    }

    /// 单条正文分块写入后能读回，且字节一致
    #[test]
    fn item_roundtrip_large() {
        let dir = sandbox("item");
        let big = "长文本😀".repeat(200_000); // 约 2.6MB
        write_all(&dir, "item:note:n1", &big).unwrap();
        let back = fs::read_to_string(item_path(&dir, "note", "n1")).unwrap();
        assert_eq!(back.len(), big.len());
        assert_eq!(back, big);
        let _ = fs::remove_dir_all(&dir);
    }

    /// 非法索引不得覆盖旧索引
    #[test]
    fn invalid_index_is_rejected() {
        let dir = sandbox("index");
        let good = r#"{"version":3,"todos":[],"notes":[],"folders":[]}"#;
        write_atomic(&dir.join(INDEX_FILE), good.as_bytes()).unwrap();
        let err = write_all(&dir, "index", r#"{"version":3,"todos":[{"id":"#);
        assert!(err.is_err());
        assert_eq!(
            fs::read_to_string(dir.join(INDEX_FILE)).unwrap(),
            good
        );
        let _ = fs::remove_dir_all(&dir);
    }

    /// 图片写入按内容寻址去重，返回文件名；且必须解码成真实图片字节
    #[test]
    fn image_is_content_addressed() {
        let dir = sandbox("image");
        fs::create_dir_all(dir.join(IMAGES_DIR)).unwrap();
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg==";
        let n1 = write_all(&dir, "image:png", png).unwrap();
        let n2 = write_all(&dir, "image:png", png).unwrap();
        assert_eq!(n1, n2, "同样内容应得到同一个文件名");
        assert!(n1.ends_with(".png"));
        let bytes = fs::read(dir.join(IMAGES_DIR).join(&n1)).unwrap();
        // 必须是 PNG 魔数，而不是 base64 文本
        assert_eq!(&bytes[0..4], &[0x89, 0x50, 0x4E, 0x47], "落盘的应是解码后的图片字节");
        // 能按 base64 再读出来供「完整复制」内联
        let b64 = base64::engine::general_purpose::STANDARD.encode(&bytes);
        assert_eq!(b64, png);
        let _ = fs::remove_dir_all(&dir);
    }

    /// v2 单文件库迁移：拆成索引 + 条目文件，内嵌 base64 图片抽成文件
    #[test]
    fn migrate_v2_splits_and_extracts_images() {
        let dir = sandbox("migrate");
        fs::create_dir_all(dir.join(IMAGES_DIR)).unwrap();
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg==";
        let v2 = format!(
            r#"{{"todos":[{{"id":"t1","title":"待办","content":"<p>x</p>","completed":true,"folderId":"f1","createdAt":1}}],
"notes":[{{"id":"n1","title":"笔记","content":"<p>图</p><img src=\"data:image/png;base64,{png}\">","folderId":"f1","createdAt":2,"updatedAt":3}}],
"folders":[{{"id":"f1","name":"工作","kind":"todo","createdAt":1}},{{"id":"f2","name":"资料","kind":"note","createdAt":2}}]}}"#
        );
        write_atomic(&dir.join("data.json"), v2.as_bytes()).unwrap();

        let payload = load_store_at(&dir).unwrap();
        assert!(payload.migrated);
        assert_eq!(payload.items.len(), 2);
        let note = payload.items.iter().find(|i| i.id == "n1").unwrap();
        assert!(
            note.content.contains("jotter-img://"),
            "内嵌图片应替换为标记: {}",
            note.content
        );
        assert!(!note.content.contains("data:image/png;base64"));
        // 图片文件确实落盘
        let imgs = fs::read_dir(dir.join(IMAGES_DIR)).unwrap().count();
        assert_eq!(imgs, 1);
        // 索引可用且已规范化 status
        let index: Value = serde_json::from_str(&payload.index).unwrap();
        assert_eq!(index["todos"][0]["status"], "done");
        // 旧库改名留档
        assert!(!dir.join("data.json").exists());
        assert!(dir.join("data.v2-backup.json").exists());
        // 再次加载走新格式，不再迁移
        let again = load_store_at(&dir).unwrap();
        assert!(!again.migrated);
        assert_eq!(again.items.len(), 2);
        let _ = fs::remove_dir_all(&dir);
    }

    /// 非法 id 不能穿越目录
    #[test]
    fn rejects_path_traversal() {
        assert!(validate_id("../evil").is_err());
        assert!(validate_id("a/b").is_err());
        assert!(validate_id("ok-id_1").is_ok());
        assert!(validate_kind("todo").is_ok());
        assert!(validate_kind("hack").is_err());
        assert!(validate_image_name("../../x.png").is_err());
        assert!(validate_image_name("abcdef.png").is_ok());
    }

    /// jotterimg 协议：命中返回图片 + 正确 MIME，缺失 404，穿越 400
    #[test]
    fn serve_image_protocol() {
        let dir = sandbox("serve");
        fs::create_dir_all(dir.join(IMAGES_DIR)).unwrap();
        fs::write(dir.join(IMAGES_DIR).join("abc123.png"), b"\x89PNG-fake").unwrap();

        let ok = serve_image_at(&dir, "/abc123.png");
        assert_eq!(ok.status(), 200);
        assert_eq!(ok.headers().get("Content-Type").unwrap(), "image/png");
        assert_eq!(ok.body().as_slice(), b"\x89PNG-fake");

        assert_eq!(serve_image_at(&dir, "/missing.png").status(), 404);
        assert_eq!(serve_image_at(&dir, "/../data.json").status(), 400);
        assert_eq!(serve_image_at(&dir, "/a/b.png").status(), 400);
        let _ = fs::remove_dir_all(&dir);
    }

    /// 历史遗留的「base64 文本当图片」文件能被一次性修回真实字节，且只修一次
    #[test]
    fn repairs_legacy_base64_images() {
        let dir = sandbox("repair");
        fs::create_dir_all(dir.join(IMAGES_DIR)).unwrap();
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg==";
        let bad = dir.join(IMAGES_DIR).join("broken.png");
        fs::write(&bad, png.as_bytes()).unwrap(); // 模拟被存成文本的坏文件
        // 正常二进制文件不能被误改
        let good = dir.join(IMAGES_DIR).join("good.png");
        let goodBytes = base64::engine::general_purpose::STANDARD.decode(png).unwrap();
        fs::write(&good, &goodBytes).unwrap();

        let fixed = repair_base64_images(&dir);
        assert_eq!(fixed, 1, "只应修复那张坏图");
        let after = fs::read(&bad).unwrap();
        assert_eq!(&after[0..4], &[0x89, 0x50, 0x4E, 0x47]);
        assert_eq!(fs::read(&good).unwrap(), goodBytes, "正常图片文件不应被改动");
        assert!(dir.join(IMAGES_REPAIRED).exists(), "应写入一次性修复标记");

        // 再跑一次不应重复处理
        assert_eq!(repair_base64_images(&dir), 0);
        let _ = fs::remove_dir_all(&dir);
    }
}
