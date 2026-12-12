<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref } from 'vue'
import { getCurrentWindow } from '@tauri-apps/api/window'
import { AlertTriangle, FolderOpen, PenLine, RefreshCw, Undo2, X } from 'lucide-vue-next'
import {
  createNote,
  createTodo,
  flushSave,
  getNote,
  getTodo,
  initStore,
  loadError,
  loadState,
  loadWarning,
  retryLoad,
} from './stores/data'
import { clearSelection, currentFolderId, selectFirstOfView, ui } from './stores/ui'
import { showToast, toast, undoToast } from './stores/toast'
import { revealDataFile } from './utils/system'
import { useTheme } from './composables/useTheme'
import SideNav from './components/SideNav.vue'
import TodoList from './components/TodoList.vue'
import NoteList from './components/NoteList.vue'
import TestView from './components/TestView.vue'
import DetailPanel from './components/DetailPanel.vue'

useTheme()

const activeItem = computed(() => {
  if (!ui.selectedType || !ui.selectedId) return null
  return ui.selectedType === 'todo'
    ? (getTodo(ui.selectedId) ?? null)
    : (getNote(ui.selectedId) ?? null)
})

function onKeydown(event: KeyboardEvent): void {
  const mod = event.ctrlKey || event.metaKey
  if (mod && event.key.toLowerCase() === 'n') {
    event.preventDefault()
    // 在具体文件夹里新建时，直接归到该文件夹；「全部/未分类」则归未分类
    if (ui.view === 'todo') createTodo(currentFolderId('todo'))
    else if (ui.view === 'note') createNote(currentFolderId('note'))
  } else if (event.key === 'Escape') {
    if (ui.selectedType) clearSelection()
  }
}

/** 启动/重试加载成功后的收尾：默认选中第一条 + 提示自动恢复信息 */
function afterLoad(): void {
  if (loadState.value !== 'ok') return
  if (loadWarning.value) {
    showToast(loadWarning.value)
    loadWarning.value = ''
  }
  if (!ui.selectedType && (ui.view === 'todo' || ui.view === 'note')) {
    selectFirstOfView(ui.view)
  }
}

async function onRetryLoad(): Promise<void> {
  await retryLoad()
  afterLoad()
}

let unlistenClose: (() => void) | null = null

// ---------- 中间列表宽度拖拽（260 ~ 560，记忆上次宽度） ----------
const LIST_MIN = 260
const LIST_MAX = 560
const listWidth = ref(Math.min(Math.max(Number(localStorage.getItem('ui.listWidth')) || 300, LIST_MIN), LIST_MAX))
const resizing = ref(false)
let resizeStartX = 0
let resizeStartW = 0

function startResize(e: MouseEvent): void {
  resizing.value = true
  resizeStartX = e.clientX
  resizeStartW = listWidth.value
  document.body.style.cursor = 'col-resize'
  document.body.style.userSelect = 'none'
  window.addEventListener('mousemove', onResize)
  window.addEventListener('mouseup', stopResize)
}

function onResize(e: MouseEvent): void {
  listWidth.value = Math.min(Math.max(resizeStartW + (e.clientX - resizeStartX), LIST_MIN), LIST_MAX)
}

function stopResize(): void {
  resizing.value = false
  document.body.style.cursor = ''
  document.body.style.userSelect = ''
  localStorage.setItem('ui.listWidth', String(listWidth.value))
  window.removeEventListener('mousemove', onResize)
  window.removeEventListener('mouseup', stopResize)
}

onMounted(async () => {
  window.addEventListener('keydown', onKeydown)
  await initStore()
  afterLoad()
  try {
    unlistenClose = await getCurrentWindow().onCloseRequested(async (event) => {
      // 点击关闭：保存数据后隐藏到系统托盘（真正退出需在托盘右键菜单选择「退出」）
      event.preventDefault()
      const ok = await flushSave()
      if (!ok) showToast('保存失败，数据仍在内存中，请检查数据目录后重试')
      await getCurrentWindow().hide()
    })
  } catch (err) {
    console.error('注册关闭钩子失败:', err)
  }
})

onUnmounted(() => {
  window.removeEventListener('keydown', onKeydown)
  unlistenClose?.()
  window.removeEventListener('mousemove', onResize)
  window.removeEventListener('mouseup', stopResize)
})
</script>

<template>
  <div class="app-shell">
    <SideNav />

    <main class="main-col" :style="{ width: `${listWidth}px` }">
      <TodoList v-if="ui.view === 'todo'" />
      <NoteList v-else-if="ui.view === 'note'" />
      <TestView v-else />
    </main>

    <div
      class="list-resizer"
      :class="{ active: resizing }"
      title="拖拽调整列表宽度"
      @mousedown.prevent="startResize"
    />

    <Transition name="detail" mode="out-in">
      <DetailPanel
        v-if="activeItem"
        :key="`${ui.selectedType}-${ui.selectedId}`"
        :item="activeItem"
        :type="ui.selectedType!"
      />
      <div v-else-if="ui.view !== 'test'" key="placeholder" class="detail-placeholder">
        <div class="dp-icon">
          <PenLine :size="20" />
        </div>
        <div class="dp-title">{{ ui.view === 'todo' ? '选一条待办开始' : '选一篇笔记开始' }}</div>
        <div class="dp-sub">按 <kbd>Ctrl</kbd> + <kbd>N</kbd> 新建</div>
      </div>
    </Transition>

    <!-- 初次读取数据时的过渡遮罩，避免先闪一下「还没有待办」 -->
    <Transition name="fade">
      <div v-if="loadState === 'loading'" class="boot-mask">
        <span class="boot-spinner" />
        <span>正在读取数据…</span>
      </div>
    </Transition>

    <!-- 数据读取失败：高优先级提示，此时写入已被禁用，避免覆盖磁盘上的数据 -->
    <Transition name="pop">
      <div v-if="loadState === 'failed'" class="load-banner">
        <AlertTriangle :size="16" class="lb-icon" />
        <div class="lb-text">
          <div class="lb-title">数据读取失败，已暂停写入以保护现有数据</div>
          <div class="lb-detail">{{ loadError }}</div>
        </div>
        <div class="lb-actions">
          <button class="lb-btn primary" @click="onRetryLoad">
            <RefreshCw :size="12" />
            重试
          </button>
          <button class="lb-btn" @click="revealDataFile()">
            <FolderOpen :size="12" />
            打开数据目录
          </button>
        </div>
      </div>
    </Transition>

    <Transition name="toast">
      <div v-if="toast.visible" class="toast">
        <span>{{ toast.message }}</span>
        <button v-if="toast.undo" class="toast-undo" @click="undoToast">
          <Undo2 :size="13" />
          撤销
        </button>
        <button class="toast-close" @click="toast.visible = false">
          <X :size="13" />
        </button>
      </div>
    </Transition>
  </div>
</template>

<style scoped>
.app-shell {
  height: 100%;
  display: flex;
  overflow: hidden;
}

.main-col {
  flex-shrink: 0;
  background: var(--bg-list);
  border-right: 1px solid var(--border-light);
}

/* 列表 / 编辑区分隔拖拽条 */
.list-resizer {
  width: 5px;
  margin: 0 -2px;
  cursor: col-resize;
  flex-shrink: 0;
  position: relative;
  z-index: 5;
  transition: background 0.15s ease;
}
.list-resizer:hover,
.list-resizer.active {
  background: var(--accent-soft);
}

/* 未选中条目时的右侧占位 */
.detail-placeholder {
  flex: 1;
  min-width: 0;
  background: var(--bg);
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  gap: 6px;
  color: var(--text-secondary);
}

.dp-icon {
  width: 48px;
  height: 48px;
  border-radius: 14px;
  background: var(--hover);
  color: var(--text-placeholder);
  display: flex;
  align-items: center;
  justify-content: center;
  margin-bottom: 6px;
}

.dp-title {
  font-size: 14px;
  color: var(--text-secondary);
}

.dp-sub {
  font-size: 12px;
  color: var(--text-placeholder);
}

.dp-sub kbd {
  font-family: inherit;
  font-size: 11px;
  padding: 1px 5px;
  border-radius: 4px;
  border: 1px solid var(--border);
  background: var(--bg-card);
  color: var(--text-secondary);
}

/* 读取数据遮罩 */
.boot-mask {
  position: fixed;
  inset: 0;
  z-index: 98;
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 10px;
  background: var(--bg);
  font-size: 13px;
  color: var(--text-secondary);
}

.boot-spinner {
  width: 16px;
  height: 16px;
  border-radius: 50%;
  border: 2px solid var(--border);
  border-top-color: var(--accent);
  animation: boot-spin 0.7s linear infinite;
}

@keyframes boot-spin {
  to {
    transform: rotate(360deg);
  }
}

/* 读取失败横幅 */
.load-banner {
  position: fixed;
  top: 12px;
  left: 50%;
  transform: translateX(-50%);
  z-index: 95;
  display: flex;
  align-items: center;
  gap: 12px;
  max-width: min(760px, calc(100vw - 48px));
  padding: 11px 14px;
  background: var(--bg-card);
  border: 1px solid rgba(255, 77, 79, 0.45);
  border-radius: 10px;
  box-shadow: var(--shadow-pop);
}

.lb-icon {
  flex-shrink: 0;
  color: var(--red);
}

.lb-text {
  min-width: 0;
}

.lb-title {
  font-size: 13px;
  font-weight: 600;
  color: var(--text);
}

.lb-detail {
  margin-top: 2px;
  font-size: 11.5px;
  line-height: 1.5;
  color: var(--text-secondary);
  word-break: break-all;
  max-height: 48px;
  overflow: auto;
}

.lb-actions {
  display: flex;
  gap: 6px;
  flex-shrink: 0;
}

.lb-btn {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  padding: 5px 10px;
  border-radius: 7px;
  border: 1px solid var(--border);
  background: var(--bg-card);
  font-size: 12px;
  color: var(--text-secondary);
  white-space: nowrap;
  transition:
    border-color 0.15s ease,
    color 0.15s ease;
}
.lb-btn:hover {
  border-color: var(--accent);
  color: var(--accent);
}
.lb-btn.primary {
  background: var(--accent);
  border-color: var(--accent);
  color: #fff;
}
.lb-btn.primary:hover {
  background: var(--accent-hover);
  border-color: var(--accent-hover);
  color: #fff;
}

.toast {
  position: fixed;
  bottom: 24px;
  left: 50%;
  transform: translateX(-50%);
  display: flex;
  align-items: center;
  gap: 10px;
  background: var(--text);
  color: var(--bg);
  font-size: 13px;
  padding: 9px 14px;
  border-radius: 8px;
  box-shadow: var(--shadow-pop);
  z-index: 100;
}

.toast-undo,
.toast-close {
  display: inline-flex;
  align-items: center;
  gap: 3px;
  color: var(--bg);
  opacity: 0.75;
  font-size: 12px;
  transition: opacity 0.15s ease;
}
.toast-undo:hover,
.toast-close:hover {
  opacity: 1;
}
</style>
