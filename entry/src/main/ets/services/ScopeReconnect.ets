import { AppSessionStore, AppState } from '../models/AppState';
import { OperationLog } from './OperationLog';
import { TailnetController } from './TailnetController';
import { WireGuardController } from './WireGuardController';

let reconnectRunning: Promise<void> | undefined = undefined;

// 由首页保留变更前的签名，待本次连接转换完成后再比较最新设置。
export function scopeReconnectBusy(state: AppState): boolean {
  return reconnectRunning !== undefined || state.connectionBusy || state.protocolSwitchBusy ||
    state.connectionPreviewMode.length > 0 || state.networkPreferencesSaving || state.wireGuard.stopInProgress ||
    (state.wireGuard.connectionEnabled && state.wireGuard.configLoading);
}

export async function reconnectForScope(tailnet: TailnetController,
  wireguard: WireGuardController): Promise<void> {
  const active: Promise<void> | undefined = reconnectRunning;
  if (active !== undefined) { return active; }
  const pending: Promise<void> = runReconnect(tailnet, wireguard);
  reconnectRunning = pending;
  try { await pending; } finally { if (reconnectRunning === pending) { reconnectRunning = undefined; } }
}

// 启停、协议切换、待处理的开关请求和偏好保存期间发起的重启让位给后续状态。
function runReconnect(tailnet: TailnetController, wireguard: WireGuardController): Promise<void> {
  const state: AppState = AppSessionStore.state;
  if (state.connectionBusy || state.protocolSwitchBusy || state.connectionPreviewMode.length > 0 ||
      state.networkPreferencesSaving) { return Promise.resolve(); }
  if (isTailnetActive(state)) { return tailnet.reconnectActiveScope(); }
  if (isWireGuardActive(state)) { return wireguard.reconnectActiveScope(); }
  OperationLog.info('Scope reconnect skipped: no active connection');
  return Promise.resolve();
}

function isTailnetActive(state: AppState): boolean {
  return state.tailscale.connectionEnabled && state.tailscale.connectionPhase === 'connected';
}

function isWireGuardActive(state: AppState): boolean {
  return state.wireGuard.connectionEnabled && state.wireGuard.connectionPhase === 'connected' &&
    !state.wireGuard.stopInProgress;
}
