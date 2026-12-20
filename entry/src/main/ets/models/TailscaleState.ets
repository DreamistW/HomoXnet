import { deviceInfo } from '@kit.BasicServicesKit';
import { ConnectionErrorSnapshot } from './ConnectionErrorSnapshot';
import { TailnetSessionState, TailnetRouteChoice } from './TailnetSessionState';

const FALLBACK_DEVICE_NAME = 'harmony-device';
const MAX_DEVICE_NAME_LENGTH = 63;

export interface TailnetPeerState {
  accessIp?: string;
  name: string;
  dnsName: string;
  ip: string;
  online: boolean;
  exitNodeOption: boolean;
  tags: string[];
}

// 从机型生成符合 Tailscale 命名限制的默认设备名。
function defaultDeviceName(): string {
  let name: string = deviceInfo.productModel.trim()
    .replace(/[^A-Za-z0-9-]/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-+|-+$/g, '');
  if (name.length > MAX_DEVICE_NAME_LENGTH) {
    name = name.substring(0, MAX_DEVICE_NAME_LENGTH).replace(/-+$/g, '');
  }
  return name.length > 0 ? name : FALLBACK_DEVICE_NAME;
}

@Observed
export class TailscaleState implements ConnectionErrorSnapshot {
  // 列表快照由控制器整体替换，避免嵌套对象修改遗漏 ArkUI 刷新。
  sessions: TailnetSessionState[] = [];
  routeConflicts: TailnetRouteChoice[] = [];
  selectedExitProfileId: string = '';
  exitUnavailable: boolean = false;
  multiSessionActive: boolean = false;
  requestedAuthorizationProfileId: string = '';
  // 多账号连接可用性来自所选集合，不能继续依赖旧默认账号的授权标记。
  canConnect(): boolean {
    return this.sessions.length === 0 ? this.authenticated :
      this.sessions.some((session: TailnetSessionState): boolean => session.selected && session.authenticated);
  }
  // 选择账号与凭据有效性分开，失效账号仍能触发明确的重新授权提示。
  hasSelectedProfiles(): boolean {
    return this.sessions.length === 0 ? this.authenticated :
      this.sessions.some((session: TailnetSessionState): boolean => session.selected);
  }
  authenticated: boolean = false;
  // 桌面连接意图等待账号投影，避免冷启动时误报没有通道。
  profilesLoaded: boolean = false;
  webLoginOpening: boolean = false;
  connectionEnabled: boolean = false;
  connectionPhase: string = 'disconnected';
  connectionError: string = '';
  connectionErrorDetail: string = '';
  connectionErrorShowStack: boolean = true;
  connectionErrorTitle: string = '连接失败';
  currentIp: string = '';
  dnsName: string = '';
  accountEmail: string = '';
  peers: TailnetPeerState[] = [];
  routes: string = '';
  acceptSubnetRoutes: boolean = true;
  useTailnetDns: boolean = true;
  // 仅在关闭 Tailnet DNS 时使用；留空沿用系统 DNS。
  customDns: string = '';
  selectedExitNodeAddress: string = '';
  allowLocalLanAccess: boolean = false;
  deviceName: string = defaultDeviceName();
  controlUrl: string = 'https://controlplane.tailscale.com';
  customControlUrl: string = '';
  authKey: string = '';
  selectedPeerIndex: number = -1;
  // 节点连接测试的会话级进度：同一时间最多一个节点在测，轮次由控制器串行推进。
  testBusy: boolean = false;
  testAddress: string = '';
  testProfileId: string = '';
  testRoundsTotal: number = 0;
  testRoundsCompleted: number = 0;
  testLatencyMs: number = 0;
  testVia: string = '';
  testRelayCode: string = '';
  testError: string = '';
  testFinished: boolean = false;
  testCancelled: boolean = false;

  // 进行中的测试（供行内图标状态使用）。
  isPeerTesting(profileId: string, ip: string): boolean {
    return this.testBusy && this.testProfileId === profileId && this.testAddress === ip;
  }

  // 节点是否可发起测试：页面按钮与控制器共用同一判定，避免两处漂移。
  // 条件为账号已连接、节点在线、且当前没有别的测试在进行。
  canTestPeer(profileId: string, ip: string): boolean {
    if (this.testBusy || ip.length === 0) { return false; }
    const connected: boolean = profileId.length === 0 ? this.connectionPhase === 'connected' :
      this.sessions.some((session: TailnetSessionState): boolean =>
        session.profileId === profileId && session.phase === 'connected');
    if (!connected) { return false; }
    const peers: TailnetPeerState[] = profileId.length === 0 ? this.peers :
      this.sessions.find((session: TailnetSessionState): boolean => session.profileId === profileId)?.peers ?? [];
    return peers.some((peer: TailnetPeerState): boolean => peer.ip === ip && peer.online);
  }

  // 目标账号是否仍处于连接态（探测中途断开时立即终止序列）。
  testProfileConnected(profileId: string): boolean {
    return profileId.length === 0 ? this.connectionPhase === 'connected' :
      this.sessions.some((session: TailnetSessionState): boolean =>
        session.profileId === profileId && session.phase === 'connected');
  }

  // 当前进行中的轮次；完成或取消后停在已完成轮数。
  currentRound(): number {
    if (this.testFinished || this.testCancelled) { return this.testRoundsCompleted; }
    return Math.min(this.testRoundsTotal, this.testRoundsCompleted + 1);
  }

  // 启动一组新测试：清空上一节点进度，目标账号由弹窗自行持有。
  startPeerTest(profileId: string, ip: string, total: number): void {
    this.testBusy = true;
    this.testProfileId = profileId;
    this.testAddress = ip;
    this.testRoundsTotal = total;
    this.testRoundsCompleted = 0;
    this.testLatencyMs = 0;
    this.testVia = '';
    this.testRelayCode = '';
    this.testError = '';
    this.testFinished = false;
    this.testCancelled = false;
  }

  // 单轮成功刷新最新结果；轮次进度由控制器递增，避免与迟到响应竞争。
  applyPeerTestSuccess(latencyMs: number, via: string, relayCode: string): void {
    this.testLatencyMs = latencyMs;
    this.testVia = via;
    this.testRelayCode = relayCode;
    this.testError = '';
  }

  // 单轮失败：只记录本轮原因，序列是否继续由控制器决定。
  applyPeerTestFailure(error: string): void {
    this.testError = error.length > 0 ? error : '连接测试失败';
  }

  // 失败或取消会终止整个序列；失败保留可读原因，已成功轮次的最新结果不丢。
  finishPeerTest(finished: boolean, cancelled: boolean, error: string = ''): void {
    if (error.length > 0) { this.testError = error; }
    this.testBusy = false;
    this.testFinished = finished;
    this.testCancelled = cancelled;
  }
}
