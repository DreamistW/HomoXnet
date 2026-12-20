import { ConnectionErrorSnapshot } from './ConnectionErrorSnapshot';

@Observed
export class WireGuardTunnelState implements ConnectionErrorSnapshot {
  id: string = '';
  name: string = '';
  metric: number = 100;
  selected: boolean = false;
  address: string = '';
  endpoint: string = '';
  allowedIps: string = '';
  dns: string = '';
  mtu: string = '1420';
  revision: number = 1;
  connectionEnabled: boolean = false;
  connectionPhase: string = 'disconnected';
  connected: boolean = false;
  lastHandshakeAt: number = 0;
  handshakeAgeMs: number = 0;
  statusStale: boolean = false;
  receivedBytes: number = 0;
  sentBytes: number = 0;
  connectionError: string = '';
  connectionErrorDetail: string = '';
  connectionErrorShowStack: boolean = true;
  connectionErrorTitle: string = '连接失败';

  clearError(): void {
    this.connectionError = '';
    this.connectionErrorDetail = '';
  }
}

@Observed
export class WireGuardState implements ConnectionErrorSnapshot {
  configured: boolean = false;
  configLoading: boolean = true;
  loaded: boolean = false;
  selectionSaving: boolean = false;
  defaultDnsTunnelId: string = '';
  statusStale: boolean = false;
  // 兼容单隧道展示字段：指向当前唯一/首条记录。
  connectionEnabled: boolean = false;
  connectionPhase: string = 'disconnected';
  connectionError: string = '';
  connectionErrorDetail: string = '';
  connectionErrorShowStack: boolean = true;
  connectionErrorTitle: string = '连接失败';
  address: string = '';
  peerPublicKey: string = '';
  endpoint: string = '';
  allowedIps: string = '';
  dns: string = '';
  persistentKeepalive: string = '25';
  mtu: string = '1420';
  tunnels: WireGuardTunnelState[] = [];
  // 运行时标记：断开收尾期间为 true，用于区分“启动中”（开关可取消）与“断开中”。
  stopInProgress: boolean = false;

  selectedTunnels(): WireGuardTunnelState[] {
    return this.tunnels.filter((tunnel: WireGuardTunnelState): boolean => tunnel.selected);
  }

  selectedCount(): number {
    return this.tunnels.filter((tunnel: WireGuardTunnelState): boolean => tunnel.selected).length;
  }
}
