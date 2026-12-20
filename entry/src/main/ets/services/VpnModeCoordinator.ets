import { AppState, ConnectionMode } from '../models/AppState';
import { TailnetController } from './TailnetController';
import { WireGuardController } from './WireGuardController';
import { OperationLog } from './OperationLog';
import { AppErrorReporter } from './AppErrorReporter';

const STOP_POLL_INTERVAL_MS = 100;
const STOP_TIMEOUT_MS = 15000;

export class VpnModeCoordinator {
  private tailnetController: TailnetController;
  private wireGuardController: WireGuardController;
  private state: AppState | undefined = undefined;
  private transitionTimer: number = -1;
  private transitionGeneration: number = 0;
  private requestGeneration: number = 0;
  private requestedMode: string = '';
  private selectionCheckPending: boolean = false;

  constructor(tailnetController: TailnetController, wireGuardController: WireGuardController) {
    this.tailnetController = tailnetController;
    this.wireGuardController = wireGuardController;
  }

  attach(state: AppState): void {
    this.state = state;
  }

  detach(): void {
    this.finishRequest(this.requestGeneration);
    this.cancelTransition();
    this.state = undefined;
  }

  changeMode(mode: string): void {
    const state: AppState | undefined = this.state;
    if (state === undefined || mode === state.activeMode ||
        (mode !== ConnectionMode.TAILSCALE && mode !== ConnectionMode.WIREGUARD) || state.connectionBusy ||
        state.protocolSwitchBusy) {
      return;
    }
    // activeMode selects a page, not ownership of the running VPN.
    state.activeMode = mode;
    if (this.selectionCheckPending) { this.finishRequest(this.requestGeneration); }
    OperationLog.info(`Mode changed to ${mode === ConnectionMode.TAILSCALE ? 'Tailscale' : 'WireGuard'}`);
  }

  setConnectionEnabled(mode: string, enabled: boolean): void {
    const state: AppState | undefined = this.state;
    if (state === undefined || state.protocolSwitchBusy ||
        (mode !== ConnectionMode.TAILSCALE && mode !== ConnectionMode.WIREGUARD)) { return; }
    // WireGuard 启动中（connecting 且非断开收尾）允许直接关闭开关取消连接；
    // 其余忙碌态一律拒绝。
    const cancellableStart: boolean = mode === ConnectionMode.WIREGUARD && state.connectionBusy &&
      state.wireGuard.connectionPhase === 'connecting' && !state.wireGuard.stopInProgress;
    if (state.connectionBusy && !cancellableStart) { return; }
    if (!enabled) {
      if (this.selectionCheckPending && mode === this.requestedMode) { this.finishRequest(this.requestGeneration); }
      const wasEnabled: boolean = mode === ConnectionMode.TAILSCALE ?
        state.tailscale.connectionEnabled : state.wireGuard.connectionEnabled;
      if (wasEnabled) { void this.setEnabled(mode, false); }
      return;
    }
    // ArkUI can emit onChange when the shared Toggle is rebound to another page.
    // A request that already matches the protocol state must be a no-op.
    if (mode === ConnectionMode.TAILSCALE ? state.tailscale.connectionEnabled :
        state.wireGuard.connectionEnabled) { return; }
    if (mode === ConnectionMode.TAILSCALE ? !state.tailscale.hasSelectedProfiles() :
        !state.wireGuard.configured || state.wireGuard.configLoading ||
        state.wireGuard.selectedCount() === 0) { return; }
    if (this.requestedMode.length > 0) { return; }
    const generation: number = ++this.requestGeneration;
    this.requestedMode = mode;
    state.connectionPreviewMode = mode;
    const previousMode: string = mode === ConnectionMode.TAILSCALE ?
      ConnectionMode.WIREGUARD : ConnectionMode.TAILSCALE;
    if (this.isStopped(previousMode)) {
      void this.startRequested(mode, generation);
      return;
    }
    this.selectionCheckPending = true;
    // 跨协议切换先校验目标选择，普通启动由各控制器校验。
    const validSelection: Promise<boolean> = mode === ConnectionMode.TAILSCALE ?
      this.tailnetController.ensureConnectionAllowed() : this.wireGuardController.ensureConnectionAllowed();
    validSelection.then((allowed: boolean): void => {
      if (!allowed || this.state !== state || generation !== this.requestGeneration ||
        state.connectionBusy || state.protocolSwitchBusy) { return; }
      // 等待校验期间目标可能被取消勾选或已启动，旧决定不能停止原协议。
      if (mode === ConnectionMode.TAILSCALE ? state.tailscale.connectionEnabled ||
        !state.tailscale.hasSelectedProfiles() : state.wireGuard.connectionEnabled ||
        !state.wireGuard.configured || state.wireGuard.configLoading || state.wireGuard.selectedCount() === 0) { return; }
      this.selectionCheckPending = false;
      if (this.isStopped(previousMode)) { void this.startRequested(mode, generation); return; }
      state.protocolSwitchBusy = true;
      if (previousMode === ConnectionMode.TAILSCALE) {
        void this.tailnetController.setConnectionEnabled(false);
      } else {
        this.wireGuardController.stopForModeSwitch();
      }
      this.waitForStop(previousMode, mode, generation);
    }).catch((error: Error): void => {
      if (this.state === state && generation === this.requestGeneration) {
        this.finishRequest(generation);
        AppErrorReporter.report('操作失败', error, '操作失败', false);
      }
    }).finally((): void => {
      if (this.selectionCheckPending) { this.finishRequest(generation); }
    });
  }

  private finishRequest(generation: number): void {
    if (generation !== this.requestGeneration) { return; }
    this.requestGeneration++;
    this.requestedMode = '';
    this.selectionCheckPending = false;
    if (this.state !== undefined) { this.state.connectionPreviewMode = ''; }
  }

  // 等真正的启动状态接管显示，拒绝或异常时清掉当前请求的预显示。
  private async startRequested(mode: string, generation: number): Promise<void> {
    try {
      await this.setEnabled(mode, true);
    } catch (error) {
      if (generation === this.requestGeneration) {
        AppErrorReporter.report('操作失败', error as Error, '操作失败', false);
      }
    } finally {
      this.finishRequest(generation);
    }
  }

  private setEnabled(mode: string, enabled: boolean): Promise<void> {
    return mode === ConnectionMode.TAILSCALE ? this.tailnetController.setConnectionEnabled(enabled) :
      this.wireGuardController.setConnectionEnabled(enabled);
  }

  private waitForStop(previousMode: string, nextMode: string, requestGeneration: number): void {
    this.cancelTransition();
    this.state!.protocolSwitchBusy = true;
    const generation: number = ++this.transitionGeneration;
    const startedAt: number = Date.now();
    this.transitionTimer = setInterval((): void => {
      const state: AppState | undefined = this.state;
      if (state === undefined || generation !== this.transitionGeneration) {
        this.cancelTransition();
        return;
      }
      if (this.isStopped(previousMode)) {
        this.cancelTransition();
        void this.startRequested(nextMode, requestGeneration);
        return;
      }
      const failed: boolean = !state.connectionBusy && (previousMode === ConnectionMode.TAILSCALE ?
        state.tailscale.connectionPhase === 'error' : state.wireGuard.connectionPhase === 'error');
      if (failed || Date.now() - startedAt >= STOP_TIMEOUT_MS) {
        this.cancelTransition();
        this.finishRequest(requestGeneration);
        const message: string = '原协议停止失败或超时，未启动新连接，请返回原协议重试';
        OperationLog.warn('Protocol switch failed: previous protocol stop failed or timed out');
        if (nextMode === ConnectionMode.TAILSCALE) {
          AppErrorReporter.reportConnection(state.tailscale, message,
            'Previous protocol did not stop before the switch deadline');
          state.tailscale.connectionPhase = 'error';
        } else {
          AppErrorReporter.reportConnection(state.wireGuard, message,
            'Previous protocol did not stop before the switch deadline');
          state.wireGuard.connectionPhase = 'error';
        }
      }
    }, STOP_POLL_INTERVAL_MS);
  }

  private isStopped(mode: string): boolean {
    const state: AppState = this.state!;
    if (mode === ConnectionMode.TAILSCALE) {
      return !state.tailscale.connectionEnabled && state.tailscale.connectionPhase === 'disconnected' && !state.connectionBusy;
    }
    return !state.wireGuard.connectionEnabled && state.wireGuard.connectionPhase === 'disconnected' &&
      !state.connectionBusy;
  }

  private cancelTransition(): void {
    if (this.state !== undefined) { this.state.protocolSwitchBusy = false; }
    this.transitionGeneration++;
    if (this.transitionTimer >= 0) {
      clearInterval(this.transitionTimer);
      this.transitionTimer = -1;
    }
  }
}
