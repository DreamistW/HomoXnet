// 连接和断开使用完整操作预算，覆盖 SDK Promise 挂起而尚未进入结果轮询的阶段。
export const CONNECTION_TIMEOUT_MS: number = 30000;
export const DISCONNECTION_TIMEOUT_MS: number = 15000;

export class OperationDeadline {
  private timer: number = -1;
  private revision: number = 0;

  // 代次校验同时拒绝已取消但已经进入事件队列的旧回调。
  start(milliseconds: number, onTimeout: () => void): void {
    this.cancel();
    const revision: number = this.revision;
    this.timer = setTimeout((): void => {
      if (revision !== this.revision) { return; }
      this.timer = -1;
      onTimeout();
    }, milliseconds);
  }

  cancel(): void {
    this.revision++;
    if (this.timer >= 0) { clearTimeout(this.timer); }
    this.timer = -1;
  }

  isActive(): boolean {
    return this.timer >= 0;
  }
}
