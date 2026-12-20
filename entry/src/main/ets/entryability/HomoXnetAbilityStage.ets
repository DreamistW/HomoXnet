import { AbilityStage, AbilityConstant } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { TailnetRecoveryStore } from '../recovery/TailnetRecoveryStore';
import { TailnetProfileStore } from '../recovery/TailnetProfileStore';
import { AppSessionStore } from '../models/AppState';
import { WireGuardTunnelState } from '../models/WireGuardState';
import { VpnLivenessStore } from '../network/VpnLivenessStore';
import { VpnCardStatus } from '../vpncard/VpnCardStatus';

const VPN_STOP_WAIT_MS: number = 1500;
const PROFILE_FLUSH_WAIT_MS: number = 300;

export default class HomoXnetAbilityStage extends AbilityStage {
  private termination: Promise<AbilityConstant.PrepareTermination> | undefined = undefined;
  private vpnStop: Promise<void> | undefined = undefined;

  // 账号数据在加密数据库中；退出前先把 Context 登记并加载投影，才能正确落库停止意图。
  onCreate(): void {
    TailnetProfileStore.configure(this.context);
    void TailnetProfileStore.initialize(this.context.filesDir).catch((): void => {
    });
  }

  onPrepareTerminationAsync(): Promise<AbilityConstant.PrepareTermination> {
    if (this.termination === undefined) {
      this.termination = this.stopBeforeExit();
    }
    return this.termination;
  }

  private async stopBeforeExit(): Promise<AbilityConstant.PrepareTermination> {
    const startedAt: number = Date.now();
    hilog.info(0x0000, 'HomoXnetExit', 'PC_APP_EXIT REQUESTED');
    if (this.isKnownIdle()) {
      hilog.info(0x0000, 'HomoXnetExit', 'PC_APP_EXIT IDLE_EXIT elapsedMs=%{public}d', Date.now() - startedAt);
      return AbilityConstant.PrepareTermination.TERMINATE_IMMEDIATELY;
    }

    // 先同步登记停止意图，并在后台继续完成数据库初始化与落库。
    const persistence: Promise<void> = this.persistStoppedIntent('before-stop');
    hilog.info(0x0000, 'HomoXnetExit', 'PC_APP_EXIT STOP_REQUESTED elapsedMs=%{public}d', Date.now() - startedAt);

    try {
      const stopCompleted: boolean = await this.waitFor(this.requestVpnStop(), VPN_STOP_WAIT_MS);
      if (!stopCompleted && this.isKnownIdle()) {
        hilog.info(0x0000, 'HomoXnetExit',
          'PC_APP_EXIT VPN_STOP_TIMEOUT_IDLE_CONFIRMED elapsedMs=%{public}d', Date.now() - startedAt);
      } else if (!stopCompleted) {
        hilog.error(0x0000, 'HomoXnetExit',
          'PC_APP_EXIT CANCELLED_STOP_TIMEOUT elapsedMs=%{public}d', Date.now() - startedAt);
        this.termination = undefined;
        return AbilityConstant.PrepareTermination.CANCEL;
      }
    } catch (error) {
      const code: number = (error as BusinessError).code ?? -1;
      if (code !== 16000001) {
        hilog.error(0x0000, 'HomoXnetExit',
          'PC_APP_EXIT CANCELLED_STOP_FAILED step=vpn-stop code=%{public}d detail=%{public}s', code,
          (error as BusinessError).message ?? 'unknown');
        this.termination = undefined;
        return AbilityConstant.PrepareTermination.CANCEL;
      }
      // Ability 不存在表示 VPN Extension 已经停止，无需阻止应用退出。
      hilog.info(0x0000, 'HomoXnetExit', 'PC_APP_EXIT VPN_ALREADY_STOPPED code=%{public}d', code);
    }

    const flushCompleted: boolean = await this.waitFor(persistence, PROFILE_FLUSH_WAIT_MS);
    if (!flushCompleted) {
      hilog.warn(0x0000, 'HomoXnetExit',
        'PC_APP_EXIT PERSIST_TIMEOUT step=before-stop elapsedMs=%{public}d', Date.now() - startedAt);
    }
    hilog.info(0x0000, 'HomoXnetExit', 'PC_APP_EXIT VPN_STOPPED elapsedMs=%{public}d', Date.now() - startedAt);
    return AbilityConstant.PrepareTermination.TERMINATE_IMMEDIATELY;
  }

  // UI、应用内连接状态与 VPN 所有者锁共同确认空闲，避免无隧道时调用慢速系统停止接口。
  private isKnownIdle(): boolean {
    const state = AppSessionStore.state;
    if (state.connectionBusy || state.protocolSwitchBusy || state.tailscale.connectionEnabled ||
        state.tailscale.connectionPhase === 'connecting' || state.tailscale.connectionPhase === 'connected' ||
        state.tailscale.connectionPhase === 'disconnecting' || state.wireGuard.connectionEnabled ||
        state.wireGuard.connectionPhase === 'connecting' || state.wireGuard.connectionPhase === 'connected' ||
        state.wireGuard.connectionPhase === 'disconnecting' || state.wireGuard.stopInProgress ||
        state.wireGuard.tunnels.some((tunnel: WireGuardTunnelState): boolean =>
          tunnel.connectionEnabled || tunnel.connectionPhase === 'connecting' ||
          tunnel.connectionPhase === 'connected' || tunnel.connectionPhase === 'disconnecting')) {
      return false;
    }
    const uiStatus = VpnCardStatus.readUi(this.context.filesDir);
    if (uiStatus.phase !== 'disconnected') { return false; }
    const status = VpnCardStatus.read(this.context.filesDir);
    if (status.phase !== 'disconnected') { return false; }
    const heartbeat = VpnLivenessStore.read(this.context.filesDir);
    if (heartbeat.state === 'fresh' || heartbeat.state === 'delayed' || heartbeat.state === 'stopped') {
      const ownerPid: number = heartbeat.pid > 0 ? heartbeat.pid : status.pid;
      return ownerPid > 0 && VpnLivenessStore.queryOwner(this.context.filesDir, ownerPid) === 'missing';
    }
    // 初次连接前没有心跳文件属于正常状态；仅在 UI 与应用状态也都确认空闲时快速退出。
    return uiStatus.pid <= 0 || VpnLivenessStore.queryOwner(this.context.filesDir, uiStatus.pid) === 'missing';
  }

  // 退出并发请求复用同一次系统停止调用，超时后仍保留未完成的 Promise。
  private requestVpnStop(): Promise<void> {
    if (this.vpnStop === undefined) {
      const pending: Promise<void> = vpnExtension.stopVpnExtensionAbility({
        bundleName: this.context.applicationInfo.name, abilityName: 'HomoXnetVpnExtension'
      });
      this.vpnStop = pending;
      pending.then((): void => {
        if (this.vpnStop === pending) { this.vpnStop = undefined; }
      }, (): void => {
        if (this.vpnStop === pending) { this.vpnStop = undefined; }
      });
    }
    return this.vpnStop;
  }

  // 为系统生命周期回调内的异步等待设定上限，并在完成或超时后清理定时器。
  private async waitFor(promise: Promise<void>, timeoutMs: number): Promise<boolean> {
    let timer: number = -1;
    const timeout: Promise<boolean> = new Promise<boolean>((resolve): void => {
      timer = setTimeout((): void => resolve(false), timeoutMs);
    });
    try {
      return await Promise.race([promise.then((): boolean => true), timeout]);
    } finally {
      if (timer >= 0) { clearTimeout(timer); }
    }
  }

  // 先同步排入停止意图，再在数据库可用时补写并等待本轮队列落库。
  private async persistStoppedIntent(step: string): Promise<void> {
    try {
      TailnetRecoveryStore.markStopped(this.context.filesDir);
    } catch (error) {
      this.logPersistenceFailure(step, 'mark-stopped', error);
    }
    try {
      await TailnetProfileStore.initialize(this.context.filesDir);
    } catch (error) {
      this.logPersistenceFailure(step, 'initialize', error);
    }
    try {
      TailnetRecoveryStore.markStopped(this.context.filesDir);
    } catch (error) {
      this.logPersistenceFailure(step, 'mark-stopped-after-initialize', error);
    }
    try {
      await TailnetProfileStore.flush(this.context.filesDir);
    } catch (error) {
      this.logPersistenceFailure(step, 'flush', error);
    }
  }

  private logPersistenceFailure(step: string, operation: string, error: Error): void {
    const code: number = (error as BusinessError).code ?? -1;
    hilog.error(0x0000, 'HomoXnetExit',
      'PC_APP_EXIT PERSIST_FAILED step=%{public}s operation=%{public}s code=%{public}d', step, operation, code);
  }
}
