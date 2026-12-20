import { AppErrorReporter } from '../../services/AppErrorReporter';
import { TailnetSessionRegistry, TailnetRuntimeUpdate } from './TailnetSessionRegistry';
import { TaildropCommandPort, TaildropCommandPump } from './TaildropCommandPump';
import { TaildropInboxCore, TaildropInboxSync } from './TaildropInboxSync';
import { TaildropIncoming, TaildropReceivePort, TaildropReceiver } from './TaildropReceiver';
import { TaildropNotification } from '../../services/TaildropNotification';
import nativeModule from 'libentry.so';
import { TailnetProfileStore, TailnetProfileDocument } from '../../recovery/TailnetProfileStore';
import { TailnetExitStore } from '../../recovery/TailnetExitStore';
import { TailnetRouteChoiceStore } from '../../recovery/TailnetRouteChoiceStore';
import { TailnetRuntimeStore, TailnetRuntimeSnapshot } from '../../recovery/TailnetRuntimeStore';
import { TailnetSessionState, TailnetSessionPolicy } from '../../models/TailnetSessionState';
import { Want } from '@kit.AbilityKit';
import { commonEventManager } from '@kit.BasicServicesKit';
import { ConnectionTrace } from '../../network/ConnectionTrace';
import { ProductStatusEvents } from '../../network/ProductStatusEvents';
import { AppPreferences } from '../../services/AppPreferences';
import { vpnExtension } from '@kit.NetworkKit';
import { defaultTailnetHostname } from '../../device/DeviceIdentity';
import { PhysicalNetworkMonitor } from '../../network/PhysicalNetworkMonitor';
import { resolveTailnetCustomDns } from '../../network/TailnetDns';
import { TailnetPhysicalNetworkListener } from '../../services/tailscale/TailnetPhysicalNetworkListener';
import { VpnRuntimeService } from '../../network/VpnRuntimeService';
import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeBridge, { TailnetStatus } from '../../native/TailscaleNativeBridge';
import {
  TailnetPingRequest,
  TailnetPingResult,
  TailnetLogoutResult,
  TailnetProductPeer,
  TailnetRecoveryConfig,
  TailnetRecoveryStore,
} from '../../recovery/TailnetRecoveryStore';

const DOMAIN = 0x0000;
const TAG = 'TailnetVpn';
const RESULT_FILE = 'vpn-recovery-result.txt';
const DEFAULT_CONTROL_URL = 'https://controlplane.tailscale.com';
// 对齐 Tailscale net/tstun.DefaultTUNMTU()：在未验证路径 MTU
// 发现能力时，1280 是安全的内部包 MTU（非线路 MTU）。
const TUN_MTU = 1280;
const ROUTE_POLL_INTERVAL_MS = 5000;
const PRODUCT_COMMAND_POLL_INTERVAL_MS = 500;
const PRODUCT_STATUS_REFRESH_INTERVAL_MS = 2000;

// 只读取节点与所属用户的公开状态字段。
interface RawProductSelf {
  DNSName: string;
  UserID: number;
}

interface RawProductUser {
  LoginName: string;
}

interface RawTailnetStatus {
  Self?: RawProductSelf;
  User?: Record<string, RawProductUser>;
}

interface ProductStatusCandidate extends RawTailnetStatus {
  dnsName?: string;
  account?: string;
  peers?: TailnetProductPeer[];
}

export class TailscaleVpnEngine {
  private sessions: TailnetSessionRegistry = new TailnetSessionRegistry();
  private readonly taildropCommands: TaildropCommandPump;
  private readonly taildropReceiver: TaildropReceiver;
  private sessionTimer: number = -1;
  private sessionBusy: boolean = false;
  private selectionSubscriber?: commonEventManager.CommonEventSubscriber;
  private selectionPending: boolean = false;
  private sessionDocumentVersion: number = -1;
  private multiSession: boolean = false;
  private profileSystemConfig: vpnExtension.VpnConfig | undefined = undefined;
  private profileRouteOperation: Promise<void> = Promise.resolve();

  // 单一系统 TUN 承载账号集合；选择变动只提交给注册表，不重建健康会话。
  private async startProfiles(want: Want): Promise<void> {
    this.resultFile = this.getParameter(want, 'resultFile', 'homoxnet-vpn-result.txt');
    this.vpnRuntime.beginCardStatus(this.context.filesDir, this.resultFile);
    // 账号档案存于加密数据库；Extension 进程需先登记 Context 并加载镜像。
    TailnetProfileStore.configure(this.context);
    await TailnetProfileStore.initialize(this.context.filesDir);
    await TailnetProfileStore.refresh(this.context.filesDir);
    const document: TailnetProfileDocument | undefined = TailnetProfileStore.loadDocument(this.context.filesDir);
    if (document === undefined || document.selectedProfileIds.length === 0) {
      throw new Error('No selected tailnet profiles');
    }
    this.multiSession = true;
    this.acceptSubnetRoutes = this.getBooleanParameter(want, 'acceptSubnetRoutes', true);
    this.useTailnetDns = this.getBooleanParameter(want, 'useTailnetDns', true);
    this.allowLocalLanAccess = this.getBooleanParameter(want, 'allowLocalLanAccess', false);
    this.customDns = this.getParameter(want, 'customDns', AppPreferences.readCustomDns(this.context));
    this.sessions.setAcceptSubnetRoutes(this.acceptSubnetRoutes);
    this.trace.begin(this.getParameter(want, 'connectionTraceId', `${Date.now()}`));
    await this.vpnRuntime.prepare(this.context);
    await this.physicalNetwork.start();
    try {
      await this.prepareCustomDns();
    } catch (error) {
      if (!this.stopping) { this.writeResult(`FAIL|detail=${AppErrorReporter.safeDetail(error)}`); }
      return;
    }
    if (this.stopping) { return; }
    const config: vpnExtension.VpnConfig = this.profileVpnConfig(document);
    await this.vpnRuntime.create(config);
    this.profileSystemConfig = config;
    const failureResultWritten: boolean = await this.syncProfiles(document);
    await this.sessions.refreshExit(this.context.filesDir, this.trace.getId());
    if (this.stopping) { return; }
    if (this.sessions.activeCount() === 0 && !failureResultWritten) {
      this.writeResult('FAIL|detail=所选 tailnet 均未能连接，请查看各账号错误');
      return;
    }
    if (this.sessions.activeCount() === 0) { return; }
    this.running = true;
    // 多账号同样通过命令桥消费跨进程 Ping/注销请求；此前仅在单账号路径启动，
    // 导致节点列表的“连接测试”请求永远无人处理而以超时告终。
    this.startProductBridge();
    this.sessionTimer = setInterval((): void => { void this.pollProfiles(); }, 2000);
    void this.watchSelection();
  }

  // 改选落库后立即唤醒 Extension；事件不携带账号或选择内容。
  private async watchSelection(): Promise<void> {
    try {
      const subscriber = await commonEventManager.createSubscriber({
        events: [TailnetProfileStore.SELECTION_CHANGED], publisherBundleName: this.context.applicationInfo.name
      });
      if (this.stopping) { commonEventManager.unsubscribe(subscriber, () => {}); return; }
      this.selectionSubscriber = subscriber;
      commonEventManager.subscribe(subscriber, (error): void => {
        if (error || this.stopping || this.selectionSubscriber !== subscriber) { return; }
        if (this.sessionBusy) { this.selectionPending = true; return; }
        void this.pollProfiles();
      });
      void this.pollProfiles();
    } catch (_) {
      hilog.warn(DOMAIN, TAG, 'TAILNET_SELECTION_WATCH_UNAVAILABLE');
    }
  }

  // 启动与运行期共用同一规划器，避免出口和冲突撤回使用不同系统路由。
  private profileVpnConfig(document: TailnetProfileDocument): vpnExtension.VpnConfig {
    const routes: string[] = ['100.64.0.0/10', 'fd7a:115c:a1e0::/48', 'fd6d:6e65:7400::/56'];
    const plannedSessions: TailnetSessionState[] = [];
    for (const profile of document.profiles) {
      const session: TailnetSessionState = new TailnetSessionState();
      session.profileId = profile.profileId;
      session.selected = document.selectedProfileIds.includes(profile.profileId);
      session.phase = 'connected';
      const runtime: TailnetRuntimeSnapshot | undefined = TailnetRuntimeStore.load(
        this.context.filesDir, profile.profileId, this.trace.getId());
      // 启动前允许恢复记录作为预规划，运行后仅采用本请求的健康公告。
      const announced: string = runtime !== undefined ? (runtime.phase === 'connected' ? runtime.routes : '') :
        this.running ? '' : profile.recovery.routes;
      session.routes = announced.split(',').map((prefix: string): string => prefix.trim());
      plannedSessions.push(session);
    }
    // 只有仍匹配当前候选集合的「不路由」决策可撤回系统前缀。
    const choices: string[] = TailnetRouteChoiceStore.encode(this.context.filesDir,
      TailnetSessionPolicy.conflicts(plannedSessions)).split(',');
    for (const session of plannedSessions) {
      if (!session.selected || !this.acceptSubnetRoutes) { continue; }
      for (const prefix of session.routes) {
        if (prefix.trim().length > 0 && !routes.includes(prefix.trim()) && !choices.includes(`${prefix.trim()}|`)) {
          routes.push(prefix.trim());
        }
      }
    }
    const exit = TailnetExitStore.load(this.context.filesDir);
    return this.vpnConfig('100.127.0.1', 'fd6d:6e65:7400::1', routes.sort().join(','), exit.address);
  }

  // 只重建系统设备，核心账号和 flow 映射保持；失败恢复上一份系统配置。
  private async replaceProfileRoutes(next: vpnExtension.VpnConfig): Promise<void> {
    const previous: vpnExtension.VpnConfig | undefined = this.profileSystemConfig;
    if (previous === undefined || JSON.stringify(previous) === JSON.stringify(next) || this.stopping) { return; }
    await nativeBridge.tailnetMuxUpdateTun(-1);
    try {
      await this.vpnRuntime.destroy();
      if (this.stopping) { return; }
      await this.vpnRuntime.prepare(this.context);
      if (this.stopping) { return; }
      await this.vpnRuntime.create(next);
      if (this.stopping) { return; }
      await nativeBridge.tailnetMuxUpdateTun(this.tunFd);
      this.profileSystemConfig = next;
    } catch (_) {
      if (this.stopping) { return; }
      await this.vpnRuntime.destroy();
      if (this.stopping) { return; }
      await this.vpnRuntime.prepare(this.context);
      if (this.stopping) { return; }
      await this.vpnRuntime.create(previous);
      if (this.stopping) { return; }
      await nativeBridge.tailnetMuxUpdateTun(this.tunFd);
      throw new Error('系统路由更新失败，已恢复原配置');
    }
  }

  // 状态发布由注册表完成；此处只汇总启动结果，失败账号不会关闭共享 VPN。
  private async syncProfiles(document: TailnetProfileDocument): Promise<boolean> {
    const updates: Map<string, TailnetRuntimeUpdate> = new Map<string, TailnetRuntimeUpdate>();
    let failureResultWritten: boolean = false;
    await this.sessions.reconcile(document.profiles, document.selectedProfileIds, this.tunFd,
      (update: TailnetRuntimeUpdate): void => {
        updates.set(update.profileId, update);
        if (update.phase === 'connected' && !this.stopping) {
          this.writeResult(`PASS|fd=${this.tunFd}|mode=tailnet|ips=${update.status?.ips ?? ''}`);
          return;
        }
        // 所选账号都已给出终态且没有成功会话时立即结束启动预算。
        if (!this.running && !failureResultWritten && !this.stopping && document.selectedProfileIds.length > 0 &&
            document.selectedProfileIds.every((id: string): boolean => {
              const current: TailnetRuntimeUpdate | undefined = updates.get(id);
              return current !== undefined && current.phase !== 'connecting';
            }) && document.selectedProfileIds.every((id: string): boolean =>
              updates.get(id)?.phase !== 'connected')) {
          const failures: TailnetRuntimeUpdate[] = document.selectedProfileIds
            .map((id: string): TailnetRuntimeUpdate | undefined => updates.get(id))
            .filter((item: TailnetRuntimeUpdate | undefined): boolean => item !== undefined) as TailnetRuntimeUpdate[];
          const allExpired: boolean = failures.length === document.selectedProfileIds.length &&
            failures.every((item: TailnetRuntimeUpdate): boolean => item.phase === 'expired');
          const detail: string = allExpired ? '所有选中账号的节点密钥均已到期' :
            `所有选中账号均未能连接：${failures.map((item: TailnetRuntimeUpdate): string => {
              const reason: string = item.phase === 'expired' ? '节点密钥已到期' :
                item.phase === 'loginRequired' ? '需要重新授权，具体失效原因未知' : item.error;
              return `${item.profileId}：${reason}`;
            }).join('；')}`;
          this.writeResult(`FAIL|detail=${detail}`);
          failureResultWritten = true;
        }
      }, this.context.filesDir, this.trace.getId());
    this.sessionDocumentVersion = document.updatedAt;
    return failureResultWritten;
  }

  // 轮询单飞，文档变动触发差集操作，其余轮次只更新逐账号状态心跳。
  private async pollProfiles(): Promise<void> {
    if (this.stopping || this.sessionBusy) { return; }
    this.sessionBusy = true;
    try {
      // 网络偏好固定为本次启动的快照，编辑中的配置等首页重新连接再应用。
      // 其他进程可能已新增账号或改变勾选；先读回数据库版本再决定差集。
      await TailnetProfileStore.refresh(this.context.filesDir);
      const document: TailnetProfileDocument | undefined = TailnetProfileStore.loadDocument(this.context.filesDir);
      if (document !== undefined && (document.updatedAt !== this.sessionDocumentVersion ||
          this.sessions.hasRetryDue(this.context.filesDir))) {
        await this.syncProfiles(document);
      }
      if (!this.stopping) {
        await this.sessions.refresh(this.context.filesDir, this.trace.getId(), (_update: TailnetRuntimeUpdate): void => {});
        this.sessions.refreshRouteChoices(this.context.filesDir);
        await this.sessions.refreshExit(this.context.filesDir, this.trace.getId());
        const latest: TailnetProfileDocument | undefined = TailnetProfileStore.loadDocument(this.context.filesDir);
        if (latest !== undefined && !this.stopping) {
          this.profileRouteOperation = this.replaceProfileRoutes(this.profileVpnConfig(latest));
          await this.profileRouteOperation;
        }
      }
    } catch (_) {
      hilog.error(DOMAIN, TAG, 'TAILNET_PROFILE_REFRESH_FAILED');
    } finally {
      this.sessionBusy = false;
      if (this.selectionPending && !this.stopping) {
        this.selectionPending = false;
        void this.pollProfiles();
      }
    }
  }
  private trace: ConnectionTrace = new ConnectionTrace('vpn');
  private tracedPeers: number = -1;
  private lastStatusTrace: number = 0;
  private productEvents: ProductStatusEvents = new ProductStatusEvents((): void => {
    // 多账号的节点快照由注册表按档案写入；事件只用于单账号产品快照刷新。
    if (this.running && !this.stopping && !this.rebuildInProgress && !this.multiSession) {
      this.trace.mark('product-event');
      this.refreshProductStatus(true);
    }
  });
  private context: vpnExtension.VpnExtensionContext;
  private vpnRuntime: VpnRuntimeService;
  private routePollTimer: number = -1;
  private rebuildInProgress: boolean = false;
  private stopping: boolean = false;
  private stateDir: string = '';
  private hostname: string = defaultTailnetHostname();
  private controlUrl: string = DEFAULT_CONTROL_URL;
  private exitNodeAddress: string = '';
  private activeExitNodeAddress: string = '';
  private activeIps: string = '';
  private activeRoutes: string = '';
  private knownRoutes: string = '';
  private acceptSubnetRoutes: boolean = true;
  private useTailnetDns: boolean = true;
  private customDns: string = '';
  private customDnsAddresses?: string[];
  private allowLocalLanAccess: boolean = false;
  private activeLocalRoutes: string = '';
  private rejectedConfig: string = '';
  private resultFile: string = RESULT_FILE;
  private lastDnsDiagnostics: string = '';
  private physicalNetwork: PhysicalNetworkMonitor = new PhysicalNetworkMonitor(
    'vpn', new TailnetPhysicalNetworkListener());
  private startupInProgress: boolean = false;
  private running: boolean = false;
  private recoveryGeneration: number = 0;
  private launchSource: string = 'unknown';
  private productCommandTimer: number = -1;
  private lastProductStatusRefresh: number = 0;
  private pingInProgress: boolean = false;
  // 每次领取探测请求递增；旧 bridge 的迟到回调不得写新实例或清掉新探测的忙态。
  private pingGeneration: number = 0;
  // 整组连接测试绑定首轮领取时的账号实例；后续轮次不能换到重挂的实例。
  private pingSessionId: string = '';
  private pingSessionProfileGeneration: number = 0;
  private logoutInProgress: boolean = false;
  private muxLifecycleTimer: number = -1;
  private muxLifecycleBusy: boolean = false;
  private muxPrimaryProfile: string = '';
  private muxSecondaryKey: string = '';
  private muxSecondaryProfile: string = '';
  private muxSecondaryEffective: string = '';

  constructor(context: vpnExtension.VpnExtensionContext, vpnRuntime: VpnRuntimeService) {
    this.context = context;
    this.vpnRuntime = vpnRuntime;
    const taildropPort: TaildropCommandPort = {
      targets: (profileId: string): Promise<string> => nativeModule.taildropList(profileId, false),
      send: (profileId: string, transferId: string, target: string, name: string, fd: number,
        size: number): Promise<void> => nativeModule.taildropSend(profileId, transferId, target, name, fd, size),
      cancel: (profileId: string, transferId: string): Promise<void> => nativeModule.taildropCancel(profileId, transferId)
    };
    this.taildropCommands = new TaildropCommandPump(context.filesDir, context.cacheDir, taildropPort,
      (profileId: string): boolean => this.sessions.isActive(profileId));
    const inboxCore: TaildropInboxCore = {
      targets: (profileId: string): Promise<string> => nativeModule.taildropList(profileId, false),
      list: (profileId: string): Promise<string> => nativeModule.taildropList(profileId, true),
      copy: (profileId: string, item: TaildropIncoming, fd: number): Promise<void> =>
        nativeModule.taildropReceive(profileId, item.id, item.storedName, fd),
      acknowledge: (profileId: string, item: TaildropIncoming): Promise<void> =>
        nativeModule.taildropAck(profileId, item.id, item.storedName)
    };
    const inboxSync: TaildropInboxSync = new TaildropInboxSync(context, inboxCore);
    const inboxPort: TaildropReceivePort = {
      list: (profileId: string): Promise<TaildropIncoming[]> => inboxSync.list(profileId),
      reconcile: (profileId: string, waiting: TaildropIncoming[]): Promise<void> => inboxSync.reconcile(profileId, waiting),
      importFile: async (profileId: string, item: TaildropIncoming): Promise<void> => {
        if (await inboxSync.importFile(profileId, item)) {
          void TaildropNotification.publish(context);
        }
      },
      acknowledge: (profileId: string, item: TaildropIncoming): Promise<void> => inboxSync.acknowledge(profileId, item)
    };
    this.taildropReceiver = new TaildropReceiver(inboxPort, (): string[] => this.sessions.activeProfileIds());
  }

  private get tunFd(): number {
    return this.vpnRuntime.tunFd;
  }

  start(want: Want): Promise<void> {
    if (this.startupInProgress || this.running) {
      hilog.info(DOMAIN, TAG, 'TAILNET_RECOVERY SKIP|reason=already-started');
      return Promise.resolve();
    }
    this.startupInProgress = true;
    this.stopping = false;
    this.customDnsAddresses = undefined;
    const request: Promise<void> = this.getBooleanParameter(want, 'multiTailnet', false) ?
      this.startProfiles(want) : this.runTailnetVpn(want);
    return request.finally((): void => {
      this.startupInProgress = false;
    });
  }

  stop(): void {
    hilog.info(DOMAIN, TAG,
      'TAILNET_VPN_EXTENSION_DESTROYED|generation=%{public}d|fd=%{public}d',
      this.recoveryGeneration, this.tunFd);
    this.stopping = true;
    if (this.sessionTimer >= 0) { clearInterval(this.sessionTimer); this.sessionTimer = -1; }
    if (this.selectionSubscriber !== undefined) {
      try { commonEventManager.unsubscribe(this.selectionSubscriber, () => {}); } catch (_) {}
      this.selectionSubscriber = undefined;
    }
    if (this.multiSession) {
      this.physicalNetwork.stop();
      this.running = false;
      this.stopProductBridge();
      this.profileRouteOperation.catch((): void => {}).then((): Promise<void> => this.sessions.stop()).finally((): void => {
        void this.destroyVpnConnection();
      }).catch((): void => { hilog.error(DOMAIN, TAG, 'TAILNET_PROFILE_STOP_FAILED'); });
      return;
    }
    this.muxPrimaryProfile = '';
    this.muxSecondaryKey = '';
    this.muxSecondaryProfile = '';
    this.muxSecondaryEffective = '';
    this.physicalNetwork.stop();
    this.running = false;
    this.stopRouteMonitor();
    this.stopProductBridge();
    nativeBridge.tailnetStop().catch(() => {
    }).finally(() => {
      this.destroyVpnConnection().catch(() => {
      });
    });
  }

  private getParameter(want: Want, name: string, fallback: string): string {
    if (want.parameters === undefined) {
      return fallback;
    }
    const value: Object | undefined = want.parameters[name];
    return typeof value === 'string' ? value : fallback;
  }

  private getBooleanParameter(want: Want, name: string, fallback: boolean): boolean {
    if (want.parameters === undefined) {
      return fallback;
    }
    const value: Object | undefined = want.parameters[name];
    return typeof value === 'boolean' ? value : fallback;
  }

  private normalizeCsv(value: string): string {
    const normalized: string[] = [];
    const values: string[] = value.split(',');
    for (let index: number = 0; index < values.length; index++) {
      const item: string = values[index].trim();
      if (item.length > 0 && !normalized.includes(item)) {
        normalized.push(item);
      }
    }
    normalized.sort();
    return normalized.join(',');
  }

  private tailnetIPv4(ips: string): string {
    const values: string[] = ips.split(',');
    for (let index: number = 0; index < values.length; index++) {
      const value: string = values[index].trim();
      if (value.includes('.') && value !== 'invalid IP') {
        return value;
      }
    }
    return '';
  }

  private tailnetIPv6(ips: string): string {
    const values: string[] = ips.split(',');
    for (let index: number = 0; index < values.length; index++) {
      const value: string = values[index].trim();
      if (value.includes(':') && value !== 'invalid IP') {
        return value;
      }
    }
    return '';
  }

  private routeInfo(cidr: string, allowDefault: boolean = false,
    excluded: boolean = false): vpnExtension.RouteInfo | undefined {
    const separator: number = cidr.lastIndexOf('/');
    if (separator <= 0 || separator + 1 >= cidr.length) {
      return undefined;
    }
    const address: string = cidr.substring(0, separator);
    const prefixLength: number = Number.parseInt(cidr.substring(separator + 1));
    const family: number = address.includes(':') ? 2 : 1;
    const maxPrefix: number = family === 2 ? 128 : 32;
    // 默认路由是 exit-node 专属特性，绝不通过普通控制面 subnet 路由列表接受。
    if (prefixLength < 0 || prefixLength > maxPrefix || (prefixLength === 0 && !allowDefault)) {
      return undefined;
    }
    return {
      interface: 'vpn-tun',
      destination: {
        address: {
          address: address,
          family: family
        },
        prefixLength: prefixLength
      },
      gateway: {
        address: '',
        family: family
      },
      hasGateway: false,
      isDefaultRoute: prefixLength === 0,
      isExcludedRoute: excluded
    };
  }

  private appendVpnRoute(routes: vpnExtension.RouteInfo[], seen: string[], cidr: string,
    allowDefault: boolean, excluded: boolean = false): void {
    const normalizedCidr: string = cidr.trim();
    if (normalizedCidr.length === 0 || seen.includes(normalizedCidr)) {
      return;
    }
    const route: vpnExtension.RouteInfo | undefined = this.routeInfo(normalizedCidr, allowDefault, excluded);
    if (route !== undefined) {
      routes.push(route);
      seen.push(normalizedCidr);
    }
  }

  private vpnRoutes(primaryRoutes: string, exitNodeAddress: string): vpnExtension.RouteInfo[] {
    const routes: vpnExtension.RouteInfo[] = [];
    const seen: string[] = [];
    const cidrs: string[] = ['100.64.0.0/10', 'fd7a:115c:a1e0::/48'];
    for (let index: number = 0; index < cidrs.length; index++) {
      this.appendVpnRoute(routes, seen, cidrs[index], false);
    }
    if (exitNodeAddress.length > 0) {
      const localRoutes: string[] = this.physicalNetwork.getLocalRouteCidrs();
      for (let index: number = 0; index < localRoutes.length; index++) {
        this.appendVpnRoute(routes, seen, localRoutes[index], false, this.allowLocalLanAccess);
      }
    }
    const subnetRoutes: string[] = primaryRoutes.split(',');
    for (let index: number = 0; index < subnetRoutes.length; index++) {
      this.appendVpnRoute(routes, seen, subnetRoutes[index], false);
    }
    if (exitNodeAddress.length > 0) {
      this.appendVpnRoute(routes, seen, '0.0.0.0/0', true);
      this.appendVpnRoute(routes, seen, '::/0', true);
    }
    return routes;
  }

  private vpnConfig(tailnetIPv4: string, tailnetIPv6: string,
    primaryRoutes: string, exitNodeAddress: string): vpnExtension.VpnConfig {
    return {
      addresses: [
        {
          address: {
            address: tailnetIPv4,
            family: 1
          },
          prefixLength: 16
        },
        {
          address: {
            address: tailnetIPv6,
            family: 2
          },
          prefixLength: 56
        }
      ],
      routes: this.vpnRoutes(primaryRoutes, exitNodeAddress),
      mtu: TUN_MTU,
      dnsAddresses: this.useTailnetDns ? ['100.100.100.100'] : (this.customDnsAddresses ?? []).slice(),
      isIPv4Accepted: true,
      isIPv6Accepted: true,
      // 不做应用白名单：所有应用流量都跟随 VPN 路由；
      // VPN 引擎自身已由 protectProcessNet() 排除。
      isBlocking: false
    };
  }

  private async runTailnetVpn(want: Want): Promise<void> {
    const savedConfig: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.load(this.context.filesDir);
    const requestedIps: string = this.normalizeCsv(this.getParameter(want, 'ips', ''));
    const explicitStart: boolean = requestedIps.length > 0;
    if (!explicitStart && (savedConfig === undefined || !savedConfig.desired)) {
      hilog.error(DOMAIN, TAG, 'TAILNET_RECOVERY FAIL|source=extension|detail=no-persisted-config');
      return;
    }
    // 首次 VPN 授权可能在没有 UI 参数的情况下拉起 Extension；
    // 需一并恢复待处理请求的关联标识与隧道配置。
    const requestedTrace: string = this.getParameter(want, 'connectionTraceId', '');
    const pendingTrace: string = savedConfig?.desired ? savedConfig.pendingConnectionTraceId ?? '' : '';
    this.trace.begin(requestedTrace.length > 0 ? requestedTrace :
      pendingTrace.length > 0 ? pendingTrace : `${Date.now()}`);
    if (requestedTrace.length === 0 && pendingTrace.length > 0) {
      this.trace.mark('pending-request-restored');
    }
    this.launchSource = this.getParameter(want, 'launchSource',
      explicitStart ? 'ui-request' : 'extension-recovery');
    this.recoveryGeneration = (savedConfig?.recoveryGeneration ?? 0) + 1;
    this.stateDir = explicitStart
      ? this.getParameter(want, 'stateDir', `${this.context.filesDir}/tsnet-state`)
      : savedConfig!.stateDir;
    this.hostname = explicitStart
      ? this.getParameter(want, 'hostname', defaultTailnetHostname())
      : savedConfig!.hostname;
    this.controlUrl = explicitStart
      ? this.getParameter(want, 'controlUrl', DEFAULT_CONTROL_URL)
      : savedConfig!.controlUrl;
    this.exitNodeAddress = explicitStart
      ? this.getParameter(want, 'exitNodeAddress', '').trim()
      : savedConfig!.exitNodeAddress;
    const alternateExitNodeAddress: string = explicitStart
      ? this.getParameter(want, 'alternateExitNodeAddress', '').trim()
      : '';
    this.resultFile = explicitStart
      ? this.getParameter(want, 'resultFile', RESULT_FILE)
      : savedConfig!.resultFile;
    this.vpnRuntime.beginCardStatus(this.context.filesDir, this.resultFile);
    this.acceptSubnetRoutes = explicitStart
      ? this.getBooleanParameter(want, 'acceptSubnetRoutes',
        AppPreferences.readAcceptSubnetRoutes(this.context, savedConfig?.acceptSubnetRoutes ?? true))
      : AppPreferences.readAcceptSubnetRoutes(this.context, savedConfig!.acceptSubnetRoutes ?? true);
    this.useTailnetDns = explicitStart
      ? this.getBooleanParameter(want, 'useTailnetDns',
        AppPreferences.readUseTailnetDns(this.context, savedConfig?.useTailnetDns ?? true))
      : AppPreferences.readUseTailnetDns(this.context, savedConfig!.useTailnetDns ?? true);
    this.customDns = explicitStart
      ? this.getParameter(want, 'customDns', AppPreferences.readCustomDns(this.context))
      : AppPreferences.readCustomDns(this.context);
    const savedLocalLanAccess: boolean = AppPreferences.readAllowLocalLanAccess(this.context,
      savedConfig?.allowLocalLanAccess ?? false);
    this.allowLocalLanAccess = explicitStart
      ? this.getBooleanParameter(want, 'allowLocalLanAccess', savedLocalLanAccess)
      : savedLocalLanAccess;
    const ips: string = explicitStart ? requestedIps : savedConfig!.ips;
    const routes: string = explicitStart
      ? this.normalizeCsv(this.getParameter(want, 'routes', ''))
      : this.acceptSubnetRoutes ? savedConfig!.routes : '';
    this.knownRoutes = this.normalizeCsv(savedConfig?.knownRoutes ?? routes);
    let fdProbe: number = -1;

    try {
      hilog.info(DOMAIN, TAG,
        'TAILNET_RECOVERY START|generation=%{public}d|source=%{public}s|previousGeneration=%{public}d',
        this.recoveryGeneration, this.launchSource, savedConfig?.recoveryGeneration ?? 0);
      await this.createAndStartVpn(ips, routes, this.exitNodeAddress);
      if (this.stopping) { throw new Error('VPN startup cancelled'); }
      this.checkRecoveryIntent();
      this.activeIps = ips;
      this.activeRoutes = routes;
      this.activeExitNodeAddress = this.exitNodeAddress;
      // Native 启动现在等待已认证的控制面映射，而非缓存的 IP；
      // 该状态读取同时刷新关联的路由/exit 快照。
      this.trace.mark('route-settle-begin');
      await this.refreshControlPlaneRoutes('startup');
      this.checkRecoveryIntent();
      this.trace.mark('route-settle-end');
      this.trace.mark('routes-refreshed');

      fdProbe = nativeBridge.probeFd(this.tunFd);
      if (fdProbe < 0) {
        throw new Error('Rebuilt VPN TUN fd is invalid');
      }

      this.logDnsDiagnostics('ready');
      if (this.stopping) { throw new Error('VPN startup cancelled'); }
      this.running = true;
      this.startRouteMonitor();
      this.startProductBridge();
      this.refreshProductStatus();
      this.trace.mark('vpn-ready');
      this.persistSuccessfulConfig();
      hilog.info(DOMAIN, TAG,
        'TAILNET_RECOVERY PASS|generation=%{public}d|source=%{public}s|fd=%{public}d|routes=%{public}s' +
        '|exitNode=%{public}s',
        this.recoveryGeneration, this.launchSource, this.tunFd, this.activeRoutes,
        this.activeExitNodeAddress);
      const result: string = `PASS|fd=${this.tunFd}|probe=${fdProbe}|mode=tailnet|ips=${this.activeIps}` +
        `|exitNode=${this.activeExitNodeAddress.length > 0 ? this.activeExitNodeAddress : 'disabled'}`;
      this.writeResult(result);
      hilog.info(DOMAIN, TAG, 'TAILNET_TUN_READY');
    } catch (error) {
      this.running = false;
      this.trace.mark('failed');
      this.physicalNetwork.stop();
      const detail: string = AppErrorReporter.safeDetail(error);
      const result: string = `FAIL|fd=${this.tunFd}|probe=${fdProbe}|mode=tailnet|detail=${detail}`;
      hilog.error(DOMAIN, TAG, 'TAILNET_TUN_START_FAILED');
      hilog.error(DOMAIN, TAG,
        'TAILNET_RECOVERY FAIL|generation=%{public}d|source=%{public}s|detail=%{public}s',
        this.recoveryGeneration, this.launchSource, detail);
      this.stopRouteMonitor();
      this.stopProductBridge();
      // eslint-disable-next-line @typescript-eslint/await-thenable
      await nativeBridge.tailnetStop().catch(() => {
      });
      await this.destroyVpnConnection().catch(() => {
      });
      // 先完成清理再上报失败；UI 重试不得与旧核心的关闭重叠，
      // 也不能用迟到的回调破坏新隧道。
      this.writeResult(result);
    }
  }

  private checkRecoveryIntent(): void {
    if (this.launchSource === 'owner-exit-recovery' &&
        TailnetRecoveryStore.load(this.context.filesDir)?.desired !== true) {
      throw new Error('VPN recovery cancelled by explicit stop');
    }
  }

  // 启动时解析一次；路由变化重建系统 TUN 时复用同一 DNS 快照。
  private async prepareCustomDns(): Promise<void> {
    if (this.useTailnetDns || !this.customDns || this.customDnsAddresses !== undefined) { return; }
    this.customDnsAddresses = await resolveTailnetCustomDns(this.customDns);
  }

  private async createAndStartVpn(ips: string, routes: string,
    exitNodeAddress: string): Promise<TailnetStatus> {
    const tailnetIPv4: string = this.tailnetIPv4(ips);
    const tailnetIPv6: string = this.tailnetIPv6(ips);
    if (tailnetIPv4.length === 0) {
      throw new Error('Tailnet IPv4 is unavailable');
    }
    if (tailnetIPv6.length === 0) {
      throw new Error('Tailnet IPv6 is unavailable');
    }

    // Tailscale 控制、DERP 与 WireGuard 传输套接字都驻留在这个独立的
    // Extension 进程里，必须绕过本进程自身的 VPN 路由。
    this.trace.mark('protect-process-begin');
    await this.vpnRuntime.prepare(this.context);
    this.trace.mark('protect-process-end');
    await this.physicalNetwork.start();
    this.trace.mark('physical-network-ready');
    await this.prepareCustomDns();
    if (this.stopping) { throw new Error('VPN startup cancelled'); }
    hilog.info(DOMAIN, TAG,
      'TAILNET_VPN_OPTIONS|subnetRoutes=%{public}s|tailnetDns=%{public}s|localLan=%{public}s',
      this.acceptSubnetRoutes ? 'enabled' : 'disabled', this.useTailnetDns ? 'enabled' : 'disabled',
      this.allowLocalLanAccess ? 'allowed' : 'blocked');
    await this.vpnRuntime.create(this.vpnConfig(tailnetIPv4, tailnetIPv6, routes, exitNodeAddress));
    this.trace.mark('tun-created');
    const fdProbe: number = nativeBridge.probeFd(this.tunFd);
    if (this.tunFd < 0 || fdProbe < 0) {
      throw new Error('VPN TUN fd is invalid');
    }
    hilog.info(DOMAIN, TAG,
      'TAILNET_TUN_FD ACQUIRED|generation=%{public}d|fd=%{public}d|probe=%{public}d',
      this.recoveryGeneration, this.tunFd, fdProbe);

    this.trace.mark('native-start-begin');
    // eslint-disable-next-line @typescript-eslint/await-thenable
    const status: TailnetStatus = await nativeBridge.tailnetVpnStart(
      this.stateDir, this.hostname, this.controlUrl, exitNodeAddress, this.tunFd, TUN_MTU, 30000, this.trace.getId());
    this.trace.mark('native-start-end', status.running ? 1 : 0);
    if (status.running && this.productCommandTimer >= 0) {
      this.bindProductEvents();
    }
    if (!status.running) {
      throw new Error(status.error.length > 0 ? status.error : 'Tailnet VPN engine did not reach Running');
    }
    this.activeLocalRoutes = this.normalizeCsv(this.physicalNetwork.getLocalRouteCidrs().join(','));
    // 先捕获解析器配置，避免被后续 PeerAPI/路由日志从有界内存日志中挤出；
    // 以此区分"缺少默认解析器路由"与真机上的上游传输故障。
    this.logDnsDiagnostics('engine-running');
    hilog.info(DOMAIN, TAG, 'TAILNET_VPN_STATUS RUNNING|ips=%{public}s', status.ips);
    hilog.info(DOMAIN, TAG, 'TAILNET_ROUTES APPLIED|routes=%{public}s', routes);
    if (exitNodeAddress.length > 0) {
      if (!status.exitNodeStatus.startsWith('online=true|ips=') ||
          !status.exitNodeStatus.includes(exitNodeAddress)) {
        throw new Error(`Exit node did not become ready: ${status.exitNodeStatus}`);
      }
      hilog.info(DOMAIN, TAG, 'TAILNET_EXIT_NODE SELECTED|requested=%{public}s|status=%{public}s',
        exitNodeAddress, status.exitNodeStatus);
      hilog.info(DOMAIN, TAG, 'TAILNET_DEFAULT_ROUTES APPLIED|routes=0.0.0.0/0,::/0');
    }
    return status;
  }

  private async rebuildVpn(nextIps: string, nextRoutes: string,
    nextExitNodeAddress: string, reason: string): Promise<boolean> {
    if (this.rebuildInProgress || this.stopping) {
      return false;
    }
    this.rebuildInProgress = true;
    const previousIps: string = this.activeIps;
    const previousRoutes: string = this.activeRoutes;
    const previousExitNodeAddress: string = this.activeExitNodeAddress;
    hilog.info(DOMAIN, TAG,
      'TAILNET_VPN_REBUILD START|reason=%{public}s|old=%{public}s|new=%{public}s' +
      '|oldExitNode=%{public}s|newExitNode=%{public}s',
      reason, previousRoutes, nextRoutes, previousExitNodeAddress, nextExitNodeAddress);
    try {
      // eslint-disable-next-line @typescript-eslint/await-thenable
      await nativeBridge.tailnetStop();
      await this.destroyVpnConnection();
      await this.createAndStartVpn(nextIps, nextRoutes, nextExitNodeAddress);
      this.activeIps = nextIps;
      this.activeRoutes = nextRoutes;
      this.activeExitNodeAddress = nextExitNodeAddress;
      this.rejectedConfig = '';
      if (this.running) {
        this.persistSuccessfulConfig();
      }
      hilog.info(DOMAIN, TAG,
        'TAILNET_VPN_REBUILD PASS|reason=%{public}s|routes=%{public}s|exitNode=%{public}s',
        reason, this.activeRoutes, this.activeExitNodeAddress);
      return true;
    } catch (error) {
      const detail: string = error instanceof Error ? error.message : 'unknown-error';
      hilog.error(DOMAIN, TAG, 'TAILNET_VPN_REBUILD FAIL|reason=%{public}s|detail=%{public}s', reason, detail);
      // eslint-disable-next-line @typescript-eslint/await-thenable
      await nativeBridge.tailnetStop().catch(() => {
      });
      await this.destroyVpnConnection().catch(() => {
      });
      if (previousIps.length > 0) {
        try {
          await this.createAndStartVpn(previousIps, previousRoutes, previousExitNodeAddress);
          this.activeIps = previousIps;
          this.activeRoutes = previousRoutes;
          this.activeExitNodeAddress = previousExitNodeAddress;
          this.rejectedConfig = `${nextIps}|${nextRoutes}|${nextExitNodeAddress}`;
          if (this.running) {
            this.persistSuccessfulConfig();
          }
          hilog.info(DOMAIN, TAG,
            'TAILNET_VPN_REBUILD ROLLBACK_PASS|reason=%{public}s|routes=%{public}s|exitNode=%{public}s',
            reason, previousRoutes, previousExitNodeAddress);
          return false;
        } catch (rollbackError) {
          const rollbackDetail: string = rollbackError instanceof Error ? rollbackError.message : 'unknown-error';
          hilog.error(DOMAIN, TAG, 'TAILNET_VPN_REBUILD ROLLBACK_FAIL|reason=%{public}s|detail=%{public}s',
            reason, rollbackDetail);
        }
      }
      throw new Error(detail);
    } finally {
      this.rebuildInProgress = false;
    }
  }

  private startRouteMonitor(): void {
    this.stopRouteMonitor();
    this.routePollTimer = setInterval((): void => {
      this.refreshControlPlaneRoutes('control-plane');
    }, ROUTE_POLL_INTERVAL_MS);
    hilog.info(DOMAIN, TAG, 'TAILNET_ROUTE_MONITOR STARTED|intervalMs=%{public}d', ROUTE_POLL_INTERVAL_MS);
  }

  private stopRouteMonitor(): void {
    if (this.routePollTimer >= 0) {
      clearInterval(this.routePollTimer);
      this.routePollTimer = -1;
      hilog.info(DOMAIN, TAG, 'TAILNET_ROUTE_MONITOR STOPPED');
    }
  }

  private startProductBridge(): void {
    if (this.productCommandTimer >= 0) {
      return;
    }
    // 多账号的产品快照由注册表按档案写入，主 server 的订阅回调在 mux 下无意义。
    if (!this.multiSession) {
      this.bindProductEvents();
    } else {
      this.taildropCommands.start();
      this.taildropReceiver.start();
    }
    this.productCommandTimer = setInterval((): void => {
      this.processProductCommands();
    }, PRODUCT_COMMAND_POLL_INTERVAL_MS);
  }

  private stopProductBridge(): void {
    this.taildropReceiver.stop();
    this.taildropCommands.stop();
    this.productEvents.stop();
    nativeBridge.tailnetUnwatchProductStatus();
    if (this.productCommandTimer >= 0) {
      clearInterval(this.productCommandTimer);
      this.productCommandTimer = -1;
    }
    this.pingInProgress = false;
    // 会话或引擎停止时作废在途探测：旧回调既不回写结果，也不清掉后续实例的忙态。
    this.pingGeneration++;
    this.pingSessionId = '';
    this.logoutInProgress = false;
  }

  private bindProductEvents(): void {
    const generation: number = this.productEvents.start();
    try {
      nativeBridge.tailnetWatchProductStatus((): void => { this.productEvents.notify(generation); });
      this.trace.mark('product-watch-ready');
    } catch (_) {
      // 订阅不可用时保留周期性对账。
      this.trace.mark('product-watch-failed');
    }
  }

  private processProductCommands(): void {
    if (!this.running || this.stopping) {
      return;
    }
    this.taildropCommands.tick();
    this.taildropReceiver.tick();
    if (!this.logoutInProgress && TailnetRecoveryStore.consumeLogoutRequest(this.context.filesDir)) {
      this.logoutInProgress = true;
      nativeBridge.tailnetLogout().then((): void => {
        const result: TailnetLogoutResult = { success: true, error: '' };
        TailnetRecoveryStore.saveLogoutResult(this.context.filesDir, result);
      }).catch((error: Error): void => {
        const result: TailnetLogoutResult = { success: false, error: error.message };
        TailnetRecoveryStore.saveLogoutResult(this.context.filesDir, result);
      }).finally((): void => {
        this.logoutInProgress = false;
      });
      return;
    }
    const now: number = Date.now();
    // 多账号状态由 TailnetSessionRegistry 按档案分别落库；单账号产品快照只读主 server，
    // 在此模式下刷新会写入与当前账号无关的旧数据。
    if (!this.multiSession && now - this.lastProductStatusRefresh >= PRODUCT_STATUS_REFRESH_INTERVAL_MS) {
      this.refreshProductStatus();
    }
    if (this.pingInProgress) {
      return;
    }
    const request: TailnetPingRequest | undefined =
      TailnetRecoveryStore.consumePingRequest(this.context.filesDir);
    if (request === undefined) {
      return;
    }
    const sessionId: string = request.session;
    // 领取后立刻复查取消：UI 可能在 claim 与本次检查之间写入取消。
    if (TailnetRecoveryStore.isPingCancelled(this.context.filesDir, sessionId)) {
      return;
    }
    const profileId: string = request.profileId;
    const profileGeneration: number = profileId.length > 0 ?
      this.sessions.profileGeneration(profileId) : this.recoveryGeneration;
    if ((profileId.length > 0 && !this.sessions.isActive(profileId)) || (request.round > 1 &&
        (this.pingSessionId !== sessionId || this.pingSessionProfileGeneration !== profileGeneration))) {
      const response: TailnetPingResult = { session: sessionId, round: request.round,
        terminal: true, success: false, result: '', error: '目标账号当前未连接' };
      TailnetRecoveryStore.savePingResultUnlessNewer(this.context.filesDir, response);
      return;
    }
    this.pingSessionId = sessionId;
    this.pingSessionProfileGeneration = profileGeneration;
    const generation: number = ++this.pingGeneration;
    this.pingInProgress = true;
    void this.runProductPing(request, generation, profileGeneration);
  }

  // await 同时接住 NAPI 同步抛出和异步失败；任何收尾都必须匹配当前桥代次。
  private async runProductPing(request: TailnetPingRequest, generation: number,
    profileGeneration: number): Promise<void> {
    // 每轮独立 Disco 探测（单轮 3s）；UI 按会话和轮次读取结果并串行推进。
    const response: TailnetPingResult = { session: request.session, round: request.round,
      success: false, result: '', error: '' };
    try {
      response.result = await nativeBridge.tailnetPingPath(request.address, request.profileId);
      response.success = true;
    } catch (error) {
      response.error = error instanceof Error ? error.message : '连接测试失败';
    } finally {
      if (generation === this.pingGeneration) { this.pingInProgress = false; }
    }
    if (!this.pingStillValid(generation, profileGeneration, request.profileId, request.session)) { return; }
    try {
      TailnetRecoveryStore.savePingResultUnlessNewer(this.context.filesDir, response);
    } catch (_) {
      hilog.warn(DOMAIN, TAG, 'Failed to publish peer test result');
    }
  }

  // 迟到回调是否仍属于当前实例与当前 profile 代次，且未被取消。
  private pingStillValid(generation: number, profileGeneration: number,
    profileId: string, sessionId: string): boolean {
    if (generation !== this.pingGeneration) { return false; }
    if (profileId.length > 0) {
      if (!this.sessions.isActive(profileId) || this.sessions.profileGeneration(profileId) !== profileGeneration) {
        return false;
      }
    }
    if (profileId.length === 0 && this.recoveryGeneration !== profileGeneration) {
      return false;
    }
    return !TailnetRecoveryStore.isPingCancelled(this.context.filesDir, sessionId);
  }

  private productReadInProgress: boolean = false;
  private routeReadInProgress: boolean = false;
  private dnsReadInProgress: boolean = false;

  private async refreshProductStatus(fromEvent: boolean = false): Promise<void> {
    if (this.productReadInProgress || this.stopping) { return; }
    this.productReadInProgress = true;
    const traceId: string = this.trace.getId();
    this.lastProductStatusRefresh = Date.now();
    try {
      const started: number = Date.now();
      const statusJson: string = await nativeBridge.tailnetProductStatus();
      if (this.stopping || traceId !== this.trace.getId()) { return; }
      const fetched: number = Date.now();
      if (statusJson.length > 0) {
        const normalized: string = this.normalizeProductStatus(statusJson);
        const value: ProductStatusCandidate = JSON.parse(normalized) as ProductStatusCandidate;
        const count: number = value.peers?.length ?? 0;
        TailnetRecoveryStore.saveProductStatus(this.context.filesDir, normalized);
        if (fromEvent || count !== this.tracedPeers || Date.now() - started >= 100 ||
            (count === 0 && Date.now() - this.lastStatusTrace >= 5000)) {
          this.trace.mark('native-product-fetch-ms', fetched - started);
          this.trace.mark('product-file-written', count);
          this.trace.mark('product-publish-ms', Date.now() - fetched);
          this.tracedPeers = count;
          this.lastStatusTrace = Date.now();
        }
      }
    } catch (error) {
      const detail: string = error instanceof Error ? error.message : 'unknown-error';
      hilog.warn(DOMAIN, TAG, 'TAILNET_PRODUCT_STATUS FAILED|detail=%{public}s', detail);
    } finally {
      this.productReadInProgress = false;
    }
  }

  private normalizeProductStatus(statusJson: string): string {
    const value: ProductStatusCandidate = JSON.parse(statusJson) as ProductStatusCandidate;
    if (value.dnsName !== undefined && value.account !== undefined && value.peers !== undefined) {
      return JSON.stringify({
        dnsName: value.dnsName,
        account: value.account,
        peers: value.peers,
        traceId: this.trace.getId(),
        updatedAt: Date.now()
      });
    }
    const status: RawTailnetStatus = value;
    const self: RawProductSelf | undefined = status.Self;
    let account: string = '';
    if (self !== undefined && status.User !== undefined) {
      const profile: RawProductUser | undefined = status.User[self.UserID.toString()];
      account = profile?.LoginName ?? '';
    }
    return JSON.stringify({
      dnsName: self?.DNSName?.replace(/\.$/, '') ?? '',
      account: account,
      peers: [],
      traceId: this.trace.getId(),
      updatedAt: Date.now()
    });
  }

  private async refreshControlPlaneRoutes(reason: string): Promise<void> {
    if (this.routeReadInProgress) { return; }
    this.routeReadInProgress = true;
    try {
      await this.reconcileControlPlaneRoutes(reason);
    } finally {
      this.routeReadInProgress = false;
    }
  }

  private async reconcileControlPlaneRoutes(reason: string): Promise<void> {
    if (this.rebuildInProgress || this.stopping) {
      return;
    }
    let status: TailnetStatus;
    const generation: number = this.recoveryGeneration;
    try {
      status = await nativeBridge.tailnetStatus();
      if (this.rebuildInProgress || this.stopping || generation !== this.recoveryGeneration) { return; }
      this.logDnsDiagnostics(reason);
    } catch (error) {
      const detail: string = error instanceof Error ? error.message : 'unknown-error';
      hilog.error(DOMAIN, TAG, 'TAILNET_ROUTE_REFRESH STATUS_FAILED|detail=%{public}s', detail);
      return;
    }
    if (!status.running) {
      return;
    }
    if (this.stopping || this.rebuildInProgress || generation !== this.recoveryGeneration) { return; }
    const nextIps: string = this.normalizeCsv(status.ips);
    const advertisedRoutes: string = this.normalizeCsv(status.routes);
    const nextRoutes: string = this.acceptSubnetRoutes ? advertisedRoutes : '';
    const nextLocalRoutes: string = this.normalizeCsv(this.physicalNetwork.getLocalRouteCidrs().join(','));
    // running 必须有活控制面映射：空路由意味着已被撤回。
    if (this.knownRoutes !== advertisedRoutes) {
      this.knownRoutes = advertisedRoutes;
      if (this.running) { this.persistSuccessfulConfig(); }
    }
    if (nextIps === this.activeIps && nextRoutes === this.activeRoutes &&
        (this.activeExitNodeAddress.length === 0 || nextLocalRoutes === this.activeLocalRoutes)) {
      return;
    }
    const nextConfig: string = `${nextIps}|${nextRoutes}|${this.activeExitNodeAddress}|${nextLocalRoutes}`;
    if (nextConfig === this.rejectedConfig) {
      return;
    }
    hilog.info(DOMAIN, TAG, 'TAILNET_ROUTE_REFRESH DETECTED|old=%{public}s|new=%{public}s',
      this.activeRoutes, nextRoutes);
    try {
      await this.rebuildVpn(nextIps, nextRoutes, this.activeExitNodeAddress, reason);
    } catch (error) {
      const detail: string = error instanceof Error ? error.message : 'unknown-error';
      hilog.error(DOMAIN, TAG, 'TAILNET_ROUTE_REFRESH FAILED|detail=%{public}s', detail);
    }
  }


  private async logDnsDiagnostics(reason: string): Promise<void> {
    if (this.dnsReadInProgress || this.stopping) { return; }
    this.dnsReadInProgress = true;
    const generation: number = this.recoveryGeneration;
    try {
      const diagnostics: string = (await nativeBridge.tailnetDnsDiagnostics()).trim();
      if (this.stopping || generation !== this.recoveryGeneration || diagnostics.length === 0 ||
          diagnostics === this.lastDnsDiagnostics) { return; }
      this.lastDnsDiagnostics = diagnostics;
      hilog.info(DOMAIN, TAG, 'TAILNET_DNS_DIAGNOSTICS|reason=%{public}s|detail=%{public}s',
        reason, diagnostics);
    } catch (_) {
      // 诊断不得打断隧道生命周期或路由对账。
    } finally {
      this.dnsReadInProgress = false;
    }
  }

  private async logInternalDnsDiagnostics(reason: string): Promise<void> {
    try {
      // eslint-disable-next-line @typescript-eslint/await-thenable
      const diagnostics: string = await nativeBridge.tailnetQueryDnsDiagnostics(
        'connectivitycheck.platform.hicloud.com');
      hilog.info(DOMAIN, TAG,
        'TAILNET_INTERNAL_DNS_DIAGNOSTICS|reason=%{public}s|%{public}s', reason, diagnostics);
    } catch (error) {
      const detail: string = error instanceof Error ? error.message : 'unknown-error';
      hilog.error(DOMAIN, TAG,
        'TAILNET_INTERNAL_DNS_DIAGNOSTICS|reason=%{public}s|result=exception|detail=%{public}s',
        reason, detail);
    } finally {
      this.logDnsDiagnostics(`internal-${reason}`);
    }
  }

  private writeResult(result: string): void {
    if (this.stopping) { return; }
    this.vpnRuntime.writeResult(this.context, this.resultFile, `${result}|trace=${this.trace.getId()}`, TAG);
    this.trace.mark('vpn-result-write-attempted');
  }

  private persistSuccessfulConfig(): void {
    const config: TailnetRecoveryConfig = {
      version: 1,
      desired: true,
      stateDir: this.stateDir,
      hostname: this.hostname,
      controlUrl: this.controlUrl,
      ips: this.activeIps,
      routes: this.activeRoutes,
      knownRoutes: this.knownRoutes,
      exitNodeAddress: this.activeExitNodeAddress,
      resultFile: this.resultFile,
      acceptSubnetRoutes: this.acceptSubnetRoutes,
      useTailnetDns: this.useTailnetDns,
      allowLocalLanAccess: this.allowLocalLanAccess,
      recoveryGeneration: this.recoveryGeneration,
      updatedAt: Date.now()
    };
    TailnetRecoveryStore.save(this.context.filesDir, config);
    hilog.info(DOMAIN, TAG,
      'TAILNET_RECOVERY_CONFIG SAVED|generation=%{public}d|desired=true|routes=%{public}s|exitNode=%{public}s',
      this.recoveryGeneration, this.activeRoutes, this.activeExitNodeAddress);
  }

  private async destroyVpnConnection(): Promise<void> {
    if (!this.vpnRuntime.active) {
      return;
    }
    const releasedFd: number = await this.vpnRuntime.destroy();
    hilog.info(DOMAIN, TAG,
      'TAILNET_TUN_FD RELEASED|generation=%{public}d|fd=%{public}d',
      this.recoveryGeneration, releasedFd);
    hilog.info(DOMAIN, TAG, 'TAILNET_VPN_DESTROYED');
  }
}
