// 发送队列的本地状态；服务层只处理已暂存文件，不感知页面排队与重试语义。
export class TaildropSendStatus {
  static readonly PENDING: string = 'pending';
  static readonly SENDING: string = 'sending';
  static readonly DONE: string = 'done';
  static readonly FAILED: string = 'failed';
  static readonly CANCELLED: string = 'cancelled';
}

// 单条待发送项：pickup URI 已在导入时复制到应用缓存，队列只持有本地路径。
export class TaildropSendItem {
  id: string = '';
  name: string = '';
  path: string = '';
  size: number = 0;
  status: string = TaildropSendStatus.PENDING;
  error: string = '';
  // 传给 TaildropClient 的稳定传输键，取消与完成竞态按它对齐。
  transferId: string = '';
}

// 文件大小使用通用单位，不随界面语言翻译。
export function formatTaildropSize(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) { return '—'; }
  if (bytes < 1024) { return `${Math.floor(bytes)} B`; }
  const units: string[] = ['KB', 'MB', 'GB', 'TB'];
  let value: number = bytes / 1024;
  let index: number = 0;
  while (value >= 1024 && index < units.length - 1) {
    value = value / 1024;
    index++;
  }
  return `${value.toFixed(value >= 100 ? 0 : 1)} ${units[index]}`;
}
