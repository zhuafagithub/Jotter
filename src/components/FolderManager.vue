<script setup lang="ts">
import { computed, nextTick, ref, watch } from 'vue'
import {
  ArrowDown,
  ArrowUp,
  Check,
  CornerLeftUp,
  FolderPlus,
  Pencil,
  Trash2,
  X,
} from 'lucide-vue-next'
import {
  childFolders,
  countItems,
  createFolder,
  deleteFolder,
  folderById,
  folderDescendants,
  moveFolder,
  renameFolder,
  topFolders,
} from '../stores/data'
import { setFolder, ui, UNFILED } from '../stores/ui'
import { showToast } from '../stores/toast'
import type { Folder } from '../types'

const props = defineProps<{ kind: 'todo' | 'note'; open: boolean }>()
const emit = defineEmits<{ (e: 'update:open', v: boolean): void }>()

const kindLabel = computed(() => (props.kind === 'todo' ? '待办' : '笔记'))

interface Row {
  folder: Folder
  level: 0 | 1
}

/** 拍平成「顶层 + 其子级」的列表，便于渲染与拖拽 */
const rows = computed<Row[]>(() => {
  const out: Row[] = []
  for (const top of topFolders(props.kind)) {
    out.push({ folder: top, level: 0 })
    for (const child of childFolders(top.id)) out.push({ folder: child, level: 1 })
  }
  return out
})

function itemCount(folder: Folder): number {
  return countItems(props.kind, folderDescendants(folder.id))
}

function childCount(folder: Folder): number {
  return childFolders(folder.id).length
}

function close(): void {
  emit('update:open', false)
  resetTransient()
}

function resetTransient(): void {
  renamingId.value = null
  creating.value = null
  pendingDelete.value = null
  dragId.value = null
  dropTarget.value = null
}

// ---------- 改名 ----------
const renamingId = ref<string | null>(null)
const nameDraft = ref('')
const nameInput = ref<HTMLInputElement | null>(null)

async function startRename(folder: Folder): Promise<void> {
  creating.value = null
  renamingId.value = folder.id
  nameDraft.value = folder.name
  await nextTick()
  nameInput.value?.focus()
  nameInput.value?.select()
}

function commitRename(): void {
  if (renamingId.value) renameFolder(renamingId.value, nameDraft.value)
  renamingId.value = null
}

// ---------- 新建 ----------
const creating = ref<{ parentId: string | null } | null>(null)
const newName = ref('')
const newInput = ref<HTMLInputElement | null>(null)

async function startCreate(parentId: string | null): Promise<void> {
  renamingId.value = null
  creating.value = { parentId }
  newName.value = ''
  await nextTick()
  newInput.value?.focus()
}

function commitCreate(): void {
  const target = creating.value
  if (target) {
    const name = newName.value.trim()
    if (name) createFolder(props.kind, name, target.parentId)
  }
  creating.value = null
}

// ---------- 排序 ----------
function siblingIds(folder: Folder): string[] {
  const parentId = folder.parentId ?? null
  const list =
    parentId === null
      ? topFolders(props.kind)
      : childFolders(parentId)
  return list.map((f) => f.id)
}

function move(folder: Folder, delta: number): void {
  const ids = siblingIds(folder)
  const from = ids.indexOf(folder.id)
  const to = from + delta
  if (from < 0 || to < 0 || to >= ids.length) return
  ids.splice(from, 1)
  ids.splice(to, 0, folder.id)
  ids.forEach((id, i) => {
    const f = folderById(id)
    if (f) f.order = i
  })
}

// ---------- 删除 ----------
const pendingDelete = ref<{ folder: Folder; children: number; items: number } | null>(null)
const deleteMode = ref<'unfiled' | 'move'>('unfiled')
const deleteTarget = ref<string>('')

/** 可作为转移目标的文件夹（排除被删除的整棵子树） */
const moveTargets = computed<Row[]>(() => {
  const banned = new Set(pendingDelete.value ? folderDescendants(pendingDelete.value.folder.id) : [])
  return rows.value.filter((r) => !banned.has(r.folder.id))
})

function askDelete(folder: Folder): void {
  const banned = folderDescendants(folder.id)
  pendingDelete.value = {
    folder,
    children: banned.length - 1,
    items: countItems(props.kind, banned),
  }
  deleteMode.value = 'unfiled'
  deleteTarget.value = ''
}

function confirmDelete(): void {
  const pending = pendingDelete.value
  if (!pending) return
  const mode = deleteMode.value === 'move' && deleteTarget.value ? 'move' : 'unfiled'
  const banned = new Set(folderDescendants(pending.folder.id))
  const result = deleteFolder(
    pending.folder.id,
    mode,
    mode === 'move' ? deleteTarget.value : null,
  )
  // 当前筛选若落在被删的子树里，回落到「全部」
  const filter = props.kind === 'todo' ? ui.folderTodo : ui.folderNote
  if (filter && filter !== UNFILED && banned.has(filter)) setFolder(props.kind, null)
  pendingDelete.value = null
  showToast(
    result.items > 0
      ? `已删除 ${result.folders} 个文件夹，${result.items} 条内容已${mode === 'move' ? '转移到目标文件夹' : '移到未分类'}`
      : `已删除 ${result.folders} 个文件夹`,
  )
}

// ---------- 拖拽排序 / 嵌套 ----------
const dragId = ref<string | null>(null)
const dropTarget = ref<{ id: string; zone: 'before' | 'after' | 'inside' } | null>(null)

function onDragStart(e: DragEvent, folder: Folder): void {
  dragId.value = folder.id
  if (e.dataTransfer) {
    e.dataTransfer.effectAllowed = 'move'
    e.dataTransfer.setData('text/plain', folder.id)
  }
}

function onDragOver(e: DragEvent, row: Row): void {
  if (!dragId.value || dragId.value === row.folder.id) return
  const el = e.currentTarget as HTMLElement
  const rect = el.getBoundingClientRect()
  const ratio = (e.clientY - rect.top) / rect.height
  // 只有顶层行可以「放进去」变成父级
  const canNest = row.level === 0 && (folderById(dragId.value)?.parentId ?? null) === null
  const zone = canNest && ratio > 0.3 && ratio < 0.7 ? 'inside' : ratio < 0.5 ? 'before' : 'after'
  dropTarget.value = { id: row.folder.id, zone }
  e.preventDefault()
  if (e.dataTransfer) e.dataTransfer.dropEffect = 'move'
}

function onDrop(e: DragEvent): void {
  e.preventDefault()
  const dragged = dragId.value
  const target = dropTarget.value
  dragId.value = null
  dropTarget.value = null
  if (!dragged || !target || dragged === target.id) return
  const dragFolder = folderById(dragged)
  const targetRow = rows.value.find((r) => r.folder.id === target.id)
  if (!dragFolder || !targetRow) return

  if (target.zone === 'inside') {
    if (moveFolder(dragged, target.id)) showToast('已移入该文件夹')
    return
  }

  // 同层重排：先把被拖项挂到目标所在的父级，再按目标位置插入
  const parentId = targetRow.folder.parentId ?? null
  if (parentId && parentId === dragged) return
  if (parentId && folderDescendants(dragged).includes(parentId)) return
  if (!moveFolder(dragged, parentId) && (dragFolder.parentId ?? null) !== parentId) return

  const siblings = (parentId === null ? topFolders(props.kind) : childFolders(parentId)).filter(
    (f) => f.id !== dragged,
  )
  const idx = siblings.findIndex((f) => f.id === target.id)
  const insertAt = target.zone === 'before' ? Math.max(0, idx) : idx + 1
  siblings.splice(insertAt, 0, dragFolder)
  siblings.forEach((f, i) => {
    f.order = i
  })
}

function onDragEnd(): void {
  dragId.value = null
  dropTarget.value = null
}

// 关闭时清空临时状态
watch(
  () => props.open,
  (open) => {
    if (!open) resetTransient()
  },
)
</script>

<template>
  <Transition name="pop">
    <div v-if="open" class="fm-mask" @click="close" @keydown.esc.stop="close">
      <section class="fm-panel" @click.stop @keydown.esc.stop="close">
        <header class="fm-head">
          <div>
            <div class="fm-title">文件夹管理</div>
            <div class="fm-sub">{{ kindLabel }} · 最多两级，拖拽可排序/嵌套</div>
          </div>
          <button class="icon-btn" data-tip="关闭" data-tip-dir="bottom" @click="close">
            <X :size="15" />
          </button>
        </header>

        <!-- 删除确认 -->
        <div v-if="pendingDelete" class="fm-confirm">
          <div class="cf-title">
            删除文件夹「{{ pendingDelete.folder.name }}」？
          </div>
          <div class="cf-info">
            它下面有
            <b>{{ pendingDelete.children }}</b> 个子文件夹、<b>{{ pendingDelete.items }}</b> 条{{ kindLabel }}。
          </div>
          <div class="cf-options">
            <label class="cf-opt">
              <input v-model="deleteMode" type="radio" value="unfiled" />
              这些内容移到「未分类」
            </label>
            <label class="cf-opt">
              <input v-model="deleteMode" type="radio" value="move" />
              移到指定文件夹
            </label>
            <select v-if="deleteMode === 'move'" v-model="deleteTarget" class="cf-select">
              <option value="">选择一个文件夹…</option>
              <option v-for="row in moveTargets" :key="row.folder.id" :value="row.folder.id">
                {{ row.level === 1 ? '　└ ' : '' }}{{ row.folder.name }}
              </option>
            </select>
          </div>
          <div class="cf-actions">
            <button class="fm-btn" @click="pendingDelete = null">取消</button>
            <button
              class="fm-btn danger"
              :disabled="deleteMode === 'move' && !deleteTarget"
              @click="confirmDelete"
            >
              删除
            </button>
          </div>
        </div>

        <!-- 列表 -->
        <div v-else class="fm-body">
          <div class="fm-toolbar">
            <button class="fm-btn primary" @click="startCreate(null)">
              <FolderPlus :size="13" />
              新建文件夹
            </button>
            <span class="fm-hint">双击改名 · 拖动排序</span>
          </div>

          <div v-if="creating" class="fm-row creating">
            <span class="fm-indent" />
            <input
              ref="newInput"
              v-model="newName"
              class="fm-input"
              :placeholder="creating.parentId ? '子文件夹名' : '文件夹名'"
              maxlength="60"
              @keydown.enter.prevent="commitCreate"
              @keydown.esc.prevent="creating = null"
              @blur="commitCreate"
            />
            <button class="fm-op confirm" @click="commitCreate"><Check :size="13" /></button>
          </div>

          <div v-if="!rows.length && !creating" class="fm-empty">
            还没有文件夹，点上方「新建文件夹」开始
          </div>

          <div
            v-for="row in rows"
            :key="row.folder.id"
            class="fm-row"
            :class="[
              `lv${row.level}`,
              {
                dragging: dragId === row.folder.id,
                'drop-before': dropTarget?.id === row.folder.id && dropTarget.zone === 'before',
                'drop-after': dropTarget?.id === row.folder.id && dropTarget.zone === 'after',
                'drop-inside': dropTarget?.id === row.folder.id && dropTarget.zone === 'inside',
              },
            ]"
            draggable="true"
            @dragstart="onDragStart($event, row.folder)"
            @dragover="onDragOver($event, row)"
            @drop="onDrop"
            @dragend="onDragEnd"
          >
            <span v-if="row.level === 1" class="fm-branch">└</span>
            <span v-else class="fm-indent" />

            <input
              v-if="renamingId === row.folder.id"
              ref="nameInput"
              v-model="nameDraft"
              class="fm-input"
              maxlength="60"
              @keydown.enter.prevent="commitRename"
              @keydown.esc.prevent="renamingId = null"
              @blur="commitRename"
            />
            <template v-else>
              <span class="fm-name" @dblclick="startRename(row.folder)">{{ row.folder.name }}</span>
              <span class="fm-count">{{ itemCount(row.folder) }}</span>
              <span v-if="row.level === 0 && childCount(row.folder)" class="fm-badge">
                {{ childCount(row.folder) }} 子
              </span>
            </template>

            <span class="fm-ops" @click.stop>
              <button
                v-if="row.level === 0"
                class="fm-op"
                data-tip="新建子文件夹"
                data-tip-dir="left"
                @click="startCreate(row.folder.id)"
              >
                <FolderPlus :size="13" />
              </button>
              <button
                v-else
                class="fm-op"
                data-tip="转为顶层"
                data-tip-dir="left"
                @click="moveFolder(row.folder.id, null)"
              >
                <CornerLeftUp :size="13" />
              </button>
              <button
                class="fm-op"
                data-tip="重命名"
                data-tip-dir="left"
                @click="startRename(row.folder)"
              >
                <Pencil :size="13" />
              </button>
              <button class="fm-op" data-tip="上移" data-tip-dir="left" @click="move(row.folder, -1)">
                <ArrowUp :size="13" />
              </button>
              <button class="fm-op" data-tip="下移" data-tip-dir="left" @click="move(row.folder, 1)">
                <ArrowDown :size="13" />
              </button>
              <button
                class="fm-op danger"
                data-tip="删除"
                data-tip-dir="left"
                @click="askDelete(row.folder)"
              >
                <Trash2 :size="13" />
              </button>
            </span>
          </div>
        </div>
      </section>
    </div>
  </Transition>
</template>

<style scoped>
.fm-mask {
  position: fixed;
  inset: 0;
  z-index: 120;
  background: rgba(0, 0, 0, 0.28);
  display: flex;
  align-items: center;
  justify-content: center;
  padding: 24px;
}

.fm-panel {
  width: min(460px, 100%);
  max-height: min(640px, 86vh);
  display: flex;
  flex-direction: column;
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: 12px;
  box-shadow: 0 12px 40px rgba(0, 0, 0, 0.22);
  overflow: hidden;
}

.fm-head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 12px;
  padding: 14px 14px 10px 16px;
  border-bottom: 1px solid var(--border-light);
  flex-shrink: 0;
}

.fm-title {
  font-size: 15px;
  font-weight: 600;
}

.fm-sub {
  margin-top: 2px;
  font-size: 11.5px;
  color: var(--text-secondary);
}

.fm-body {
  flex: 1;
  min-height: 0;
  display: flex;
  flex-direction: column;
  padding: 10px 10px 12px;
}

.fm-toolbar {
  display: flex;
  align-items: center;
  gap: 10px;
  padding: 0 4px 8px;
  flex-shrink: 0;
}

.fm-hint {
  font-size: 11px;
  color: var(--text-placeholder);
  margin-left: auto;
}

.fm-row {
  position: relative;
  display: flex;
  align-items: center;
  gap: 6px;
  min-height: 34px;
  padding: 4px 6px;
  border-radius: 7px;
  font-size: 13px;
  color: var(--text);
}
.fm-row:hover {
  background: var(--hover);
}
.fm-row.lv1 {
  padding-left: 22px;
}
.fm-row.creating {
  padding-left: 6px;
}
.fm-row.dragging {
  opacity: 0.45;
}

/* 拖拽指示：前/后插入线、中间=变成子级 */
.fm-row.drop-before::before,
.fm-row.drop-after::after {
  content: '';
  position: absolute;
  left: 8px;
  right: 8px;
  height: 2px;
  border-radius: 1px;
  background: var(--accent);
}
.fm-row.drop-before::before {
  top: -1px;
}
.fm-row.drop-after::after {
  bottom: -1px;
}
.fm-row.drop-inside {
  background: var(--accent-soft);
  box-shadow: inset 0 0 0 1px var(--accent);
}

.fm-indent {
  width: 4px;
  flex-shrink: 0;
}

.fm-branch {
  color: var(--text-placeholder);
  font-size: 12px;
  width: 12px;
  flex-shrink: 0;
}

.fm-name {
  flex: 1;
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  cursor: default;
}

.fm-count {
  font-size: 11px;
  color: var(--text-placeholder);
  font-variant-numeric: tabular-nums;
  flex-shrink: 0;
}

.fm-badge {
  flex-shrink: 0;
  font-size: 10px;
  color: var(--accent);
  background: var(--accent-soft);
  border-radius: 4px;
  padding: 1px 4px;
}

.fm-ops {
  display: none;
  align-items: center;
  gap: 1px;
  flex-shrink: 0;
}
.fm-row:hover .fm-ops {
  display: inline-flex;
}
.fm-row:hover .fm-count,
.fm-row:hover .fm-badge {
  display: none;
}

.fm-op {
  width: 22px;
  height: 22px;
  border-radius: 5px;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  color: var(--text-placeholder);
}
.fm-op:hover {
  background: var(--hover);
  color: var(--text);
}
.fm-op.danger:hover {
  color: var(--red);
}
.fm-op.confirm {
  color: var(--accent);
}

.fm-btn {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  padding: 5px 10px;
  border-radius: 7px;
  border: 1px solid var(--border);
  background: var(--bg-card);
  font-size: 12px;
  color: var(--text-secondary);
  transition:
    border-color 0.15s ease,
    color 0.15s ease,
    background 0.15s ease;
}
.fm-btn:hover:not(:disabled) {
  border-color: var(--accent);
  color: var(--accent);
}
.fm-btn.primary {
  background: var(--accent);
  border-color: var(--accent);
  color: #fff;
}
.fm-btn.primary:hover {
  background: var(--accent-hover);
  border-color: var(--accent-hover);
  color: #fff;
}
.fm-btn.danger {
  background: var(--red);
  border-color: var(--red);
  color: #fff;
}
.fm-btn.danger:hover:not(:disabled) {
  filter: brightness(1.06);
  color: #fff;
}
.fm-btn:disabled {
  opacity: 0.5;
  cursor: default;
}

.fm-input {
  flex: 1;
  min-width: 0;
  border: 1px solid var(--accent);
  border-radius: 6px;
  padding: 3px 7px;
  font-size: 12.5px;
  background: var(--bg-card);
  color: var(--text);
  outline: none;
}

.fm-empty {
  padding: 28px 12px;
  text-align: center;
  font-size: 12.5px;
  color: var(--text-placeholder);
}

/* 删除确认 */
.fm-confirm {
  padding: 16px;
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.cf-title {
  font-size: 14px;
  font-weight: 600;
}

.cf-info {
  font-size: 12.5px;
  color: var(--text-secondary);
  line-height: 1.6;
}

.cf-options {
  display: flex;
  flex-direction: column;
  gap: 8px;
  padding: 10px;
  border: 1px solid var(--border-light);
  border-radius: 8px;
  background: var(--bg-list);
}

.cf-opt {
  display: flex;
  align-items: center;
  gap: 7px;
  font-size: 12.5px;
  color: var(--text);
  cursor: pointer;
}
.cf-opt input {
  accent-color: var(--accent);
}

.cf-select {
  margin-left: 22px;
  padding: 4px 7px;
  border-radius: 6px;
  border: 1px solid var(--border);
  background: var(--bg-card);
  color: var(--text);
  font-size: 12.5px;
  outline: none;
}

.cf-actions {
  display: flex;
  justify-content: flex-end;
  gap: 8px;
  margin-top: 2px;
}
</style>
