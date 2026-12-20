import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { notificationManager } from '@kit.NotificationKit';
import { AppState } from '../models/AppState';
import { VpnLivenessObservation, VpnLivenessStore } from '../network/VpnLivenessStore';
import { OperationLog } from './OperationLog';
import { VpnTransferNotification } from './VpnTransferNotification';

export const KEEP_ALIVE_REFRESH_EVENT: string = 'homoxnet-keep-alive-refresh';

// UIAbility 持有后台任务；PC 与手机共用同一套数据传输任务生命周期。
export class VpnBackgroundKeeper {
  private context: common.UIAbilityContext | undefined = undefined;
  private state: AppState | undefined = undefined;
  private timer: number = -1;
  private taskId: number = -1;
  private notificationId: number = -1;
  private notificationAgent: WantAgent | undefined = undefined;
  private transferNotification: VpnTransferNotification = new VpnTransferNotification();
  private running: boolean = false;
  private suspended: boolean = false;
  private stopping: boolean = false;
  private suppressed: boolean = false;
  private pending: Promise<void> | undefined = undefined;
  private lastAuditAt: number = 0;
  private protectedVpnPid: number = -1;
  private lastObservation: string = '';
  private lastObservationAt: number = 0;
  private cancelListener = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
    if (!this.running || this.stopping || (this.taskId >= 0 && info.id !== this.taskId)) { return; }
    this.running = false;
    this.suspended = false;
    this.taskId = -1;
    this.notificationId = -1;
    this.notificationAgent = undefined;
    this.transferNotification.reset();
    this.protectedVpnPid = -1;
    this.suppressed = true;
    const detail: number = info.reason;
    this.setStatus('cancelled', detail === 4 ? '系统已取消保护：数据传输速率过低' :
      `系统已取消保护（原因 ${detail}）`);
    hilog.warn(0, 'VpnBackgroundKeeper', 'VPN_KEEP_ALIVE CANCELLED|reason=%{public}d|detail=%{public}d',
      info.reason, detail);
    OperationLog.warn(`VPN background task cancelled: reason=${info.reason}, detail=${detail}`);
  };
  private suspendListener = (info: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
    if (!this.running || this.stopping || info.continuousTaskId !== this.taskId) { return; }
    const detail: number = info.suspendReason;
    this.suspended = info.suspendState;
    this.setStatus(this.suspended ? 'suspended' : 'active', this.suspended ?
      '系统已暂停保护，回到前台后恢复' : '系统后台任务已恢复');
    this.lastAuditAt = 0;
    hilog.warn(0, 'VpnBackgroundKeeper',
      'VPN_KEEP_ALIVE SUSPEND|task=%{public}d|suspended=%{public}s|reason=%{public}d|detail=%{public}d',
      this.taskId, String(this.suspended), info.suspendReason, detail);
    OperationLog.warn(`VPN background task suspended: task=${this.taskId}, suspended=${this.suspended}, reason=${info.suspendReason}, detail=${detail}`);
  };
  private activeListener = (info: backgroundTaskManager.ContinuousTaskActiveInfo): void => {
    if (!this.running || this.stopping || info.id !== this.taskId) { return; }
    this.suspended = false;
    this.lastAuditAt = 0;
    this.setStatus('active', '系统后台任务已恢复');
    hilog.info(0, 'VpnBackgroundKeeper', 'VPN_KEEP_ALIVE RESUMED|task=%{public}d', this.taskId);
    OperationLog.info(`VPN background task resumed: task=${this.taskId}`);
  };
  private refreshListener = (): void => { this.retry(); };

  attach(context: common.UIAbilityContext, state: AppState): void {
    this.context = context;
    this.state = state;
    context.eventHub.on(KEEP_ALIVE_REFRESH_EVENT, this.refreshListener);
    try {
      backgroundTaskManager.on('continuousTaskCancel', this.cancelListener);
    } catch (error) {
      OperationLog.error('Background task cancellation observer failed', error);
    }
    if (deviceInfo.sdkApiVersion >= 20) {
      try {
        backgroundTaskManager.on('continuousTaskSuspend', this.suspendListener);
        backgroundTaskManager.on('continuousTaskActive', this.activeListener);
      } catch (error) {
        OperationLog.error('Background task suspension observer failed', error);
      }
    }
    this.timer = setInterval((): void => { this.refresh(); }, 2000);
    this.refresh();
  }

  refresh(): void {
    if (this.pending !== undefined) { return; }
    this.pending = this.reconcile().finally((): void => { this.pending = undefined; });
  }

  retry(): void {
    this.suppressed = false;
    this.lastAuditAt = 0;
    this.refresh();
  }

  async recordSnapshot(sequence: number, simulateDelay: boolean = false): Promise<void> {
    const context: common.UIAbilityContext | undefined = this.context;
    if (context === undefined) { return; }
    await Promise.resolve(this.pending);
    if (simulateDelay && this.context === context) {
      this.pending = this.reconcile(sequence).finally((): void => { this.pending = undefined; });
      await Promise.resolve(this.pending);
    }
    try {
      const tasks: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(context, false);
      const taskActive: boolean = this.running && !this.suspended && tasks.some(
        (task: backgroundTaskManager.ContinuousTaskInfo): boolean =>
          task.abilityName === 'EntryAbility' && task.continuousTaskId === this.taskId);
      const heartbeat: VpnLivenessObservation = VpnLivenessStore.read(context.filesDir);
      const vpnPid: number = this.protectedVpnPid > 0 ? this.protectedVpnPid : heartbeat.pid;
      const ownerState: string = await this.queryVpnOwner(context, vpnPid);
      const notifications: notificationManager.NotificationRequest[] = await notificationManager.getActiveNotifications();
      const notificationListed: boolean = notifications.some(
        (request: notificationManager.NotificationRequest): boolean => request.id === this.notificationId);
      hilog.info(0, 'VpnBackgroundKeeper',
        'VPN_KEEP_ALIVE_SNAPSHOT|sequence=%{public}d|enabled=%{public}s|task_active=%{public}s|task=%{public}d|tun_live=%{public}s|phase=%{public}s|vpn_pid=%{public}d|vpn_owner=%{public}s|heartbeat=%{public}s|age_ms=%{public}d|probe=%{public}s|notification=%{public}d|notification_listed=%{public}s|transfer_status=%{public}s|last_transfer_update_ms=%{public}d|task_suspended=%{public}s',
        sequence, String(this.state?.backgroundKeepAliveEnabled === true), String(taskActive), this.taskId,
        String(heartbeat.state === 'fresh'), this.state?.backgroundKeepAlivePhase ?? 'unknown', vpnPid,
        ownerState, heartbeat.state, heartbeat.ageMs, simulateDelay ? 'delayed-heartbeat' : 'none',
        this.notificationId, String(notificationListed), this.transferNotification.status,
        this.transferNotification.lastPublishedAt, String(this.suspended));
    } catch (_) {
      hilog.error(0, 'VpnBackgroundKeeper', 'VPN_KEEP_ALIVE_SNAPSHOT|sequence=%{public}d|error=query-failed', sequence);
    }
  }

  async detach(): Promise<void> {
    const context: common.UIAbilityContext | undefined = this.context;
    this.context = undefined;
    if (this.timer >= 0) { clearInterval(this.timer); this.timer = -1; }
    context?.eventHub.off(KEEP_ALIVE_REFRESH_EVENT, this.refreshListener);
    try { backgroundTaskManager.off('continuousTaskCancel', this.cancelListener); } catch (_) {}
    if (deviceInfo.sdkApiVersion >= 20) {
      try { backgroundTaskManager.off('continuousTaskSuspend', this.suspendListener); } catch (_) {}
      try { backgroundTaskManager.off('continuousTaskActive', this.activeListener); } catch (_) {}
    }
    await Promise.resolve(this.pending);
    if (context !== undefined) { await this.stop(context, 'ability-destroyed'); }
    this.state = undefined;
  }

  private enabled(context: common.UIAbilityContext): boolean {
    return this.context === context && this.state?.backgroundKeepAliveEnabled === true;
  }

  private async queryVpnOwner(context: common.UIAbilityContext, pid: number): Promise<string> {
    return VpnLivenessStore.queryOwner(context.filesDir, pid);
  }

  private observe(action: string, reason: string, heartbeat: VpnLivenessObservation,
    ownerState: string, sequence: number = 0): void {
    const key: string = `${action}|${reason}|${heartbeat.state}|${ownerState}|${this.protectedVpnPid}`;
    if (action !== 'STOPPED' && sequence === 0 && this.lastObservation === key &&
      Date.now() - this.lastObservationAt < 30000) { return; }
    this.lastObservation = key;
    this.lastObservationAt = Date.now();
    hilog.info(0, 'VpnBackgroundKeeper',
      'VPN_KEEP_ALIVE %{public}s|reason=%{public}s|task=%{public}d|vpn_pid=%{public}d|heartbeat=%{public}s|age_ms=%{public}d|vpn_owner=%{public}s|sequence=%{public}d',
      action, reason, this.taskId, this.protectedVpnPid, heartbeat.state, heartbeat.ageMs, ownerState, sequence);
  }

  private async reconcile(delayedHeartbeatSequence: number = 0): Promise<void> {
    const context: common.UIAbilityContext | undefined = this.context;
    if (context === undefined) { return; }
    if (!this.enabled(context)) {
      await this.stop(context, 'preference-disabled');
      if (!this.running) {
        if (this.suppressed && this.state?.backgroundKeepAliveEnabled) { return; }
        this.suppressed = false;
        this.setStatus(this.state?.backgroundKeepAliveEnabled ? 'waiting' : 'disabled',
          this.state?.backgroundKeepAliveEnabled ? '已开启，等待 VPN 连接' : '未开启');
      }
      return;
    }
    if (this.suppressed) { return; }
    const heartbeat: VpnLivenessObservation = VpnLivenessStore.read(context.filesDir);
    // Debug snapshot simulates scheduling delay without changing the real TUN,
    // heartbeat file, credentials, network, or notification.
    if (delayedHeartbeatSequence > 0 && heartbeat.state === 'fresh') {
      heartbeat.state = 'delayed';
      heartbeat.ageMs = 30000;
    }
    try {
      if (this.running) {
        if (heartbeat.state === 'stopped' && heartbeat.pid === this.protectedVpnPid) {
          await this.stop(context, 'tun-stopped', heartbeat);
          if (!this.running) { this.setStatus('waiting', '已开启，等待 VPN 连接'); }
          return;
        }
        if (heartbeat.state !== 'fresh' || heartbeat.pid !== this.protectedVpnPid) {
          const ownerState: string = await this.queryVpnOwner(context, this.protectedVpnPid);
          if (!this.enabled(context)) { await this.stop(context, 'intent-changed', heartbeat); return; }
          if (!this.running || this.suppressed) { return; }
          if (ownerState === 'missing') {
            await this.stop(context, 'vpn-owner-missing', heartbeat, ownerState);
            if (!this.running) { this.setStatus('waiting', '已开启，等待 VPN 连接'); }
            return;
          }
          // A delayed/missing file or a failed ownership query does not prove
          // termination. Keep existing ownership; never cycle DATA_TRANSFER.
          this.observe('HELD', 'heartbeat-unconfirmed', heartbeat, ownerState, delayedHeartbeatSequence);
        }
        if (Date.now() - this.lastAuditAt >= 30000) {
          this.lastAuditAt = Date.now();
          const tasks: backgroundTaskManager.ContinuousTaskInfo[] =
            await backgroundTaskManager.getAllContinuousTasks(context, true);
          if (!this.running || this.suppressed) { return; }
          if (!tasks.some((task: backgroundTaskManager.ContinuousTaskInfo): boolean =>
            task.abilityName === 'EntryAbility' && (this.taskId < 0 || task.continuousTaskId === this.taskId))) {
            this.running = false;
            this.suspended = false;
            this.taskId = -1;
            this.notificationId = -1;
            this.notificationAgent = undefined;
            this.transferNotification.reset();
            this.protectedVpnPid = -1;
            this.suppressed = true;
            this.setStatus('cancelled', '系统后台任务已失效，请重新申请');
            OperationLog.warn('VPN background task audit: task no longer active');
          } else {
            const current: backgroundTaskManager.ContinuousTaskInfo | undefined = tasks.find(
              (task: backgroundTaskManager.ContinuousTaskInfo): boolean => task.continuousTaskId === this.taskId);
            this.suspended = current?.suspendState === true;
            this.setStatus(this.suspended ? 'suspended' : 'active', this.suspended ?
              '系统已暂停保护，回到前台后恢复' : '系统后台任务已申请');
          }
        }
        if (this.suspended) { return; }
        const task: number = this.taskId;
        const notification: number = this.notificationId;
        const pid: number = this.protectedVpnPid;
        await this.transferNotification.update(task, notification, this.notificationAgent, (): boolean =>
          this.enabled(context) && this.running && !this.stopping && !this.suppressed &&
          this.taskId === task && this.notificationId === notification && this.protectedVpnPid === pid &&
          VpnLivenessStore.queryOwner(context.filesDir, pid) === 'present', heartbeat.connectedAt ?? 0);
        return;
      }
      // Only a fresh TUN sample from the matching PID's held kernel file lock
      // can acquire a NEW task. Retaining an existing task uses a different rule.
      if (heartbeat.state !== 'fresh' || heartbeat.pid <= 0) {
        this.setStatus('waiting', '已开启，等待 VPN 连接');
        return;
      }
      const ownerState: string = await this.queryVpnOwner(context, heartbeat.pid);
      if (!this.enabled(context)) { return; }
      if (ownerState !== 'present') {
        this.observe('WAITING', 'vpn-owner-unconfirmed', heartbeat, ownerState);
        this.setStatus('waiting', '已开启，等待 VPN 所有权确认');
        return;
      }
      this.setStatus('starting', '正在申请系统后台任务');
      // 用户主动开启保活时请求通知授权，避免任务已建立但计时通知被系统拒绝。
      if (!await notificationManager.isNotificationEnabled()) {
        try {
          await new Promise<void>((resolve, reject): void => {
            notificationManager.requestEnableNotification(context, (error: BusinessError): void => {
              if (error) { reject(error); } else { resolve(); }
            });
          });
        } catch (error) {
          // 通知已被系统禁用时，授权请求不会弹框，改为打开通知设置页。
          if ((error as BusinessError).code !== 1600004) {
            throw new Error(`Notification authorization failed: ${(error as BusinessError).code}`);
          }
          await notificationManager.openNotificationSettings(context);
        }
        if (!this.enabled(context) || !await notificationManager.isNotificationEnabled()) { return; }
      }
      const agent = await wantAgent.getWantAgent({
        wants: [{ bundleName: context.applicationInfo.name, moduleName: 'entry', abilityName: 'EntryAbility' }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 4277,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      const latest: VpnLivenessObservation = VpnLivenessStore.read(context.filesDir);
      if (!this.enabled(context) || latest.state !== 'fresh' || latest.pid !== heartbeat.pid) { return; }
      if (VpnLivenessStore.queryOwner(context.filesDir, heartbeat.pid) !== 'present') {
        this.setStatus('waiting', '已开启，等待 VPN 所有权确认');
        return;
      }
      const notification: backgroundTaskManager.ContinuousTaskNotification =
        await backgroundTaskManager.startBackgroundRunning(context,
          ['dataTransfer'], agent);
      this.running = true;
      this.suspended = false;
      this.taskId = notification.continuousTaskId ?? -1;
      this.notificationId = notification.notificationId;
      this.notificationAgent = agent;
      this.transferNotification.reset();
      this.protectedVpnPid = heartbeat.pid;
      this.lastAuditAt = 0;
      if (!this.enabled(context)) { await this.stop(context, 'intent-changed'); return; }
      if (VpnLivenessStore.queryOwner(context.filesDir, heartbeat.pid) === 'missing') {
        await this.stop(context, 'vpn-owner-ended-during-request');
        if (!this.running) { this.setStatus('waiting', '已开启，等待 VPN 连接'); }
        return;
      }
      this.setStatus('active', '系统后台任务已申请');
      hilog.info(0, 'VpnBackgroundKeeper', 'VPN_KEEP_ALIVE ACTIVE|task=%{public}d|vpn_pid=%{public}d',
        this.taskId, this.protectedVpnPid);
      OperationLog.info('VPN background task acquired: DATA_TRANSFER');
      await this.reconcile();
    } catch (error) {
      if (this.suppressed && !this.running) { return; }
      this.suppressed = !this.running;
      const code: number = (error as BusinessError).code ?? -1;
      this.setStatus('error', `系统后台任务申请或查询失败（错误 ${code}），请重试`);
      OperationLog.error('VPN background task request or audit failed', error);
    }
  }

  private async stop(context: common.UIAbilityContext, reason: string,
    heartbeat?: VpnLivenessObservation, ownerState: string = 'unchecked'): Promise<void> {
    if (!this.running) { return; }
    this.stopping = true;
    try {
      await backgroundTaskManager.stopBackgroundRunning(context);
      this.observe('STOPPED', reason, heartbeat ?? VpnLivenessStore.read(context.filesDir), ownerState);
      OperationLog.info(`VPN background task released: reason=${reason}, vpn_pid=${this.protectedVpnPid}`);
      this.running = false;
      this.suspended = false;
      this.taskId = -1;
      this.notificationId = -1;
      this.notificationAgent = undefined;
      this.transferNotification.reset();
      this.protectedVpnPid = -1;
    } catch (error) {
      this.setStatus('error', '系统后台任务释放失败，请重试');
      OperationLog.error('VPN background task release failed', error);
    } finally {
      this.stopping = false;
    }
  }

  private setStatus(phase: string, status: string): void {
    if (this.state !== undefined) {
      this.state.backgroundKeepAlivePhase = phase;
      this.state.backgroundKeepAliveStatus = status;
    }
  }
}
