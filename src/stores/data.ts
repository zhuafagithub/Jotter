import { reactive, ref, watch } from 'vue'
import { invoke } from '@tauri-apps/api/core'
import type { AppData, Folder, NoteItem, TodoItem, TodoStatus } from '../types'
import { uid } from '../utils/format'
import { imageNamesIn, IMG_MARK } from '../utils/images'
import { withWriteLock } from '../utils/io'
import { select, setFolder, ui, UNFILED } from './ui'
import { showToast } from './toast'

/** 全量本地数据（内存态）。落盘为 index.json + 每条一个正文文件 + 外置图片 */
export const store = reactive<AppData>({
  todos: [],
  notes: [],
  folders: [],
})

/** 保存状态：详情区右上角展示 */
export const saveStatus = ref<'idle' | 'saving' | 'saved' | 'error'>('idle')
/** 最近一次保存失败的原始原因 */
export const saveError = ref('')

/** 加载状态：failed 时禁止写盘，避免用空数据覆盖磁盘上的真实数据 */
export const loadState = ref<'loading' | 'ok' | 'failed'>('loading')
export const loadError = ref('')
export const loadWarning = ref('')

/**
 * 单次 IPC 写入的切片长度。
 * Windows 下 WebView2 的自定义协议 IPC 对请求体有约 2MB 的硬上限，
 * 96k 字符（最坏约 550KB JSON）留足余量。
 */
const CHUNK_CHARS = 96_000
/** 保存失败自动重试的退避间隔（毫秒） */
const RETRY_DELAYS = [400, 1200, 2500]
const STORE_VERSION = 3

let timer: ReturnType<typeof setTimeout> | null = null
let saveChain: Promise<boolean> = Promise.resolve(true)
let lastToastAt = 0

/** 已落盘的正文快照：key = `${kind}:${id}` */
const savedContent = new Map<string, string>()
/** 已落盘的索引快照（不含正文） */
let savedIndex = ''

function describe(err: unknown): string {
  if (typeof err === 'string') return err
  if (err instanceof Error) return err.message
  return String(err)
}

/** 切掉字符串尾部被切成两半的代理对（emoji 等） */
function chunkEnd(text: string, start: number, size: number): number {
  let end = Math.min(text.length, start + size)
  if (end < text.length) {
    const code = text.charCodeAt(end)
    if (code >= 0xdc00 && code <= 0xdfff) end += 1
  }
  return end
}

interface LoadStorePayload {
  index: string
  items: { kind: string; id: string; content: string }[]
  migrated: boolean
  warning: string
}

/** 旧版本数据迁移：completed 布尔 -> status 三态；补齐字段（正文由调用方填） */
function migrate(raw: Partial<AppData>): void {
  const rawTodos = (raw as { todos?: unknown[] }).todos
  const rawNotes = (raw as { notes?: unknown[] }).notes
  const rawFolders = (raw as { folders?: unknown[] }).folders
  store.todos = (rawTodos ?? []).map((value) => {
    const t = value as Record<string, unknown>
    let status: TodoStatus = (t.status as TodoStatus | undefined) ?? 'pending'
    if (status !== 'pending' && status !== 'active' && status !== 'done') status = 'pending'
    if (!t.status && (t as { completed?: boolean }).completed) status = 'done'
    return {
      id: String(t.id ?? uid()),
      title: String(t.title ?? ''),
      content: '',
      status,
      folderId: (t.folderId as string | null) ?? null,
      dueAt: (t.dueAt as number | null) ?? null,
      order: (t.order as number | null) ?? null,
      createdAt: Number(t.createdAt ?? Date.now()),
      updatedAt: Number(t.updatedAt ?? t.createdAt ?? Date.now()),
    }
  })
  store.notes = (rawNotes ?? []).map((value) => {
    const n = value as Record<string, unknown>
    return {
      id: String(n.id ?? uid()),
      title: String(n.title ?? ''),
      content: '',
      folderId: (n.folderId as string | null) ?? null,
      order: (n.order as number | null) ?? null,
      createdAt: Number(n.createdAt ?? Date.now()),
      updatedAt: Number(n.updatedAt ?? n.createdAt ?? Date.now()),
    }
  })
  store.folders = Array.isArray(rawFolders)
    ? (rawFolders as Partial<Folder>[])
        .filter(
          (f): f is Folder =>
            !!f &&
            typeof f.id === 'string' &&
            typeof f.name === 'string' &&
            (f.kind === 'todo' || f.kind === 'note'),
        )
        .map((f, i) => ({
          id: f.id,
          name: f.name,
          kind: f.kind,
          parentId: typeof f.parentId === 'string' ? f.parentId : null,
          order: typeof f.order === 'number' ? f.order : i,
          createdAt: Number(f.createdAt ?? Date.now()),
        }))
    : []
  // 修正非法层级：父级必须存在、同类型且本身是顶层（最多两级）
  for (const f of store.folders) {
    if (!f.parentId) continue
    const parent = store.folders.find((p) => p.id === f.parentId)
    if (!parent || parent.kind !== f.kind || parent.parentId) f.parentId = null
  }
  // 条目引用的文件夹若已删除，回落到未分类
  for (const t of store.todos) {
    if (t.folderId && !store.folders.some((f) => f.id === t.folderId)) t.folderId = null
  }
  for (const n of store.notes) {
    if (n.folderId && !store.folders.some((f) => f.id === n.folderId)) n.folderId = null
  }
  sanitizeFolderFilter()
}

function resetStore(): void {
  store.todos = []
  store.notes = []
  store.folders = []
}

/** 启动时从本地恢复数据 */
export async function initStore(): Promise<void> {
  loadState.value = 'loading'
  loadError.value = ''
  loadWarning.value = ''
  try {
    const payload = await invoke<LoadStorePayload>('load_store')
    if (payload.warning) loadWarning.value = payload.warning
    let index: Partial<AppData> = {}
    try {
      index = JSON.parse(payload.index) as Partial<AppData>
    } catch (err) {
      throw new Error(`索引文件已损坏：${describe(err)}`)
    }
    migrate(index)

    // 正文按 kind:id 回填
    const contents = new Map<string, string>()
    for (const item of payload.items) contents.set(`${item.kind}:${item.id}`, item.content)
    for (const t of store.todos) t.content = contents.get(`todo:${t.id}`) ?? ''
    for (const n of store.notes) n.content = contents.get(`note:${n.id}`) ?? ''

    // 建立落盘基线
    savedContent.clear()
    for (const t of store.todos) savedContent.set(`todo:${t.id}`, t.content)
    for (const n of store.notes) savedContent.set(`note:${n.id}`, n.content)
    savedIndex = payload.index

    loadState.value = 'ok'
  } catch (err) {
    loadState.value = 'failed'
    loadError.value = describe(err)
    console.error('读取本地数据失败:', err)
  }
}

/** 重新读取（加载失败后重试） */
export async function retryLoad(): Promise<void> {
  resetStore()
  await initStore()
}

/** 索引快照：只含元数据，体积很小 */
function indexSnapshot(): string {
  return JSON.stringify({
    version: STORE_VERSION,
    todos: store.todos.map((t) => ({
      id: t.id,
      title: t.title,
      folderId: t.folderId,
      status: t.status,
      dueAt: t.dueAt,
      order: t.order,
      createdAt: t.createdAt,
      updatedAt: t.updatedAt,
    })),
    notes: store.notes.map((n) => ({
      id: n.id,
      title: n.title,
      folderId: n.folderId,
      order: n.order,
      createdAt: n.createdAt,
      updatedAt: n.updatedAt,
    })),
    folders: store.folders.map((f) => ({
      id: f.id,
      name: f.name,
      kind: f.kind,
      parentId: f.parentId,
      order: f.order,
      createdAt: f.createdAt,
    })),
  })
}

/** 分块写一个文件（index / item / image），返回 commit 结果（图片为文件名） */
async function writeText(target: string, text: string): Promise<string> {
  // 与图片落盘共用一把锁：写入会话是全局单例，交错会互相踢掉
  return withWriteLock(async () => {
    await invoke('write_begin', { target })
    try {
      for (let start = 0; start < text.length; ) {
        const end = chunkEnd(text, start, CHUNK_CHARS)
        await invoke('write_append', { chunk: text.slice(start, end) })
        start = end
      }
      return await invoke<string>('write_commit')
    } catch (err) {
      await invoke('write_abort').catch(() => undefined)
      throw err
    }
  })
}

/** 回收没有被任何正文引用的图片 */
async function gcImages(): Promise<void> {
  const keep = new Set<string>()
  for (const item of [...store.todos, ...store.notes]) {
    for (const name of imageNamesIn(item.content)) keep.add(name)
  }
  await invoke('images_gc', { keep: [...keep] }).catch(() => undefined)
}

/** 增量保存：只写改动的条目 + 变化的索引 */
async function writeStore(): Promise<void> {
  if (loadState.value !== 'ok') {
    throw new Error('数据未成功加载，为避免覆盖已跳过写入')
  }
  saveStatus.value = 'saving'

  // 1) 只写正文发生变化的条目
  for (const t of store.todos) {
    const key = `todo:${t.id}`
    if (savedContent.get(key) !== t.content) {
      await writeText(`item:todo:${t.id}`, t.content)
      savedContent.set(key, t.content)
    }
  }
  for (const n of store.notes) {
    const key = `note:${n.id}`
    if (savedContent.get(key) !== n.content) {
      await writeText(`item:note:${n.id}`, n.content)
      savedContent.set(key, n.content)
    }
  }

  // 2) 已删除的条目：删文件并记下是否要回收图片
  let deleted = false
  const alive = new Set<string>()
  for (const t of store.todos) alive.add(`todo:${t.id}`)
  for (const n of store.notes) alive.add(`note:${n.id}`)
  for (const key of [...savedContent.keys()]) {
    if (alive.has(key)) continue
    const [kind, id] = key.split(':')
    await invoke('item_delete', { kind, id }).catch(() => undefined)
    savedContent.delete(key)
    deleted = true
  }

  // 3) 索引（元数据）变化才写
  const index = indexSnapshot()
  if (index !== savedIndex) {
    await writeText('index', index)
    savedIndex = index
  }

  // 4) 有删除时回收孤儿图片
  if (deleted) await gcImages()

  saveStatus.value = 'saved'
  saveError.value = ''
}

/** 带重试的保存：磁盘占用、杀软短暂锁文件等瞬时问题可自愈 */
async function saveWithRetry(): Promise<boolean> {
  for (let attempt = 0; ; attempt++) {
    try {
      await writeStore()
      return true
    } catch (err) {
      const reason = describe(err)
      if (attempt < RETRY_DELAYS.length) {
        await new Promise((r) => setTimeout(r, RETRY_DELAYS[attempt]))
        continue
      }
      saveStatus.value = 'error'
      saveError.value = reason
      console.error('保存失败:', err)
      const now = Date.now()
      if (now - lastToastAt > 10_000) {
        lastToastAt = now
        showToast(`保存失败：${reason}`)
      }
      return false
    }
  }
}

function scheduleSave(): void {
  if (loadState.value !== 'ok') return
  saveStatus.value = 'saving'
  if (timer) clearTimeout(timer)
  timer = setTimeout(() => {
    timer = null
    saveChain = saveChain.then(saveWithRetry, saveWithRetry)
  }, 600)
}

/** 立即落盘（窗口关闭前调用） */
export async function flushSave(): Promise<boolean> {
  if (timer) {
    clearTimeout(timer)
    timer = null
  }
  if (loadState.value !== 'ok') return false
  saveChain = saveChain.then(saveWithRetry, saveWithRetry)
  return await saveChain
}

watch(
  store,
  () => {
    if (loadState.value === 'ok') scheduleSave()
  },
  { deep: true },
)

// ---------- 待办 / 笔记 CRUD ----------

/** 取当前最小 order（新条目置顶），无条目返回 0 */
function topOrder(items: { order: number | null }[]): number {
  const orders = items.map((i) => i.order).filter((v): v is number => v != null)
  return orders.length ? Math.min(...orders) - 1 : 0
}

export function createTodo(folderId: string | null = null): TodoItem {
  const now = Date.now()
  const item: TodoItem = {
    id: uid(),
    title: '',
    content: '',
    status: 'pending',
    folderId,
    dueAt: null,
    order: topOrder(store.todos),
    createdAt: now,
    updatedAt: now,
  }
  store.todos.unshift(item)
  select('todo', item.id)
  return item
}

export function createNote(folderId: string | null = null): NoteItem {
  const now = Date.now()
  const item: NoteItem = {
    id: uid(),
    title: '',
    content: '',
    folderId,
    order: topOrder(store.notes),
    createdAt: now,
    updatedAt: now,
  }
  store.notes.unshift(item)
  select('note', item.id)
  return item
}

export function removeTodo(id: string): number {
  const idx = store.todos.findIndex((t) => t.id === id)
  if (idx >= 0) store.todos.splice(idx, 1)
  return idx
}

export function removeNote(id: string): number {
  const idx = store.notes.findIndex((n) => n.id === id)
  if (idx >= 0) store.notes.splice(idx, 1)
  return idx
}

export function getTodo(id: string): TodoItem | undefined {
  return store.todos.find((t) => t.id === id)
}

export function getNote(id: string): NoteItem | undefined {
  return store.notes.find((n) => n.id === id)
}

// ---------- 文件夹 CRUD（最多两级：顶层 + 子级） ----------

/** 同层级新文件夹的排序号：取最小值 - 1（新建排最前） */
function folderSiblingOrder(kind: 'todo' | 'note', parentId: string | null): number {
  const siblings = store.folders.filter((f) => f.kind === kind && (f.parentId ?? null) === parentId)
  const orders = siblings.map((f) => f.order).filter((v): v is number => v != null)
  return orders.length ? Math.min(...orders) - 1 : 0
}

export function folderById(id: string | null | undefined): Folder | undefined {
  return id ? store.folders.find((f) => f.id === id) : undefined
}

/** 直接子文件夹（按 order 排序） */
export function childFolders(parentId: string): Folder[] {
  return store.folders
    .filter((f) => f.parentId === parentId)
    .sort((a, b) => (a.order ?? 0) - (b.order ?? 0))
}

/** 某类型的顶层文件夹（按 order 排序） */
export function topFolders(kind: 'todo' | 'note'): Folder[] {
  return store.folders
    .filter((f) => f.kind === kind && !f.parentId)
    .sort((a, b) => (a.order ?? 0) - (b.order ?? 0))
}

/** 含自身的所有子孙文件夹 id */
export function folderDescendants(id: string): string[] {
  const out = [id]
  for (let i = 0; i < out.length; i++) {
    for (const f of store.folders) if (f.parentId === out[i]) out.push(f.id)
  }
  return out
}

/** 该文件夹及其子孙下的条目数（待办只算未完成） */
export function countItems(kind: 'todo' | 'note', folderIds: string[]): number {
  const set = new Set(folderIds)
  return kind === 'todo'
    ? store.todos.filter((t) => t.status !== 'done' && !!t.folderId && set.has(t.folderId)).length
    : store.notes.filter((n) => !!n.folderId && set.has(n.folderId)).length
}

/** 未分类条目数 */
export function countUnfiled(kind: 'todo' | 'note'): number {
  return kind === 'todo'
    ? store.todos.filter((t) => t.status !== 'done' && !t.folderId).length
    : store.notes.filter((n) => !n.folderId).length
}

/**
 * 文件夹筛选谓词。
 * - null：全部
 * - UNFILED：未分类
 * - 文件夹 id：该文件夹及其子文件夹（选中父级时能看到子级内容）
 */
export function folderMatcher(kind: 'todo' | 'note', filter: string | null) {
  void kind
  if (filter === null) return (): boolean => true
  if (filter === UNFILED) return (item: { folderId: string | null }): boolean => !item.folderId
  const set = new Set(folderDescendants(filter))
  return (item: { folderId: string | null }): boolean => !!item.folderId && set.has(item.folderId)
}

export function createFolder(
  kind: 'todo' | 'note',
  name: string,
  parentId: string | null = null,
): Folder {
  const folder: Folder = {
    id: uid(),
    name: name.trim().slice(0, 60) || '新文件夹',
    kind,
    parentId,
    order: folderSiblingOrder(kind, parentId),
    createdAt: Date.now(),
  }
  store.folders.push(folder)
  return folder
}

export function renameFolder(id: string, name: string): void {
  const folder = store.folders.find((f) => f.id === id)
  const next = name.trim()
  if (folder && next) folder.name = next.slice(0, 60)
}

/** 把文件夹挂到新父级；非法操作（超过两级 / 挂到自己或子孙 / 跨类型）返回 false */
export function moveFolder(id: string, parentId: string | null): boolean {
  const folder = folderById(id)
  if (!folder || id === parentId) return false
  if (parentId) {
    const parent = folderById(parentId)
    if (!parent || parent.kind !== folder.kind) return false
    if (parent.parentId) return false // 最多两级
    if (folderDescendants(id).includes(parentId)) return false
  }
  folder.parentId = parentId
  folder.order = folderSiblingOrder(folder.kind, parentId)
  return true
}

/** 按给定顺序重排同级文件夹 */
export function reorderFolders(ids: string[]): void {
  ids.forEach((id, i) => {
    const folder = folderById(id)
    if (folder) folder.order = i
  })
}

/** 把条目移到指定文件夹（null = 未分类） */
export function moveItemToFolder(
  kind: 'todo' | 'note',
  itemId: string,
  folderId: string | null,
): boolean {
  const item =
    kind === 'todo'
      ? store.todos.find((t) => t.id === itemId)
      : store.notes.find((n) => n.id === itemId)
  if (!item) return false
  if (folderId) {
    const target = folderById(folderId)
    if (!target || target.kind !== kind) return false
  }
  if (item.folderId === folderId) return true
  item.folderId = folderId
  item.updatedAt = Date.now()
  return true
}

/**
 * 删除文件夹（连同其子文件夹）。
 * @param mode unfiled：内容移到未分类；move：内容移到 targetId
 */
export function deleteFolder(
  id: string,
  mode: 'unfiled' | 'move' = 'unfiled',
  targetId: string | null = null,
): { folders: number; items: number } {
  const root = folderById(id)
  if (!root) return { folders: 0, items: 0 }
  const ids = folderDescendants(id)
  const set = new Set(ids)
  const dest = mode === 'move' && targetId && !set.has(targetId) ? targetId : null

  let items = 0
  const relocate = (item: { folderId: string | null; updatedAt: number }): void => {
    if (item.folderId && set.has(item.folderId)) {
      item.folderId = dest
      item.updatedAt = Date.now()
      items += 1
    }
  }
  store.todos.forEach(relocate)
  store.notes.forEach(relocate)

  for (let i = store.folders.length - 1; i >= 0; i--) {
    if (set.has(store.folders[i].id)) store.folders.splice(i, 1)
  }
  return { folders: ids.length, items }
}

/** 校验持久化的文件夹筛选值是否还指向存在的文件夹 */
export function sanitizeFolderFilter(): void {
  const valid = (kind: 'todo' | 'note', value: string | null): boolean =>
    value === null || value === UNFILED || store.folders.some((f) => f.id === value && f.kind === kind)
  if (!valid('todo', ui.folderTodo)) setFolder('todo', null)
  if (!valid('note', ui.folderNote)) setFolder('note', null)
}

/** 供「完整复制」判断是否含图片 */
export function hasImages(html: string): boolean {
  return html.includes(IMG_MARK)
}
