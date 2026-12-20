// native 会话启动返回非 running 状态时抛出；
// 堆栈只指向 throw 站没有增量信息，detail 直接使用可读 message + 原始状态 JSON。
export class WireGuardNativeStatusError extends Error {
  readonly nativeStatus: string;

  constructor(message: string, nativeStatus: string) {
    super(message);
    this.nativeStatus = nativeStatus;
  }
}
