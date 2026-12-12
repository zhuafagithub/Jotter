/**
 * 全局写盘串行锁。
 *
 * Rust 侧的写入会话是「同一个时间只能有一个文件在写」（begin -> append -> commit 共用一个状态）。
 * 保存（可能一次写多条正文 + 索引）和「粘贴图片落盘」是两条独立的调用链，
 * 一旦交错，后一个 begin 会把前一个会话踢掉，导致对方的 append 报「写入会话尚未开始」——
 * 表现就是偶尔「图片保存失败」或者那一次改动没存上。
 * 这里用一条 Promise 链把所有写入会话串起来，保证每个文件的写入是原子的。
 */
let chain: Promise<unknown> = Promise.resolve()

export function withWriteLock<T>(task: () => Promise<T>): Promise<T> {
  const run = chain.then(task, task)
  // 失败不能把队列打断
  chain = run.then(
    () => undefined,
    () => undefined,
  )
  return run
}
