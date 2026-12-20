import { WantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppLocalization } from '../localization/AppLocalization';

// 更新系统后台任务通知；计时来自 VPN 会话，不伪造下载进度。
export class VpnTransferNotification {
  private phase: string = 'waiting';
  private publishedAt: number = 0;
  private startedAt: number = 0;
  private sessionId: number = -1;
  private attemptedAt: number = 0;

  reset(): void {
    this.attemptedAt = 0;
    this.phase = 'waiting';
    this.publishedAt = 0;
    this.startedAt = 0;
    this.sessionId = -1;
  }
  get status(): string { return this.phase; }
  get lastPublishedAt(): number { return this.publishedAt; }

  async update(taskId: number, notificationId: number, agent: WantAgent | undefined,
    isCurrent: () => boolean, connectedAt: number = 0): Promise<void> {
    if (notificationId < 0 || !isCurrent()) { return; }
    if (this.sessionId !== taskId) {
      this.sessionId = taskId;
      this.startedAt = connectedAt > 0 && connectedAt <= Date.now() ? connectedAt : Date.now();
      this.publishedAt = 0;
    }
    if (this.attemptedAt > 0 && Date.now() - this.attemptedAt >= 0 && Date.now() - this.attemptedAt < 10000) { return; }
    this.attemptedAt = Date.now();
    const start: number = this.startedAt;
    const seconds: number = Math.max(0, Math.floor((Date.now() - start) / 1000));
    const duration: string = `${Math.floor(seconds / 3600).toString().padStart(2, '0')}:` +
      `${Math.floor(seconds % 3600 / 60).toString().padStart(2, '0')}:` +
      `${(seconds % 60).toString().padStart(2, '0')}`;
    try {
      // PC 与手机共用系统创建的长时任务通知，只展示连接时长。
      await notificationManager.publish({
        id: notificationId, updateOnly: true, wantAgent: agent,
        isOngoing: true, tapDismissed: false,
        notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
        template: { name: 'downloadTemplate', data: {
          title: 'HomoXnet', fileName: `${AppLocalization.text('服务已连接')} · ${duration}` } },
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
          systemLiveView: { typeCode: 8, title: 'HomoXnet',
            text: `${AppLocalization.text('服务已连接')} · ${duration}`,
            time: { initialTime: seconds * 1000, isCountDown: false, isPaused: false, isInTitle: true } }
        }
      });
      if (!isCurrent() || this.startedAt !== start || this.sessionId !== taskId) { return; }
      this.phase = 'published';
      this.publishedAt = Date.now();
      hilog.info(0, 'VpnTransferNotification',
        'VPN_CONNECTION_NOTIFICATION UPDATED|task=%{public}d|notification=%{public}d|connected_at=%{public}d|duration_seconds=%{public}d',
        taskId, notificationId, start, seconds);
    } catch (error) {
      if (!isCurrent() || this.startedAt !== start || this.sessionId !== taskId) { return; }
      this.phase = (error as BusinessError).code === 1600007 ? 'missing' : 'error';
      hilog.warn(0, 'VpnTransferNotification',
        'VPN_CONNECTION_NOTIFICATION FAILED|task=%{public}d|notification=%{public}d|code=%{public}d',
        taskId, notificationId, (error as BusinessError).code ?? -1);
    }
  }
}
