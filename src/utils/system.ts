import { invoke } from '@tauri-apps/api/core'
import { openPath, revealItemInDir } from '@tauri-apps/plugin-opener'

/** 读取 data.json 绝对路径；失败返回空串 */
export async function getDataPath(): Promise<string> {
  try {
    return await invoke<string>('data_path')
  } catch {
    return ''
  }
}

/** 在资源管理器中定位数据文件；失败则退化为打开所在目录 */
export async function revealDataFile(path?: string): Promise<void> {
  const p = path || (await getDataPath())
  if (!p) return
  try {
    await revealItemInDir(p)
    return
  } catch {
    /* 继续退化：只打开目录 */
  }
  const sep = p.includes('\\') ? '\\' : '/'
  const dir = p.slice(0, Math.max(p.lastIndexOf(sep), 0))
  if (!dir) return
  try {
    await openPath(dir)
  } catch {
    /* 忽略：用户环境不支持时静默 */
  }
}

/** 字节数 -> 可读体积 */
export function formatBytes(n: number): string {
  if (!n) return '0 B'
  if (n < 1024) return `${n} B`
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`
  return `${(n / (1024 * 1024)).toFixed(2)} MB`
}
