import { common } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog, hiAppEvent } from '@kit.PerformanceAnalysisKit';
import { AppState } from '../models/AppState';
import { VpnLivenessStore } from '../network/VpnLivenessStore';
import { TailnetRecoveryConfig, TailnetRecoveryStore } from './TailnetRecoveryStore';
import { TailnetProfileStore } from './TailnetProfileStore';
import { TailnetRuntimeStore } from './TailnetRuntimeStore';
import { AppPreferences } from '../services/AppPreferences';
import { AppErrorReporter } from '../services/AppErrorReporter';
import { OperationLog } from '../services/OperationLog';

export const VPN_RECOVERY_EVENT: string = 'homoxnet-vpn-recovery';
const START_TIMEOUT_MS = 90000;
const MAX_ATTEMPTS = 3;
// 两条启动路径的默认结果文件不同；档案路径与手动连接共用窗口重建凭据。
const RECOVERY_RESULT_FILE = 'vpn-recovery-result.txt';
const PROFILE_RESULT_FILE = 'homoxnet-vpn-result.txt';

// Runs only while the UI process is scheduled. Neither timers nor APP_KILLED
// wake a suspended/dead process. Never claim this is a platform keep-alive.
export class VpnRecoveryMonitor {
  private context: common.UIAbilityContext | undefined = undefined;
  private state: AppState | undefined = undefined;
  private timer: number = -1;
  private startingAt: number = -1;
  private oldPid: number = -1;
  // 只恢复本次挂载期间亲眼确认在线的隧道；磁盘心跳和账号勾选不是启动授权。
  private observedOwnerPid: number = -1;
  private attempts: number = 0;
  private nextAttemptAt: number = 0;
  private generation: number = 0;
  private foreground: boolean = false;
  private watcher: hiAppEvent.Watcher | undefined = undefined;
  private expectedPreviousGeneration: number = 0;
  private profileTrace: string = '';

  attach(context: common.UIAbilityContext, state: AppState): void {
    this.observedOwnerPid = -1;
    this.context = context;
    this.state = state;
    this.timer = setInterval((): void => { this.refresh(); }, 5000);
    const watcher: hiAppEvent.Watcher = {
      name: 'homoxnetVpnKilled',
      appEventFilters: [{ domain: hiAppEvent.domain.OS, names: [hiAppEvent.event.APP_KILLED] }],
      onReceive: (_domain: string, groups: hiAppEvent.AppEventGroup[]): void => {
        for (const group of groups) {
          for (const info of group.appEventInfos) {
            const reason: Object | undefined = info.params['reason'];
            const safeReason: string = typeof reason === 'string' ? reason.replace(/[^A-Za-z0-9_()]/g, '').slice(0, 80) : 'unknown';
            OperationLog.warn(`VPN application kill report: reason=${safeReason}`);
            hilog.warn(0, 'VpnRecoveryMonitor', 'VPN_APP_KILLED|reason=%{public}s', safeReason);
          }
        }
        this.refresh();
      }
    };
    try { hiAppEvent.addWatcher(watcher); this.watcher = watcher; } catch (error) {
      OperationLog.error('VPN kill observer failed', error);
    }
  }

  setForeground(foreground: boolean): void {
    this.foreground = foreground;
    if (foreground) { this.refresh(); }
  }

  detach(): void {
    if (this.startingAt >= 0) { this.finish('cancelled'); }
    this.generation++;
    if (this.timer >= 0) { clearInterval(this.timer); this.timer = -1; }
    if (this.watcher !== undefined) {
      try { hiAppEvent.removeWatcher(this.watcher); } catch (_) {}
      this.watcher = undefined;
    }
    this.context = undefined;
    this.state = undefined;
  }

  refresh(): void {
    const context: common.UIAbilityContext | undefined = this.context;
    const state: AppState | undefined = this.state;
    if (context === undefined || state === undefined) { return; }
    // 首次升级时，旧文件可能仍存在，等待档案导入结束后再选择启动路径。
    if (this.startingAt < 0 && !state.tailscale.profilesLoaded) { return; }
    const config: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.load(context.filesDir);
    // Browsing the WireGuard page does not change the running VPN protocol.
    // Persisted intent and actual competing operations decide recovery.
    const permitted: boolean = config?.desired === true &&
      !state.protocolSwitchBusy && !state.wireGuard.connectionEnabled &&
      (!state.connectionBusy || this.startingAt >= 0) &&
      !TailnetRecoveryStore.isWebAuthorizationPending(context.filesDir);
    if (!permitted) {
      if (!config?.desired || state.protocolSwitchBusy || state.wireGuard.connectionEnabled) {
        this.observedOwnerPid = -1;
      }
      // Explicit stop, logout and mode changes win over an in-flight recovery.
      if (this.startingAt >= 0) { this.finish('cancelled'); }
      return;
    }
    const heartbeat = VpnLivenessStore.read(context.filesDir);
    const owner: string = VpnLivenessStore.queryOwner(context.filesDir, heartbeat.pid);
    if (heartbeat.state === 'stopped' || heartbeat.mode === 'wireguard') {
      this.observedOwnerPid = -1;
    }
    if (this.startingAt >= 0) {
      if (owner === 'present' && heartbeat.state === 'fresh' && heartbeat.pid !== this.oldPid &&
          this.sessionReady(context.filesDir, config!)) {
        hilog.info(0, 'VpnRecoveryMonitor',
          'VPN_AUTO_RECOVERY READY|old_pid=%{public}d|new_pid=%{public}d|attempt=%{public}d|generation=%{public}d',
          this.oldPid, heartbeat.pid, this.attempts, config!.recoveryGeneration);
        OperationLog.info(`VPN automatic recovery ready: old_pid=${this.oldPid}, new_pid=${heartbeat.pid}`);
        this.attempts = 0;
        this.observedOwnerPid = heartbeat.pid;
        this.finish('ready');
      } else if (heartbeat.state === 'stopped' && heartbeat.pid !== this.oldPid ||
          Date.now() - this.startingAt >= START_TIMEOUT_MS) {
        this.finish('failed');
      }
      return;
    }
    if (owner === 'present') {
      if (heartbeat.state === 'fresh' && heartbeat.mode === 'tailscale' &&
          state.tailscale.connectionEnabled && state.tailscale.connectionPhase === 'connected') {
        this.observedOwnerPid = heartbeat.pid;
        this.attempts = 0;
      }
      return;
    }
    // 冷启动、覆盖升级、旧进程残留都必须等用户手动打开连接开关。
    if (heartbeat.pid !== this.observedOwnerPid) { return; }
    // Stopped samples come from normal engine cleanup, not an unannounced exit.
    // Unknown locks, missing/invalid samples, and fresh-but-unlocked leftovers
    // are distinguished: only the last is a confirmed departed VPN owner.
    if (owner !== 'missing' || heartbeat.pid <= 0 || heartbeat.state === 'stopped' ||
        heartbeat.state === 'unreadable' || (!this.foreground && !state.backgroundKeepAliveEnabled) ||
        Date.now() < this.nextAttemptAt || this.attempts >= MAX_ATTEMPTS) { return; }
    this.oldPid = heartbeat.pid;
    this.expectedPreviousGeneration = config!.recoveryGeneration;
    this.startingAt = Date.now();
    this.attempts++;
    const generation: number = ++this.generation;
    this.profileTrace = TailnetProfileStore.hasDocument(context.filesDir) ? `${this.startingAt}-${generation}` : '';
    state.connectionBusy = true;
    state.tailscale.connectionEnabled = false;
    state.tailscale.connectionPhase = 'connecting';
    state.tailscale.connectionError = '';
    this.clearRecoveryResult(context);
    context.eventHub.emit(VPN_RECOVERY_EVENT, 'starting');
    hilog.info(0, 'VpnRecoveryMonitor', 'VPN_AUTO_RECOVERY START|old_pid=%{public}d|attempt=%{public}d',
      this.oldPid, this.attempts);
    OperationLog.info(`VPN automatic recovery requested: old_pid=${this.oldPid}, attempt=${this.attempts}`);
    const parameters: Record<string, Object> = { 'tunnelMode': 'tailscale', 'launchSource': 'owner-exit-recovery' };
    if (this.profileTrace.length > 0) {
      parameters['multiTailnet'] = true;
      parameters['connectionTraceId'] = this.profileTrace;
      parameters['resultFile'] = PROFILE_RESULT_FILE;
      parameters['acceptSubnetRoutes'] = AppPreferences.readAcceptSubnetRoutes(context, config!.acceptSubnetRoutes ?? true);
      parameters['useTailnetDns'] = AppPreferences.readUseTailnetDns(context, config!.useTailnetDns ?? true);
      parameters['allowLocalLanAccess'] = AppPreferences.readAllowLocalLanAccess(context, config!.allowLocalLanAccess ?? false);
    }
    vpnExtension.startVpnExtensionAbility({
      bundleName: context.applicationInfo.name, abilityName: 'HomoXnetVpnExtension', parameters
    }).catch((error: Error): void => {
      if (this.context !== context || this.generation !== generation) { return; }
      OperationLog.error('VPN automatic recovery request failed', error);
      this.finish('failed', AppErrorReporter.safeDetail(error));
    });
  }

  // 档案引擎发布逐账号运行快照，不递增旧版 recoveryGeneration。
  private sessionReady(filesDir: string, config: TailnetRecoveryConfig): boolean {
    if (this.profileTrace.length > 0) {
      const runtime = TailnetRuntimeStore.load(filesDir, 'legacy-default', this.profileTrace);
      return runtime?.phase === 'connected' && runtime.updatedAt >= this.startingAt;
    }
    const status = TailnetRecoveryStore.loadProductStatus(filesDir);
    return status?.updatedAt !== undefined && status.updatedAt > this.startingAt &&
      status.traceId !== undefined && status.traceId.length > 0 &&
      config.recoveryGeneration > this.expectedPreviousGeneration;
  }

  private finish(result: string, detail: string = ''): void {
    this.startingAt = -1;
    this.generation++;
    this.nextAttemptAt = Date.now() + Math.min(120000, 10000 * Math.pow(2, this.attempts));
    if (this.state !== undefined) {
      if (!this.state.protocolSwitchBusy && !this.state.wireGuard.connectionEnabled &&
          this.state.wireGuard.connectionPhase !== 'connecting') {
        this.state.connectionBusy = false;
      }
      this.state.tailscale.connectionEnabled = result === 'ready';
      this.state.tailscale.connectionPhase = result === 'ready' ? 'connected' : result === 'cancelled' ? 'disconnected' : 'error';
      if (result === 'failed') {
        // Extension 的 FAIL 快照直接进错误弹窗，不再只留在 hilog。
        const failure: string = detail.length > 0 ? detail : this.resultFailureDetail();
        AppErrorReporter.reportConnection(this.state.tailscale, 'VPN 自动恢复失败，请重新连接',
          failure.length > 0 ? failure : 'VPN recovery result=failed');
      } else {
        this.state.tailscale.connectionError = '';
        this.state.tailscale.connectionErrorDetail = '';
      }
    }
    this.context?.eventHub.emit(VPN_RECOVERY_EVENT, result, result === 'ready' ? this.profileTrace : '');
    if (result !== 'ready') {
      hilog.warn(0, 'VpnRecoveryMonitor', 'VPN_AUTO_RECOVERY FINISHED|result=%{public}s|attempt=%{public}d', result, this.attempts);
      OperationLog.warn(`VPN automatic recovery finished: result=${result}, attempt=${this.attempts}`);
    }
  }

  private clearRecoveryResult(context: common.UIAbilityContext): void {
    try {
      fileIo.unlinkSync(`${context.filesDir}/${this.profileTrace ? PROFILE_RESULT_FILE : RECOVERY_RESULT_FILE}`);
    } catch (_) {
    }
  }

  // 解析引擎默认结果文件中的 FAIL detail 段；文件缺失或非失败结果返回空串。
  private resultFailureDetail(): string {
    const context: common.UIAbilityContext | undefined = this.context;
    if (context === undefined) { return ''; }
    try {
      const result: string = fileIo.readTextSync(`${context.filesDir}/${this.profileTrace ? PROFILE_RESULT_FILE : RECOVERY_RESULT_FILE}`);
      if (!result.startsWith('FAIL|')) { return ''; }
      const offset: number = result.indexOf('|detail=');
      if (offset < 0) { return result.trim(); }
      const traceOffset: number = result.lastIndexOf('|trace=');
      return result.substring(offset + 8, traceOffset > offset ? traceOffset : result.length);
    } catch (_) {
      return '';
    }
  }
}
