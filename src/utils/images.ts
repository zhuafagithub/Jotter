import { convertFileSrc, invoke } from '@tauri-apps/api/core'
import { withWriteLock } from './io'

/** 存储态里图片的标记前缀（正文文件里只存这个，不存 base64） */
export const IMG_MARK = 'jotter-img://'
/** 自定义协议名，Rust 侧 register_uri_scheme_protocol 注册 */
const SCHEME = 'jotterimg'
/** base64 分块长度（与写入会话的分块上限对齐） */
const CHUNK = 96_000

/**
 * 图片文件名 -> 可直接放进 <img src> 的 URL。
 * Windows 上是 http://jotterimg.localhost/<name>，其他平台是 jotterimg://localhost/<name>，
 * 由 convertFileSrc 统一处理，两种形式下面的 toStoredHtml 都能还原。
 */
export function imageUrl(name: string): string {
  return convertFileSrc(name, SCHEME)
}

/** 存储态 HTML（含 jotter-img://）-> 编辑器里能显示的 HTML */
export function resolveImageMarkers(html: string): string {
  if (!html.includes(IMG_MARK)) return html
  return html.replace(/jotter-img:\/\/([A-Za-z0-9._-]+)/g, (_m, name: string) => imageUrl(name))
}

/** 编辑器 HTML（含 jotterimg URL）-> 存储态 */
export function toStoredHtml(html: string): string {
  if (!html.includes(SCHEME)) return html
  return html.replace(
    /(?:https?:\/\/jotterimg\.localhost\/|jotterimg:\/\/localhost\/)([A-Za-z0-9._-]+)/g,
    (_m, name: string) => `${IMG_MARK}${name}`,
  )
}

/** 正文里引用到的图片名（去重） */
export function imageNamesIn(html: string): string[] {
  const out = new Set<string>()
  const re = /jotter-img:\/\/([A-Za-z0-9._-]+)/g
  let m: RegExpExecArray | null
  while ((m = re.exec(html))) out.add(m[1])
  return [...out]
}

/** 把一张 data URL 图片落盘，返回内容寻址的文件名（同图自动复用） */
export async function saveImageDataUrl(dataUrl: string): Promise<string> {
  const m = /^data:image\/([a-z0-9+.-]+);base64,(.*)$/i.exec(dataUrl.trim())
  if (!m) throw new Error('不支持的图片数据')
  const ext = m[1].toLowerCase() === 'jpeg' ? 'jpg' : m[1].toLowerCase()
  const b64 = m[2]
  // 与保存共用同一把写盘锁，避免和正在进行的保存互相踢掉写入会话
  return withWriteLock(async () => {
    await invoke('write_begin', { target: `image:${ext}` })
    try {
      for (let i = 0; i < b64.length; ) {
        const end = Math.min(b64.length, i + CHUNK)
        await invoke('write_append', { chunk: b64.slice(i, end) })
        i = end
      }
      return await invoke<string>('write_commit')
    } catch (err) {
      await invoke('write_abort').catch(() => undefined)
      throw err
    }
  })
}

function mimeOfName(name: string): string {
  const ext = name.split('.').pop()?.toLowerCase() ?? 'png'
  if (ext === 'jpg' || ext === 'jpeg') return 'image/jpeg'
  if (ext === 'svg') return 'image/svg+xml'
  return `image/${ext}`
}

/** 存储态 HTML -> 图片内嵌成 data URL 的 HTML（「完整复制」用，粘到 Word/微信里图片才在） */
export async function inlineImages(html: string): Promise<string> {
  const names = imageNamesIn(html)
  if (names.length === 0) return html
  let out = html
  for (const name of names) {
    try {
      const b64 = await invoke<string>('image_read', { name })
      out = out
        .split(`${IMG_MARK}${name}`)
        .join(`data:${mimeOfName(name)};base64,${b64}`)
    } catch (err) {
      // 图片丢了就保留标记，至少不破坏正文
      console.warn('读取图片失败:', name, err)
    }
  }
  return out
}
