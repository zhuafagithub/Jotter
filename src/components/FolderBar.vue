<script setup lang="ts">
import { computed, nextTick, ref, watch } from 'vue'
import { FolderPlus, Settings2 } from 'lucide-vue-next'
import {
  childFolders,
  countItems,
  countUnfiled,
  createFolder,
  folderDescendants,
  moveItemToFolder,
  renameFolder,
  store,
  topFolders,
} from '../stores/data'
import { setFolder, ui, UNFILED } from '../stores/ui'
import { showToast } from '../stores/toast'
import FolderManager from './FolderManager.vue'
import type { Folder } from '../types'

const props = defineProps<{ kind: 'todo' | 'note' }>()

/** 拖拽条目时使用的自定义 MIME，避免与列表内排序的 text/plain 冲突 */
const ITEM_MIME = 'application/x-jotter-item'

const filter = computed(() => (props.kind === 'todo' ? ui.folderTodo : ui.folderNote))
const activeId = computed(() => (filter.value && filter.value !== UNFILED ? filter.value : null))

/** 当前选中文件夹所属的顶层文件夹（选子级时，兄弟级也要能点到） */
const activeRoot = computed(() => {
  const id = activeId.value
  if (!id) return null
  const folder = store.folders.find((f) => f.id === id)
  if (!folder) return null
  return folder.parentId ?? folder.id
})

interface Chip {
  key: string
  label: string
  count: number
  active: boolean
  level: 0 | 1
  /** 可以拖入的文件夹 id；null = 未分类；undefined = 不接受拖放（全部） */
  dropId?: string | null
  folder?: Folder
}

function countAll(): number {
  return props.kind === 'todo'
    ? store.todos.filter((t) => t.status !== 'done').length
    : store.notes.length
}

const chips = computed<Chip[]>(() => {
  const out: Chip[] = [
    { key: 'all', label: '全部', count: countAll(), active: filter.value === null, level: 0 },
    {
      key: 'unfiled',
      label: '未分类',
      count: countUnfiled(props.kind),
      active: filter.value === UNFILED,
      level: 0,
      dropId: null,
    },
  ]
  for (const top of topFolders(props.kind)) {
    out.push({
      key: top.id,
      label: top.name,
      count: countItems(props.kind, folderDescendants(top.id)),
      active: filter.value === top.id,
      level: 0,
      dropId: top.id,
      folder: top,
    })
    if (activeRoot.value === top.id) {
      for (const child of childFolders(top.id)) {
        out.push({
          key: child.id,
          label: child.name,
          count: countItems(props.kind, [child.id]),
          active: filter.value === child.id,
          level: 1,
          dropId: child.id,
          folder: child,
        })
      }
    }
  }
  return out
})

// ---------- 拖入文件夹 ----------
const dragOverKey = ref<string | null>(null)

function onDragOver(e: DragEvent, chip: Chip): void {
  if (chip.dropId === undefined) return
  const types = e.dataTransfer?.types ?? []
  if (!types.includes(ITEM_MIME)) return
  dragOverKey.value = chip.key
  if (e.dataTransfer) e.dataTransfer.dropEffect = 'move'
  e.preventDefault()
}

function onDragLeave(chip: Chip): void {
  if (dragOverKey.value === chip.key) dragOverKey.value = null
}

function onDrop(e: DragEvent, chip: Chip): void {
  if (chip.dropId === undefined) return
  e.preventDefault()
  dragOverKey.value = null
  const raw = e.dataTransfer?.getData(ITEM_MIME) ?? ''
  const [kind, id] = raw.split(':')
  if (kind !== props.kind || !id) return
  if (!moveItemToFolder(props.kind, id, chip.dropId)) return
  showToast(chip.dropId ? `已移入「${chip.label}」` : '已移到未分类')
}

// ---------- 横向滚动 ----------
const scrollEl = ref<HTMLElement | null>(null)

function onWheel(e: WheelEvent): void {
  const el = scrollEl.value
  if (!el) return
  if (el.scrollWidth <= el.clientWidth) return
  if (Math.abs(e.deltaY) > Math.abs(e.deltaX)) {
    el.scrollLeft += e.deltaY
    e.preventDefault()
  }
}

watch(filter, async () => {
  await nextTick()
  scrollEl.value
    ?.querySelector('.chip.active')
    ?.scrollIntoView({ behavior: 'smooth', block: 'nearest', inline: 'nearest' })
})

// ---------- 双击改名 / 新建 ----------
const renamingId = ref<string | null>(null)
const nameDraft = ref('')
const nameInput = ref<HTMLInputElement | null>(null)

async function startRename(chip: Chip): Promise<void> {
  if (!chip.folder) return
  creating.value = false
  renamingId.value = chip.key
  nameDraft.value = chip.label
  await nextTick()
  nameInput.value?.focus()
  nameInput.value?.select()
}

function commitRename(): void {
  if (renamingId.value) renameFolder(renamingId.value, nameDraft.value)
  renamingId.value = null
}

const creating = ref(false)
const newName = ref('')
const newInput = ref<HTMLInputElement | null>(null)

async function startCreate(): Promise<void> {
  renamingId.value = null
  creating.value = true
  newName.value = ''
  await nextTick()
  const el = scrollEl.value
  if (el) el.scrollLeft = el.scrollWidth
  newInput.value?.focus()
}

function commitCreate(): void {
  const name = newName.value.trim()
  if (name) {
    // 在某个父文件夹里新建时，直接建成它的子文件夹
    createFolder(props.kind, name, activeRoot.value)
  }
  creating.value = false
}

// ---------- 管理面板 ----------
const managerOpen = ref(false)
</script>

<template>
  <div class="folder-bar">
    <div ref="scrollEl" class="chips-scroll" @wheel="onWheel">
      <template v-for="chip in chips" :key="chip.key">
        <div v-if="renamingId === chip.key" class="chip editing" @click.stop>
          <input
            ref="nameInput"
            v-model="nameDraft"
            class="chip-input"
            maxlength="60"
            @keydown.enter.prevent="commitRename"
            @keydown.esc.prevent="renamingId = null"
            @blur="commitRename"
          />
        </div>
        <button
          v-else
          class="chip"
          :class="[
            { active: chip.active, 'lv1': chip.level === 1 },
            { 'drop-target': dragOverKey === chip.key },
          ]"
          @click="setFolder(kind, chip.key === 'all' ? null : chip.key === 'unfiled' ? UNFILED : chip.key)"
          @dblclick="startRename(chip)"
          @dragover="onDragOver($event, chip)"
          @dragleave="onDragLeave(chip)"
          @drop="onDrop($event, chip)"
        >
          <span v-if="chip.level === 1" class="chip-branch">└</span>
          <span class="chip-name">{{ chip.label }}</span>
          <span class="chip-count">{{ chip.count }}</span>
        </button>
      </template>

      <div v-if="creating" class="chip editing" @click.stop>
        <input
          ref="newInput"
          v-model="newName"
          class="chip-input"
          :placeholder="activeRoot ? '子文件夹名' : '文件夹名'"
          maxlength="60"
          @keydown.enter.prevent="commitCreate"
          @keydown.esc.prevent="creating = false"
          @blur="commitCreate"
        />
      </div>

      <button class="chip add" data-tip="新建文件夹" data-tip-dir="bottom" @click="startCreate">
        <FolderPlus :size="13" />
      </button>
      <button
        class="chip add"
        data-tip="管理文件夹（重命名/删除/排序）"
        data-tip-dir="bottom"
        @click="managerOpen = true"
      >
        <Settings2 :size="13" />
      </button>
    </div>

    <FolderManager :kind="kind" :open="managerOpen" @update:open="managerOpen = $event" />
  </div>
</template>

<style scoped>
.folder-bar {
  flex-shrink: 0;
  padding: 0 12px 8px;
}

.chips-scroll {
  display: flex;
  gap: 6px;
  overflow-x: auto;
  scrollbar-width: thin;
  scrollbar-color: var(--scrollbar-thumb) transparent;
  padding-bottom: 2px;
}
.chips-scroll::-webkit-scrollbar {
  height: 5px;
}
.chips-scroll::-webkit-scrollbar-thumb {
  background: var(--scrollbar-thumb);
  border-radius: 3px;
}
.chips-scroll::-webkit-scrollbar-thumb:hover {
  background: var(--text-secondary);
}

.chip {
  position: relative;
  display: inline-flex;
  align-items: center;
  gap: 5px;
  flex-shrink: 0;
  font-size: 12px;
  color: var(--text-secondary);
  background: transparent;
  border: 1px solid transparent;
  border-radius: 7px;
  padding: 4px 9px;
  white-space: nowrap;
  transition:
    background 0.15s ease,
    color 0.15s ease,
    border-color 0.15s ease;
}
.chip:hover {
  background: var(--hover);
  color: var(--text);
}
.chip.active {
  background: var(--bg-card);
  color: var(--text);
  border-color: var(--border);
  font-weight: 500;
}

/* 子文件夹 chip：缩进 + 分支符号，视觉上挂在父级下面 */
.chip.lv1 {
  padding-left: 6px;
  border-left: 2px solid var(--border-light);
  border-radius: 0 7px 7px 0;
  color: var(--text-secondary);
}

.chip-branch {
  color: var(--text-placeholder);
  font-size: 11px;
}

/* 拖动条目经过时的可放置提示 */
.chip.drop-target {
  background: var(--accent-soft);
  border-color: var(--accent);
  color: var(--accent);
}

.chip-name {
  max-width: 96px;
  overflow: hidden;
  text-overflow: ellipsis;
}

.chip-count {
  font-size: 11px;
  color: var(--text-placeholder);
}
.chip.active .chip-count {
  color: var(--accent);
}

.chip.add {
  color: var(--text-placeholder);
}
.chip.add:hover {
  color: var(--accent);
}

.chip.editing {
  background: var(--bg-card);
  border-color: var(--accent);
  padding: 2px 6px;
}

.chip-input {
  width: 96px;
  border: none;
  outline: none;
  background: transparent;
  font-size: 12px;
  color: var(--text);
}
</style>
