import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppSessionStore } from '../models/AppState';
import { WireGuardState, WireGuardTunnelState } from '../models/WireGuardState';
import { WireGuardRepository, WireGuardSelection, WireGuardTunnel } from '../wireguard/WireGuardRepository';

const DOMAIN = 0x0000;
const TAG = 'WireGuardStateSync';
// 调试快照恢复会替换产品库中的隧道记录，通知页面重新读取 ID 和选择状态。
export const WIREGUARD_CONFIG_RESTORED_EVENT: string = 'homoxnet-wireguard-config-restored';

// 把仓储快照投影到 UI 状态，并保留轮询/超时更新的瞬时字段，
// 避免一次刷新把“重试中”或握手时间清掉。
export function projectTunnel(tunnel: WireGuardTunnel, previous?: WireGuardTunnelState): WireGuardTunnelState {
  const next: WireGuardTunnelState = new WireGuardTunnelState();
  next.id = tunnel.id;
  next.name = tunnel.name;
  next.metric = tunnel.metric;
  next.selected = tunnel.selected;
  next.address = tunnel.config.address;
  next.endpoint = tunnel.config.endpoint;
  next.allowedIps = tunnel.config.allowedIps;
  next.dns = tunnel.config.dns;
  next.mtu = tunnel.config.mtu;
  next.revision = tunnel.revision;
  if (previous !== undefined) {
    next.connectionEnabled = previous.connectionEnabled;
    next.connectionPhase = previous.connectionPhase;
    next.connected = previous.connected;
    next.lastHandshakeAt = previous.lastHandshakeAt;
    next.handshakeAgeMs = previous.handshakeAgeMs;
    next.statusStale = previous.statusStale;
    next.receivedBytes = previous.receivedBytes;
    next.sentBytes = previous.sentBytes;
    next.connectionError = previous.connectionError;
    next.connectionErrorDetail = previous.connectionErrorDetail;
    next.connectionErrorTitle = previous.connectionErrorTitle;
  }
  return next;
}

export function projectState(target: WireGuardState, tunnels: WireGuardTunnel[],
  selection: WireGuardSelection): void {
  const previous: WireGuardTunnelState[] = target.tunnels;
  const next: WireGuardTunnelState[] = [];
  for (let index: number = 0; index < tunnels.length; index++) {
    let prior: WireGuardTunnelState | undefined = undefined;
    for (let other: number = 0; other < previous.length; other++) {
      if (previous[other].id === tunnels[index].id) {
        prior = previous[other];
      }
    }
    next.push(projectTunnel(tunnels[index], prior));
  }
  target.tunnels = next;
  target.defaultDnsTunnelId = selection.defaultDnsTunnelId;
  target.configured = next.length > 0;
  const primary: WireGuardTunnelState | undefined = next.length > 0 ? next[0] : undefined;
  target.address = primary !== undefined ? primary.address : '';
  target.endpoint = primary !== undefined ? primary.endpoint : '';
  target.allowedIps = primary !== undefined ? primary.allowedIps : '';
  target.dns = primary !== undefined ? primary.dns : '';
  target.mtu = primary !== undefined ? primary.mtu : '1420';
  target.connectionEnabled = next.some((tunnel: WireGuardTunnelState): boolean => tunnel.connectionEnabled);
}

// 读取快照；失败时保留上次值并标脏，绝不显示为新的成功状态。
// 注意：这里不切换 configLoading——它是“配置落库/初次加载”锁，由调用方负责；
// 设置页每秒轮询时若翻转该锁，编辑/删除按钮的 enabled 会随之闪烁。
export async function refreshWireGuardState(target: WireGuardState, repository: WireGuardRepository,
  onChanged: (current: WireGuardState) => void = (): void => {}): Promise<boolean> {
  try {
    const selection: WireGuardSelection = await repository.selection();
    const tunnels: WireGuardTunnel[] = await repository.list();
    projectState(target, tunnels, selection);
    target.loaded = true;
    target.statusStale = false;
    hilog.info(DOMAIN, TAG, 'WIREGUARD_STATE REFRESHED|count=%{public}d', tunnels.length);
    onChanged(target);
    return true;
  } catch (error) {
    target.statusStale = true;
    hilog.error(DOMAIN, TAG, 'WIREGUARD_STATE REFRESH_FAILED');
    return false;
  } finally {
    if (AppSessionStore.state.wireGuard === target) {
      AppSessionStore.state.wireGuard = target;
    }
  }
}
