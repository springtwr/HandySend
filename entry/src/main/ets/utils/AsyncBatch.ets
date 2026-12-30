// AsyncBatch：受限并发的批处理执行
// 逐项 await 的串行循环在文件数较多时会把整体耗时拉长（每项都要等待一次系统调用往返），
// 选择器/媒体库来源的 URI 单次打开开销更高，串行打开数百个文件会让发送开始前等待数秒。
// 本模块以固定并发度并行推进，并保持「全部完成后返回」的语义。

/** 单批并发上限：并发过高会挤占系统文件服务，过低则与串行无差别。
 * 选择器 / 媒体库来源的 URI 单次打开耗时明显高于沙箱文件，需并发抵消串行开销 */
const BATCH_CONCURRENCY_LIMIT: number = 16;

/**
 * 以受限并发对 [0, count) 依次执行 task。
 *
 * @param count 任务总数（下标范围 [0, count)）
 * @param task 按下标执行的任务回调，返回 Promise
 * @returns 全部任务完成时 resolve
 * @throws 首个任务错误消息（包装为 Error）；任一任务抛错后停止派发新任务，等在途任务结束后抛出
 * @remarks 任务内部若需按序落位，请自行按下标写入预分配的数组（并发完成顺序不保证）
 */
export async function forEachConcurrently(count: number,
  task: (index: number) => Promise<void>): Promise<void> {
  await forEachConcurrentlyWithLimit(count, BATCH_CONCURRENCY_LIMIT, task);
}

/**
 * 与 forEachConcurrently 相同，但允许调用方指定并发上限。
 * 动态照片导出/转码内存峰值较高，需使用低于文件打开场景的并发度。
 *
 * @param count 任务总数（下标范围 [0, count)）
 * @param limit 并发上限（有效值钳制在 1~count）
 * @param task 按下标执行的任务回调，返回 Promise
 * @returns 全部任务完成时 resolve
 * @throws 首个任务错误消息（包装为 Error）；任一任务抛错后停止派发新任务，等在途任务结束后抛出
 */
export async function forEachConcurrentlyWithLimit(count: number, limit: number,
  task: (index: number) => Promise<void>): Promise<void> {
  if (count <= 0) {
    return;
  }
  let next: number = 0;
  let failureMessage: string = '';
  let workers: Array<Promise<void>> = [];
  let workerCount: number = Math.min(Math.max(1, limit), count);

  let worker: () => Promise<void> = async (): Promise<void> => {
    for (;;) {
      if (failureMessage.length > 0) {
        return;
      }
      let index: number = next;
      next = next + 1;
      if (index >= count) {
        return;
      }
      try {
        await task(index);
      } catch (e) {
        // 只保留首个错误：后续任务不再派发
        if (failureMessage.length === 0) {
          failureMessage = String(e);
        }
        return;
      }
    }
  };

  for (let w = 0; w < workerCount; w++) {
    workers.push(worker());
  }
  await Promise.all(workers);
  if (failureMessage.length > 0) {
    throw new Error(failureMessage);
  }
}
