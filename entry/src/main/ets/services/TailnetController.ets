import { common, Want } from '@kit.AbilityKit';
import { commonEventManager } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeBridge, { TailnetStatus } from '../native/TailscaleNativeBridge';
import { AppState, ConnectionMode, TailnetPeerState } from '../models/AppState';
import { TailscaleState } from '../models/TailscaleState';
import { PhysicalNetworkMonitor } from '../network/PhysicalNetworkMonitor';
import { TailnetProfileStore, TailnetProfileDocument, TailnetProfileRecord } from '../recovery/TailnetProfileStore';
import { TailnetSessionState, TailnetSessionPolicy, TailnetRouteChoice } from '../models/TailnetSessionState';
import { TailnetRouteChoiceStore } from '../recovery/TailnetRouteChoiceStore';
import { TailnetExitStore, TailnetExitSelection } from '../recovery/TailnetExitStore';
import { TailnetRuntimeStore, TailnetRuntimeSnapshot } from '../recovery/TailnetRuntimeStore';
import { ConnectionTrace } from '../network/ConnectionTrace';
import { HttpConnectionInvalidator } from '../network/HttpConnectionInvalidator';
import { TailnetPhysicalNetworkListener } from './tailscale/TailnetPhysicalNetworkListener';
import { OperationLog } from './OperationLog';
import { AppErrorReporter } from './AppErrorReporter';
import { OperationDeadline, CONNECTION_TIMEOUT_MS, DISCONNECTION_TIMEOUT_MS } from './OperationDeadline';
import { VpnAuthorization } from './VpnAuthorization';
import { WebAuthorizationCoordinator, WebAuthorizationHost } from './WebAuthorizationCoordinator';
import { VpnChannelPolicy } from './VpnChannelPolicy';
import { VpnCardStatus } from '../vpncard/VpnCardStatus';
import {
  TailnetPingResult,
  TailnetLogoutResult,
  TailnetProductPeer,
  TailnetProductStatus,
  TailnetRecoveryConfig,
  TailnetRecoveryStore
} from '../recovery/TailnetRecoveryStore';

const DOMAIN = 0x0000;
const TAG = 'TailnetProduct';
const BUNDLE_NAME = 'com.dreamist.homoxnet_oh';
const VPN_ABILITY_NAME = 'HomoXnetVpnExtension';
const VPN_RESULT_FILE = 'homoxnet-vpn-result.txt';
const OFFICIAL_CONTROL_URL = 'https://controlplane.tailscale.com';
const STATUS_POLL_INTERVAL_MS = 2000;
const VPN_RESULT_POLL_INTERVAL_MS = 500;
const VPN_RESULT_MAX_ATTEMPTS = 480;
const PRODUCT_POLL_INTERVAL_MS = 500;
// 单轮 Disco 探测在原生侧限时 3s，peer-relay 路径另加最多 2s 状态查询；
// 500ms 轮询 16 次 = 8s，覆盖 3s + 2s + 请求领取与回填余量。
const PING_ROUND_MAX_ATTEMPTS = 16;
const PING_ROUND_TOTAL = 10;
// 完成本轮后至少等待一秒再发布下一轮；首轮立即发出。
const PING_ROUND_GAP_MS = 1000;
const PRODUCT_STATUS_FRESH_MS = 10000;
// 勾选变化后按需整体重连的最小间隔，避免连续勾选触发重复重启。
const SELECTION_RECONNECT_MIN_INTERVAL_MS = 3000;
// 产品心跳周期 500ms：连续 10 次没有任何已选账号在线才判定为陈旧连接。
const STALE_CONNECTION_POLLS = 10;

// 原生 Disco 探测返回的归一化摘要；不包含节点 UDP 端点等敏感细节。
interface NativePingPathSummary {
  via: string;
  latencyMs: number;
  relayCode: string;
}

// 每个 UI 授权会话拥有独立 token 与取消清理屏障，旧 finally 不得触碰新会话。
interface ProfileAuthorizationSession {
  token: number;
  profileId: string;
  cancelled: boolean;
  isNewProfile: boolean;
  cancelCleanup: Promise<void>;
  authKey: string;
}

export class TailnetController implements WebAuthorizationHost {
  // 新档案从预检到授权落库共享串行边界，避免多个免费首条同时通过。
  private static profileCreationQueue: Promise<void> = Promise.resolve();
  private lifetime: number = 0;
  private connectionGateGeneration: number = 0;
  private connectionGatePending: boolean = false;
  private selectionGateGeneration: number = 0;
  private addRequestGeneration: number = 0;
  private addRequestPending: boolean = false;
  private expectedProductTraceId: string = '';
  private lastLoggedDnsAvailable: boolean | undefined = undefined;
  private trace: ConnectionTrace = new ConnectionTrace('ui');
  private tracedPeerCount: number = -1;
  private lastPeerTrace: number = 0;
  private context: common.UIAbilityContext | undefined = undefined;
  private state: AppState | undefined = undefined;
  private onToast: (message: string) => void = (): void => {
  };
  private loginNetwork: PhysicalNetworkMonitor = new PhysicalNetworkMonitor(
    'product-login', new TailnetPhysicalNetworkListener());
  private statusPollTimer: number = -1;
  private vpnPollTimer: number = -1;
  private vpnPollAttempts: number = 0;
  private startGeneration: number = 0;
  private operationDeadline: OperationDeadline = new OperationDeadline();
  private vpnStartInProgress: boolean = false;
  private vpnExtensionRequested: boolean = false;
  private vpnCleanup: Promise<void> = Promise.resolve();
  private nativeStopPending: Promise<boolean> = Promise.resolve(true);
  private productPollTimer: number = -1;
  private restoreStatusTimer: number = -1;
  // UUID 标识整组测试，轮次在组内递增；进程重启或时钟回拨也不会复用会话身份。
  private activePingSessionId: string = '';
  private activePingProfileId: string = '';
  private activePingAddress: string = '';
  private pingPollAttempts: number = 0;
  private pingRoundTimer: number = -1;
  // 当前测试会话已完成的轮数；与 state.testRoundsCompleted 同步递增。
  private pingRoundsDone: number = 0;
  private logoutInProgress: boolean = false;
  private fastReconnectGeneration: number = 0;
  private connectionStartedAt: number = 0;
  private httpConnectionInvalidator: HttpConnectionInvalidator = new HttpConnectionInvalidator();
  private readyFinalizationInProgress: boolean = false;
  private statusPollReadInProgress: boolean = false;
  // 授权与登录状态机（网页登录/授权码/浏览器回跳）；本类以
  // WebAuthorizationHost 身份向其暴露连接编排能力，公开 API 不变。
  private authorization: WebAuthorizationCoordinator = new WebAuthorizationCoordinator(this);
  private profileAuthorizationBusy: boolean = false;
  private authorizationSessionSequence: number = 0;
  private authorizationQueue: Promise<void> = Promise.resolve();
  private activeAuthorizationSession: ProfileAuthorizationSession | undefined = undefined;
  private authorizationSessions: Map<number, ProfileAuthorizationSession> = new Map<number, ProfileAuthorizationSession>();
  private profileRefreshBusy: boolean = false;
  private lastProfileDbRefresh: number = 0;
  private selectionRevision: number = 0;
  private authorizationResumeProfileId: string = '';
  private authorizationResumeRevision: number = -1;
  private authorizationResumeConnection: boolean = false;
  // 运行期改选后重新对齐连接的最近一次请求时间与陈旧会话计数。
  private lastSelectionReconnectAt: number = 0;
  private staleConnectionPolls: number = 0;
  private staleRestartRevision: number = -1;
  // 用户是否希望保持连接。勾选变化与收尾都会读取它，不能用 stop() 提前
  // 置 false 的 connectionEnabled 代替，否则断开收尾期间的改选会丢失意图。
  private connectionDesired: boolean = false;
  // 全部账号失败后的重试独立于已关闭的连接开关，手动操作和销毁立即取消。
  private retryTimer: number = -1;
  private retryAttempt: number = 0;
  private retryRevision: number = 0;

  // 取消仅恢复本流程暂时撤下的账号；用户期间改选或身份已失效时不反向覆盖。
  cancelProfileAuthorization(profileId: string = ''): void {
    this.cancelActiveAuthorization(profileId);
    const id: string = this.authorizationResumeProfileId;
    if (id.length === 0 || this.context === undefined || this.state === undefined) { return; }
    this.authorizationResumeProfileId = '';
    if (this.authorizationResumeRevision !== this.selectionRevision) { return; }
    const selected: string[] = this.state.tailscale.sessions.filter((session: TailnetSessionState): boolean => session.selected)
      .map((session: TailnetSessionState): string => session.profileId);
    void this.setSelectedProfileIds(selected.concat(id)).then((): void => {
      if (this.authorizationResumeConnection && this.state !== undefined &&
        !this.state.tailscale.connectionEnabled && !this.state.connectionBusy) {
        this.setConnectionEnabled(true);
      }
    }).catch((error: Error): void => AppErrorReporter.report('选择保存失败，请重试', error, '操作失败', false));
  }

  // 只取消指定账号拥有的授权会话；Native stop 唤醒可能仍在等待的 tailnetStart。
  private cancelActiveAuthorization(profileId: string): void {
    this.authorizationSessions.forEach((session: ProfileAuthorizationSession): void => {
      if (profileId.length > 0 && session.profileId !== profileId) { return; }
      this.cancelAuthorizationSession(session);
    });
  }

  private cancelAuthorizationSession(session: ProfileAuthorizationSession): void {
      if (session.cancelled) { return; }
      session.cancelled = true;
      session.authKey = '';
      hilog.info(DOMAIN, TAG, 'AUTH_SESSION|stage=cancel|token=%{public}d', session.token);
      if (this.activeAuthorizationSession === session) {
        session.cancelCleanup = nativeBridge.tailnetStop().then((): void => {}, (): void => {});
      }
  }

  // 重新授权前只撤下目标账号，等待 Extension 释放其状态目录；其他账号不停止。
  async prepareProfileAuthorization(profileId: string, closeExit: boolean = false): Promise<void> {
    if (this.context === undefined || this.state === undefined) { throw new Error('授权页面已关闭'); }
    if (this.profileAuthorizationBusy) { await this.authorizationQueue; }
    if (this.context === undefined || this.state === undefined) { throw new Error('授权页面已关闭'); }
    const context: common.UIAbilityContext = this.context;
    const selected: string[] = this.state.tailscale.sessions.filter((session: TailnetSessionState): boolean => session.selected)
      .map((session: TailnetSessionState): string => session.profileId);
    if (!selected.includes(profileId)) { return; }
    this.authorizationResumeConnection = this.state.tailscale.connectionEnabled;
    await this.setSelectedProfileIds(selected.filter((id: string): boolean => id !== profileId), closeExit);
    this.authorizationResumeProfileId = profileId;
    this.authorizationResumeRevision = this.selectionRevision;
    const deadline: number = Date.now() + 45000;
    while (Date.now() < deadline) {
      if (this.context !== context || this.state === undefined) { throw new Error('授权页面已关闭'); }
      const runtime: TailnetRuntimeSnapshot | undefined = TailnetRuntimeStore.load(context.filesDir,
        profileId, this.expectedProductTraceId);
      const session: TailnetSessionState | undefined = this.state.tailscale.sessions
        .find((item: TailnetSessionState): boolean => item.profileId === profileId);
      // 以下阶段都表示该账号已不再占用状态目录：已断开、认证失效、连接失败。
      const released: boolean = (runtime !== undefined &&
        (runtime.phase === 'disconnected' || runtime.phase === 'loginRequired' ||
          runtime.phase === 'expired' || runtime.phase === 'error')) ||
        (session !== undefined && !session.selected &&
          (session.phase === 'disconnected' || session.phase === 'loginRequired' ||
            session.phase === 'expired' || session.phase === 'error'));
      if ((!this.state.tailscale.connectionEnabled && !this.state.connectionBusy) || released) { return; }
      await new Promise<void>((resolve): void => { setTimeout(resolve, 200); });
    }
    throw new Error('账号断开超时，请重试');
  }

  // 重新授权的身份来源：数据库记录的账号 ID 优先，未迁移历史数据才退回邮箱形式的显示名。
  private expectedProfileAccountId(filesDir: string, profileId: string, displayName: string): string {
    const stored: string = TailnetProfileStore.loadAccountId(filesDir, profileId);
    if (stored.length > 0) { return stored; }
    const status: TailnetProductStatus | undefined =
      TailnetRecoveryStore.loadProfileProductStatus(filesDir, profileId);
    if (status !== undefined && typeof status.account === 'string' && status.account.trim().length > 0) {
      return status.account.trim();
    }
    const name: string = displayName.trim();
    // 旧版本把授权返回的账号 ID 直接写成显示名，只有形似邮箱时才作为身份。
    return name.includes('@') ? name : '';
  }

  // UI 进程仅运行授权控制面，返回 true 表示账号状态已保存。
  async authorizeProfileWithKey(profileId: string, authKey: string,
    pendingProfile?: TailnetProfileRecord, useWeb: boolean = false): Promise<boolean> {
    const token: number = ++this.authorizationSessionSequence;
    const owner: ProfileAuthorizationSession = { token: token, profileId: profileId, cancelled: false,
      isNewProfile: pendingProfile !== undefined, cancelCleanup: Promise.resolve(), authKey: authKey };
    this.authorizationSessions.set(token, owner);
    const previous: Promise<void> = pendingProfile === undefined ? this.authorizationQueue :
      Promise.all([this.authorizationQueue, TailnetController.profileCreationQueue]).then((): void => {});
    const queued: Promise<boolean> = previous.then((): Promise<boolean> =>
      this.performProfileAuthorization(owner, profileId, pendingProfile, useWeb));
    this.authorizationQueue = queued.then((): void => {}, (): void => {});
    if (pendingProfile !== undefined) { TailnetController.profileCreationQueue = this.authorizationQueue; }
    return queued.finally((): void => { this.authorizationSessions.delete(token); owner.authKey = ''; });
  }

  // Native UI server 与登录网络监听器均为单实例，因此授权按会话串行并用 token 隔离取消和清理。
  private async performProfileAuthorization(owner: ProfileAuthorizationSession, profileId: string,
    pendingProfile?: TailnetProfileRecord, useWeb: boolean = false): Promise<boolean> {
    const token: number = owner.token;
    const context: common.UIAbilityContext | undefined = this.context;
    if (context === undefined || this.state === undefined) { throw new Error('授权页面已关闭'); }
    const checkAuthorizationOwner = (): void => {
      if (owner.cancelled || this.activeAuthorizationSession !== owner || this.context !== context) {
        throw new Error('__AUTHORIZATION_CANCELLED__');
      }
    };
    if (owner.cancelled) { return false; }
    const document: TailnetProfileDocument | undefined = TailnetProfileStore.loadDocument(context.filesDir);
    const profile: TailnetProfileRecord | undefined = pendingProfile ?? document?.profiles.find((item: TailnetProfileRecord): boolean => item.profileId === profileId);
    if (profile === undefined || (!useWeb && !owner.authKey.startsWith('tskey-auth-'))) { throw new Error('授权参数无效'); }
    // 重新授权必须回落到原账号 ID；displayName 是可编辑的显示名，不能当作身份。
    // 优先取状态快照记录的真实账号，其次用仍像邮箱的显示名兼容旧数据。
    const session: TailnetSessionState | undefined = this.state.tailscale.sessions
      .find((item: TailnetSessionState): boolean => item.profileId === profileId);
    const expectedAccountId: string = pendingProfile === undefined ?
      this.expectedProfileAccountId(context.filesDir, profileId, profile.displayName) : '';
    if (session?.phase === 'connected' || session?.phase === 'connecting') {
      throw new Error('请先断开需要重新授权的 tailnet');
    }
    this.activeAuthorizationSession = owner;
    this.profileAuthorizationBusy = true;
    hilog.info(DOMAIN, TAG, 'AUTH_SESSION|stage=start|token=%{public}d', token);
    // 重新授权先在隔离暂存目录完成，验明账号身份后才替换原目录。
    // 这样不同账号的授权码不会破坏原有身份，也不需要先注销旧身份。
    const stagingDir: string = `${context.filesDir}/tailnet-auth-staging/${profileId}-${token}`;
    let openedUrl: string = '';
    try {
      // 授权前先核对实际仓储是否可用。
      if (pendingProfile !== undefined) {
        if (!await this.ensureCanAddProfile()) { return false; }
        checkAuthorizationOwner();
      }
      hilog.info(DOMAIN, TAG, 'TAILNET_AUTH_FLOW|stage=cleanup-prepare');
      const preparation: Promise<TailnetStatus> | undefined = this.authorization.preparedStart();
      this.authorization.invalidatePreparedStart();
      if (preparation !== undefined) { await preparation.catch((): void => {}); }
      checkAuthorizationOwner();
      await this.authorization.cleanupBarrier();
      checkAuthorizationOwner();
      hilog.info(DOMAIN, TAG, 'TAILNET_AUTH_FLOW|stage=native-stop');
      if (!await nativeBridge.tailnetStop()) { throw new Error('无法清理授权会话'); }
      checkAuthorizationOwner();
      TailnetProfileStore.clearStaging(stagingDir);
      TailnetProfileStore.ensureStagingParent(`${context.filesDir}/tailnet-auth-staging`);
      hilog.info(DOMAIN, TAG, 'TAILNET_AUTH_FLOW|stage=login-network-start');
      await this.loginNetwork.start();
      checkAuthorizationOwner();
      hilog.info(DOMAIN, TAG, 'TAILNET_AUTH_FLOW|stage=native-start');
      const pending: Promise<TailnetStatus> = nativeBridge.tailnetStart(stagingDir,
        profile.recovery.hostname, owner.authKey, profile.recovery.controlUrl, false, useWeb ? 1000 : 30000, '0', useWeb);
      owner.authKey = '';
      let status: TailnetStatus;
      try {
        status = await pending;
        checkAuthorizationOwner();
      } catch (error) {
        if (useWeb) { throw new Error('获取登录链接失败，请检查网络后重试'); }
        const detail: string = error instanceof Error ? error.message : '授权失败，请重试';
        throw new Error(detail);
      }
      // 网页认证与授权码共用隔离目录；链接只在内存中交给系统浏览器。
      if (useWeb) {
        const deadline: number = Date.now() + 180000;
        // Native running 表示 Tailscale 已完成控制面认证；authUrl 只负责打开浏览器。
        while (!status.running && Date.now() < deadline) {
          checkAuthorizationOwner();
          if (status.authUrl.length > 0 && !status.authUrl.startsWith('https://login.tailscale.com/')) {
            throw new Error('登录服务返回了不受信任的认证链接');
          }
          if (status.authUrl.startsWith('https://login.tailscale.com/') && status.authUrl !== openedUrl) {
            openedUrl = status.authUrl;
            checkAuthorizationOwner();
            try { await context.openLink(openedUrl, { appLinkingOnly: false }); }
            catch (_) { throw new Error('无法打开网页登录，请重试'); }
            checkAuthorizationOwner();
          }
          await new Promise<void>((resolve): void => { setTimeout(resolve, 500); });
          checkAuthorizationOwner();
          status = await nativeBridge.tailnetStatus();
          checkAuthorizationOwner();
        }
      }
      checkAuthorizationOwner();
      if (!status.running) {
        if (useWeb) {
          throw new Error(openedUrl.length === 0 ? '获取登录链接超时，请检查网络后重试' :
            '网页登录超时，请完成浏览器授权后重试');
        }
        throw new Error('授权失败，请检查授权码后重试');
      }
      const product: TailnetProductStatus = JSON.parse(await nativeBridge.tailnetProductStatus()) as TailnetProductStatus;
      checkAuthorizationOwner();
      if (typeof product.account !== 'string' || product.account.trim().length === 0) {
        throw new Error('无法读取授权账号 ID，请重试');
      }
      const authorizedAccountId: string = product.account.trim();
      checkAuthorizationOwner();
      // 重新授权必须匹配既有身份；新增档案没有预期账号，仍由首次登录结果命名。
      if (pendingProfile === undefined && (expectedAccountId.length === 0 ||
        authorizedAccountId.toLowerCase() !== expectedAccountId.toLowerCase())) {
        throw new Error(expectedAccountId.length === 0 ? '无法确认原 tailnet 账号 ID，重新授权失败' :
          '授权账号与原 tailnet 不一致，请使用原 tailnet 账号完成授权');
      }
      // 控制面必须先停止，暂存目录才是完整可替换的节点状态。
      if (!await nativeBridge.tailnetStop()) { throw new Error('授权会话清理失败，请重试'); }
      // 账号可能在授权期间被删除，不能用迟到结果重新创建。
      await TailnetProfileStore.refresh(context.filesDir);
      const current: TailnetProfileDocument | undefined = TailnetProfileStore.loadDocument(context.filesDir);
      checkAuthorizationOwner();
      let targetProfileId: string = profileId;
      let saved: TailnetProfileRecord | undefined = pendingProfile ?? current?.profiles.find((item: TailnetProfileRecord): boolean => item.profileId === profileId);
      if (pendingProfile !== undefined && current !== undefined) {
        const existing: TailnetProfileRecord | undefined = current.profiles.find((item: TailnetProfileRecord): boolean => {
          const knownId: string = TailnetProfileStore.loadAccountId(context.filesDir, item.profileId) ||
            this.state?.tailscale.sessions.find((candidate: TailnetSessionState): boolean =>
              candidate.profileId === item.profileId)?.accountId || item.displayName;
          return knownId.trim().toLowerCase() === authorizedAccountId.toLowerCase();
        });
        if (existing !== undefined) {
          const session: TailnetSessionState | undefined = this.state?.tailscale.sessions.find(
            (item: TailnetSessionState): boolean => item.profileId === existing.profileId);
          const authorizationState: string = TailnetProfileStore.loadAuthorizationState(context.filesDir, existing.profileId);
          const productStatus: TailnetProductStatus | undefined = TailnetRecoveryStore.loadProfileProductStatus(
            context.filesDir, existing.profileId);
          const keyExpiresAt: number = Math.max(session?.keyExpiresAt ?? 0, productStatus?.keyExpiresAt ?? 0);
          const authorizationValid: boolean = this.isAuthorizationValid(
            TailnetRecoveryStore.isProfileAuthenticated(context.filesDir, existing.profileId),
            authorizationState, keyExpiresAt, Date.now());
           if (authorizationValid) {
             if (!useWeb) { throw new Error('该账号已存在且授权有效'); }
             this.showToast('该账号已存在且授权有效');
             return false;
          }
          targetProfileId = existing.profileId;
          saved = existing;
        }
      }
      if (saved === undefined) { throw new Error('该 tailnet 已删除'); }
      // 新档案在替换目录和落库前再次检查实际仓储。
      if (pendingProfile !== undefined && targetProfileId === profileId) {
        if (!await this.ensureCanAddProfile()) { return false; }
        checkAuthorizationOwner();
      }
      // 身份已确认：用已验证的节点状态替换原账号目录，保持 stateDir 路径不变。
      // 与原「先注销再登录」流程等价：两者都会为该账号新建节点身份。
      checkAuthorizationOwner();
      TailnetProfileStore.replaceStateDirectory(stagingDir, saved.recovery.stateDir);
      saved.displayName = authorizedAccountId;
      saved.recovery.ips = status.ips;
      saved.recovery.routes = status.routes;
      saved.recovery.updatedAt = Date.now();
      if (!TailnetProfileStore.saveProfile(context.filesDir, saved) ||
        !TailnetProfileStore.setAccountId(context.filesDir, targetProfileId, authorizedAccountId)) {
        throw new Error('授权状态保存失败');
      }
      checkAuthorizationOwner();
      if (!await TailnetProfileStore.clearAuthorizationState(context.filesDir, targetProfileId)) {
        throw new Error('授权状态保存失败');
      }
      checkAuthorizationOwner();
      if (!TailnetRecoveryStore.markProfileAuthenticated(context.filesDir, targetProfileId)) {
        throw new Error('授权状态保存失败');
      }
      TailnetRuntimeStore.clear(context.filesDir, targetProfileId);
      TailnetRecoveryStore.saveProfileProductStatus(context.filesDir, targetProfileId, JSON.stringify(product));
      this.refreshProfileList();
    } catch (error) {
      if (!(error instanceof Error) || error.message !== '__AUTHORIZATION_CANCELLED__') {
        if (error instanceof Error) { throw error; }
        throw new Error(String(error));
      }
      hilog.info(DOMAIN, TAG, 'AUTH_SESSION|stage=cancelled|token=%{public}d', token);
      return false;
    } finally {
      owner.authKey = '';
      if (this.activeAuthorizationSession === owner) {
        try {
          await owner.cancelCleanup;
          if (!await nativeBridge.tailnetStop()) { throw new Error('授权会话清理失败，请重试'); }
        } finally {
          this.loginNetwork.stop();
          TailnetProfileStore.clearStaging(stagingDir);
          this.profileAuthorizationBusy = false;
          this.activeAuthorizationSession = undefined;
          hilog.info(DOMAIN, TAG, 'AUTH_SESSION|stage=cleanup-complete|token=%{public}d', token);
        }
      } else {
        TailnetProfileStore.clearStaging(stagingDir);
      }
    }
      if (this.authorizationResumeProfileId === profileId && this.authorizationResumeRevision === this.selectionRevision) {
        const selected: string[] = this.state?.tailscale.sessions
          .filter((item: TailnetSessionState): boolean => item.selected)
          .map((item: TailnetSessionState): string => item.profileId) ?? [];
        await this.setSelectedProfileIds(selected.concat(profileId));
        this.authorizationResumeProfileId = '';
        if (this.authorizationResumeConnection && this.state !== undefined &&
          !this.state.tailscale.connectionEnabled && !this.state.connectionBusy) {
        const resumed: TailnetSessionState | undefined = this.state.tailscale.sessions
          .find((item: TailnetSessionState): boolean => item.profileId === profileId);
        const authorizationState: string = TailnetProfileStore.loadAuthorizationState(context.filesDir, profileId);
        const authorizationStillValid: boolean = resumed !== undefined && resumed.authenticated &&
          authorizationState !== 'expired' && authorizationState !== 'loginRequired';
         if (authorizationStillValid) { this.setConnectionEnabled(true); }
       }
       }
    return true;
  }

  private isAuthorizationValid(authenticated: boolean, authorizationState: string, keyExpiresAt: number, now: number): boolean {
    return authenticated && authorizationState !== 'expired' && authorizationState !== 'loginRequired' &&
      (keyExpiresAt <= 0 || keyExpiresAt > now);
  }

  // ---- WebAuthorizationHost：授权协调器对连接编排侧的能力诉求 ----

  authorizationContext(): common.UIAbilityContext | undefined {
    return this.context;
  }

  authorizationState(): AppState | undefined {
    return this.state;
  }

  authorizationBusy(): boolean {
    return this.state !== undefined && this.state.connectionBusy;
  }

  authorizationVpnStartInProgress(): boolean {
    return this.vpnStartInProgress;
  }

  authorizationGeneration(): number {
    return this.startGeneration;
  }

  authorizationConnectionStartedAt(): number {
    return this.connectionStartedAt;
  }

  authorizationLoginNetwork(): PhysicalNetworkMonitor {
    return this.loginNetwork;
  }

  authorizationShowTip(message: string): void {
    this.showToast(message);
  }

  authorizationStartStatusPolling(): void {
    this.startStatusPolling();
  }

  authorizationStopStatusPolling(): void {
    this.stopStatusPolling();
  }

  authorizationRequestStart(): void {
    this.start();
  }

  authorizationLaunchVpn(ips: string, routes: string): void {
    this.startVpn(ips, routes, 'ui-request');
  }

  authorizationInvalidateGeneration(): void {
    this.startGeneration++;
  }

  authorizationCancelDeadline(): void {
    this.operationDeadline.cancel();
  }

  authorizationFailConnection(detail: string, original: Object): void {
    this.fail(detail, original);
  }

  authorizationMarkDisconnected(): void {
    this.setDisconnected();
  }

  attach(context: common.UIAbilityContext, state: AppState, onToast: (message: string) => void): void {
    this.lifetime++;
    this.context = context;
    this.state = state;
    this.onToast = onToast;
    state.tailscale.profilesLoaded = false;
    // 账号数据已迁移到加密数据库；attach 先登记 Context，再异步加载投影。
    TailnetProfileStore.configure(context);
    void this.initializeProfiles(context);
  }

  // 数据库就绪后才恢复账号投影、授权标记和连接意图，避免用空列表覆盖首页。
  private async initializeProfiles(context: common.UIAbilityContext): Promise<void> {
    try {
      await TailnetProfileStore.initialize(context.filesDir);
      await TailnetProfileStore.refresh(context.filesDir);
    } catch (_) {
      // 数据库不可用时仍允许进入首页，由各账号操作给出明确错误。
    }
    if (this.context !== context || this.state === undefined) { return; }
    this.restoreAfterProfiles(context);
    this.state.tailscale.profilesLoaded = true;
  }

  private restoreAfterProfiles(context: common.UIAbilityContext): void {
    const state: AppState = this.state!;
    this.refreshProfileList();
    const recovery: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.load(context.filesDir);
    this.restorePreferences(recovery);
    this.authorization.restorePending(context.filesDir);
    state.tailscale.authenticated = TailnetRecoveryStore.isAuthenticated(context.filesDir) || recovery !== undefined;
    if (this.restoreLiveProfileConnection(context.filesDir)) { return; }
    if (recovery !== undefined && recovery.desired && this.hasFreshProductStatus(context.filesDir)) {
      if (!state.connectionBusy && state.tailscale.connectionEnabled &&
          state.tailscale.connectionPhase === 'connected') {
        // Reopening the PC window reattaches this controller in the same process.
        // Keep the already observed live session while restarting UI polling.
        state.connectionBusy = false;
        this.refreshProductState();
        this.startProductPolling();
        hilog.info(DOMAIN, TAG, 'TAILNET_RESTORE REATTACH_LIVE');
      } else {
        this.confirmRestoredConnection(recovery);
      }
    } else if (!state.connectionBusy) {
      this.setDisconnected(recovery?.desired === true);
    }
    // 已有档案由各自授权入口管理，不能再预热默认账号覆盖 UI Native server。
    if (state.tailscale.sessions.length === 0) { this.authorization.prepareWebLogin(); }
    // 迁移或刷新可能晚于首次投影，收尾再投影一次。
    this.refreshProfileList();
  }

  detach(): void {
    this.lifetime++;
    this.addRequestGeneration++;
    this.addRequestPending = false;
    this.connectionGateGeneration++;
    this.connectionGatePending = false;
    this.selectionGateGeneration++;
    this.cancelActiveAuthorization('');
    this.cancelConnectionRetry();
    this.operationDeadline.cancel();
    this.stopRestoreStatusPolling();
    this.stopStatusPolling();
    this.stopVpnPolling();
    this.stopProductPolling();
    this.authorization.stopWebReturnPolling();
    this.authorization.invalidatePreparedStart();
    this.loginNetwork.stop();
    this.startGeneration++;
    this.context = undefined;
    this.state = undefined;
    this.onToast = (): void => {
    };
  }

  onPageShow(): void {
    this.refreshProfileList();
    this.refreshProfileProjection(true);
    if (this.context === undefined || this.state === undefined) {
      return;
    }
    if (!this.state.tailscale.profilesLoaded || this.state.connectionBusy || this.profileAuthorizationBusy) {
      return;
    }
    // 已在轮询的多账号会话继续沿用逐档案状态，不经过单账号心跳判定。
    if (this.state.tailscale.multiSessionActive && this.state.tailscale.connectionEnabled && this.productPollTimer >= 0) {
      this.refreshProductState();
      return;
    }
    if (this.restoreLiveProfileConnection(this.context.filesDir)) { return; }
    const recovery: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.load(this.context.filesDir);
    this.restorePreferences(recovery);
    if (recovery !== undefined && recovery.desired && this.hasFreshProductStatus(this.context.filesDir)) {
      if (this.state.tailscale.connectionPhase !== 'connected') {
        this.confirmRestoredConnection(recovery);
      } else {
        this.refreshProductState();
      }
    } else if (this.state.tailscale.connectionPhase !== 'connecting' && this.state.tailscale.connectionPhase !== 'error') {
      this.setDisconnected(recovery?.desired === true);
    }
    if (this.authorization.mode() === 'web' && this.authorization.pending()) {
      this.authorization.checkAuthorizationStatus(true);
    } else {
      this.refresh();
    }
  }

  // 账号数据库被外部改动（例如 debug 到期注入）后立即重投影账号行。
  onProfilesChanged(): void {
    this.refreshProfileProjection(true);
  }

  onVpnRecovery(result: string): void {
    this.stopRestoreStatusPolling();
    this.stopProductPolling();
    this.stopVpnPolling();
    if (result === 'failed' && this.state !== undefined &&
        this.state.tailscale.connectionError.length === 0) {
      // VpnRecoveryMonitor 已带 Extension FAIL 快照上报；这里只兜底快照缺失的情况。
      AppErrorReporter.reportConnection(this.state.tailscale, 'VPN 自动恢复失败，请重新连接',
        'VPN recovery result=failed');
    }
    if (result !== 'ready' || this.context === undefined || this.state === undefined) { return; }
    const config = TailnetRecoveryStore.load(this.context.filesDir);
    if (config?.desired !== true) { return; }
    this.state.tailscale.currentIp = this.firstIPv4(config.ips);
    this.state.tailscale.routes = config.routes;
    this.restorePreferences(config);
    const status = TailnetRecoveryStore.loadProductStatus(this.context.filesDir);
    this.expectedProductTraceId = status?.traceId ?? '';
    if (this.expectedProductTraceId.length > 0) { this.trace.begin(this.expectedProductTraceId); }
    this.httpConnectionInvalidator.invalidateAfterVpnTransition().then((): void => {
      if (this.state?.tailscale.connectionPhase !== 'connected') { return; }
      this.refreshProductState();
      this.startProductPolling();
    });
  }

  setConnectionEnabled(enabled: boolean): Promise<void> {
    this.cancelConnectionRetry();
    this.retryAttempt = 0;
    // 手动开关是用户对连接意图的最终裁决，直接覆盖自动恢复意图。
    this.connectionDesired = enabled;
    if (enabled) {
      return this.start();
    }
    this.connectionGateGeneration++;
    this.connectionGatePending = false;
    this.stop();
    return Promise.resolve();
  }

  // 档案选择原子持久化；多账号 Extension 通过文档版本只启停差集。
  async setSelectedProfileIds(ids: string[], closeExit: boolean = false): Promise<void> {
    ids = ids.slice();
    const generation: number = ++this.selectionGateGeneration;
    const owner: number = this.lifetime;
    // 连接中改选前先核对目标配置，避免用过期选项重建连接。
    if ((this.state?.tailscale.connectionEnabled && ids.length > 1 && !await this.ensureConnectionAllowed(ids)) ||
      owner !== this.lifetime ||
      generation !== this.selectionGateGeneration) { return; }
    if (this.context === undefined || this.state === undefined || this.state.protocolSwitchBusy) { return; }
    const state: AppState = this.state;
    if (state.tailscale.connectionEnabled && !state.tailscale.multiSessionActive) {
      throw new Error('请先断开当前单账号连接');
    }
    if (state.tailscale.selectedExitProfileId.length > 0 &&
      !ids.includes(state.tailscale.selectedExitProfileId) && !closeExit) {
      // 出口确认必须由首页先完成，控制器不允许绕过确认隐式撤销出口。
      throw new Error('请先关闭该 tailnet 的出口节点');
    }
    if (!TailnetProfileStore.setSelectedProfiles(this.context.filesDir, ids, closeExit)) {
      throw new Error('选择保存失败，请重试');
    }
    if (closeExit) {
      state.tailscale.selectedExitProfileId = '';
      state.tailscale.selectedExitNodeAddress = '';
    }
    this.refreshProfileList();
    ++this.selectionRevision;
    this.reconcileSelectionConnection();
    if (ids.length > 0 && state.tailscale.connectionEnabled && state.tailscale.multiSessionActive) {
      await TailnetProfileStore.flush(this.context.filesDir);
      if (owner !== this.lifetime || generation !== this.selectionGateGeneration || !state.tailscale.connectionEnabled) {
        return;
      }
      try {
        commonEventManager.publish(TailnetProfileStore.SELECTION_CHANGED, { bundleName: BUNDLE_NAME }, () => {});
      } catch (_) {
        // Extension 仍会定期读取最后一次已提交的账号选择。
      }
    }
  }

  // 运行中由 Extension 增量启停账号；取消最后一项会清除整体连接意图。
  private reconcileSelectionConnection(): void {
    const state: AppState | undefined = this.state;
    if (state === undefined || this.context === undefined) { return; }
    const tailscale: TailscaleState = state.tailscale;
    // 旧单账号路径没有账号行，运行期改选保持既有拒绝语义。
    if (tailscale.sessions.length === 0) { return; }
    // 授权流程独占 Native 控制面，期间的勾选变化不能擅自启动连接。
    if (this.profileAuthorizationBusy) { return; }
    const busy: boolean = state.connectionBusy;
    const selected: boolean = tailscale.sessions
      .some((session: TailnetSessionState): boolean => session.selected);
    const runnable: boolean = TailnetSessionPolicy.hasRunnableSelection(tailscale.sessions, Date.now());
    const active: boolean = tailscale.connectionEnabled || tailscale.connectionPhase === 'connected' ||
      tailscale.connectionPhase === 'connecting';
    hilog.info(DOMAIN, TAG, 'TAILNET_SELECTION RECONCILE|selected=%{public}s|runnable=%{public}s|' +
      'active=%{public}s|busy=%{public}s|desired=%{public}s|phase=%{public}s',
      String(selected), String(runnable), String(active), String(busy),
      String(this.connectionDesired), tailscale.connectionPhase);
    if (!selected) {
      if (this.connectionDesired || this.connectionGatePending || (active && !busy)) {
        this.setConnectionEnabled(false);
      }
      return;
    }
    if (runnable) {
      // 只有用户此前打开过连接开关才自动恢复；勾选本身不等于连接意愿。
      if (this.connectionDesired && !active && !busy) { this.start(); }
      return;
    }
    // 仍有勾选但没有任何可运行账号（例如只剩授权到期的账号）：
    // 自动关闭连接后，后续勾选只更新账号选择，不代表用户重新请求连接。
    // 清除旧连接意图必须早于 stop()，避免异步收尾按旧意图自动恢复。
    this.connectionDesired = false;
    if (active && !busy) { this.stop(); }
  }

  // 陈旧连接兜底：开关仍为已连接但所选账号既不在线也不在连接中，
  // 说明差集或 Extension 已失效；仍有可运行账号时整体重连，否则如实断开。
  // 断开收尾后会再次按当前勾选对齐，因此这里只需要发起一次断开。
  private restartStaleSelectionConnection(): void {
    if (this.state === undefined || this.context === undefined) { return; }
    if (this.staleRestartRevision === this.selectionRevision) { return; }
    this.staleRestartRevision = this.selectionRevision;
    this.connectionDesired = true;
    this.lastSelectionReconnectAt = Date.now();
    OperationLog.info('Tailscale stale selection connection; overall reconnect requested');
    this.stop();
  }

  // 断开收尾后按“当前勾选”重新对齐：收尾期间用户可能已重新勾选可用账号，
  // 此时必须自动恢复连接，而不是等待用户手动关开总开关。
  // 关键点：stop() 会提前把 connectionEnabled 置 false，因此不能用它判断
  // 用户是否还想连接，必须依赖独立的 connectionDesired 意图标记。
  private resumeSelectionAfterStop(): void {
    const state: AppState | undefined = this.state;
    if (state === undefined || this.context === undefined) { return; }
    hilog.info(DOMAIN, TAG, 'TAILNET_SELECTION RESUME|desired=%{public}s|busy=%{public}s|phase=%{public}s',
      String(this.connectionDesired), String(state.connectionBusy), state.tailscale.connectionPhase);
    // 只有用户此前打开过连接开关才自动恢复；勾选本身不构成连接意愿。
    if (!this.connectionDesired || state.connectionBusy ||
        state.tailscale.connectionPhase === 'error') { return; }
    const tailscale: TailscaleState = state.tailscale;
    const hasSelected: boolean = tailscale.sessions
      .some((session: TailnetSessionState): boolean => session.selected);
    if (!hasSelected) { return; }
    if (!TailnetSessionPolicy.hasRunnableSelection(tailscale.sessions, Date.now())) { return; }
    this.start();
  }

  // 产品心跳兜底：仅当界面仍自称“已连接”，且连续多次没有任何已选账号
  // 在线/连接中时，才判定为陈旧连接，避免启动期差集发布的空窗误触发重连。
  private syncConnectionIntent(): void {
    const state: AppState | undefined = this.state;
    if (state === undefined) { return; }
    const tailscale: TailscaleState = state.tailscale;
    if (tailscale.connectionPhase !== 'connected' || !tailscale.multiSessionActive ||
        !tailscale.connectionEnabled || state.connectionBusy || this.profileAuthorizationBusy) {
      this.staleConnectionPolls = 0;
      // 收尾结束后按当前勾选补一次对齐，覆盖改选发生在忙碌期而错过触达的情况；
      // 但必须尊重用户是否打开过连接开关，不能因勾选而擅自连接。
      if (!state.connectionBusy && this.connectionDesired &&
          tailscale.connectionPhase !== 'error' &&
          TailnetSessionPolicy.hasRunnableSelection(tailscale.sessions, Date.now())) {
        this.start();
      }
      return;
    }
    const selected: TailnetSessionState[] = tailscale.sessions
      .filter((session: TailnetSessionState): boolean => session.selected);
    if (selected.length === 0) { this.staleConnectionPolls = 0; return; }
    if (selected.some((session: TailnetSessionState): boolean =>
      session.phase === 'connected' || session.phase === 'connecting')) {
      this.staleConnectionPolls = 0;
      return;
    }
    // 明确的逐账号失败由 Extension 退避重试，不能被陈旧连接兜底提前整体重启。
    if (selected.some((session: TailnetSessionState): boolean => session.phase === 'error')) {
      this.staleConnectionPolls = 0;
      return;
    }
    if (Date.now() - this.lastSelectionReconnectAt < SELECTION_RECONNECT_MIN_INTERVAL_MS) { return; }
    this.staleConnectionPolls++;
    if (this.staleConnectionPolls < STALE_CONNECTION_POLLS) { return; }
    this.staleConnectionPolls = 0;
    this.restartStaleSelectionConnection();
  }

  cancelAddProfileAuthorization(): void {
    this.addRequestGeneration++;
    this.addRequestPending = false;
    this.authorizationSessions.forEach((session: ProfileAuthorizationSession): void => {
      if (session.isNewProfile) { this.cancelAuthorizationSession(session); }
    });
  }

  // 新增只创建内存中的待授权记录，成功取得账号 ID 后才提交到列表。
  async addProfileWithAuthorization(key: string, useWeb: boolean): Promise<void> {
    if (this.context === undefined || this.state === undefined) { throw new Error('Controller is detached'); }
    if (this.addRequestPending) {
      if (!useWeb) { throw new Error('已有授权正在进行，请稍后重试'); }
      return;
    }
    const request: number = ++this.addRequestGeneration;
    const owner: number = this.lifetime;
    this.addRequestPending = true;
    try {
      const canAdd: boolean = await this.ensureCanAddProfile();
      if (request !== this.addRequestGeneration ||
        owner !== this.lifetime || this.context === undefined || this.state === undefined) { return; }
      if (!canAdd) {
        if (!useWeb) { throw new Error('无法添加账号，请重试'); }
        return;
      }
      const id: string = `tailnet-${Date.now()}-${request}`;
      const profile: TailnetProfileRecord = { profileId: id, displayName: id, recovery: {
        version: 1, desired: false, stateDir: `${this.context.filesDir}/tailnet-states/${id}`,
        hostname: this.state.tailscale.deviceName, controlUrl: 'https://controlplane.tailscale.com', ips: '', routes: '',
        exitNodeAddress: '', resultFile: `tailnet-result-${id}.txt`, recoveryGeneration: 1, updatedAt: Date.now()
      } };
      const saved: boolean = await this.authorizeProfileWithKey(id, key, profile, useWeb);
      if (!saved && !useWeb && request === this.addRequestGeneration && owner === this.lifetime) {
        throw new Error('无法添加账号，请重试');
      }
    } finally {
      if (request === this.addRequestGeneration) { this.addRequestPending = false; }
    }
  }

  // 弹窗期间候选可能变化，提交前再次校验，不能把旧决策套到新冲突。
  chooseRoute(choice: TailnetRouteChoice): void {
    if (this.context === undefined || this.state === undefined) { return; }
    const current: TailnetRouteChoice | undefined = TailnetSessionPolicy.conflicts(this.state.tailscale.sessions)
      .find((item: TailnetRouteChoice): boolean => item.prefix === choice.prefix &&
        item.candidates.join(',') === choice.candidates.join(','));
    if (current === undefined || (choice.owner !== '' && !current.candidates.includes(choice.owner))) {
      throw new Error('候选 tailnet 已变化，请重新选择');
    }
    TailnetRouteChoiceStore.save(this.context.filesDir, choice);
    this.refreshProfileList();
  }

  // 只接受所选账号公开的出口候选；离线候选允许保留，运行态负责暂停公网。
  selectExit(profileId: string, address: string): void {
    if (this.context === undefined || this.state === undefined) { return; }
    const session: TailnetSessionState | undefined = this.state.tailscale.sessions
      .find((item: TailnetSessionState): boolean => item.profileId === profileId && item.selected);
    if (profileId !== '' && (session === undefined || !session.peers.some((peer: TailnetPeerState): boolean =>
      peer.ip === address && peer.exitNodeOption))) { throw new Error('出口节点不可用'); }
    TailnetExitStore.save(this.context.filesDir, profileId, address);
    this.state.tailscale.selectedExitProfileId = profileId;
    this.state.tailscale.selectedExitNodeAddress = address;
    this.refreshProfileList();
  }

  // 删除入口禁止删除在线或仍勾选的账号，避免绕过出口与断开确认。
  removeProfile(profileId: string): void {
    if (this.context === undefined || this.state === undefined) { throw new Error('Controller is detached'); }
    const session: TailnetSessionState | undefined = this.state.tailscale.sessions
      .find((item: TailnetSessionState): boolean => item.profileId === profileId);
    if (session === undefined || session.phase === 'connected' || session.phase === 'connecting') {
      throw new Error('请先断开并取消勾选该 tailnet');
    }
    if (!TailnetProfileStore.removeProfile(this.context.filesDir, profileId)) { throw new Error('删除失败'); }
    this.refreshProfileList();
  }

  // 管理勾选独立于连接选择，批量删除仅允许非活动账号。
  removeProfiles(ids: string[]): void {
    if (this.context === undefined || this.state === undefined || ids.some((id: string): boolean =>
      this.state?.tailscale.sessions.some((session: TailnetSessionState): boolean => session.profileId === id &&
        (session.phase === 'connected' || session.phase === 'connecting')) ?? true)) {
      throw new Error('请先断开并取消勾选需要删除的 tailnet');
    }
    if (!TailnetProfileStore.removeProfiles(this.context.filesDir, ids)) { throw new Error('删除失败'); }
    this.refreshProfileList();
  }

  // 网页登录入口：保留原公开 API，Index 无需感知协调器。
  startWebLogin(): void {
    if (this.profileAuthorizationBusy) { return; }
    // 首页首次登录同样走档案授权边界，不能绕过新增额度检查。
    void this.authorizeFromHome('', true).catch((error: Error): void =>
      AppErrorReporter.report('网页授权失败，请检查网络后重试', error, '授权失败', false));
  }

  // 授权码登录入口：保留原公开 API，Index 无需感知协调器。
  startWithAuthKey(authKey: string): void {
    if (this.profileAuthorizationBusy) { return; }
    void this.authorizeFromHome(authKey, false).catch((error: Error): void =>
      AppErrorReporter.report('授权码验证失败，请检查授权码或网络后重试', error, '授权失败', false));
  }

  // 首页首登保持授权成功后选中并连接；设置页新增仍只保存、不改变现有连接。
  private async authorizeFromHome(key: string, useWeb: boolean): Promise<void> {
    const context: common.UIAbilityContext | undefined = this.context;
    const owner: number = this.lifetime;
    if (context === undefined || this.addRequestPending) { return; }
    await TailnetProfileStore.refresh(context.filesDir);
    if (owner !== this.lifetime || this.context !== context || this.addRequestPending) { return; }
    const first: boolean = (TailnetProfileStore.loadDocument(context.filesDir)?.profiles.length ?? 0) === 0;
    const request: number = this.addRequestGeneration + 1;
    await this.addProfileWithAuthorization(key, useWeb);
    if (!first || request !== this.addRequestGeneration || owner !== this.lifetime || this.context !== context) { return; }
    const profiles: TailnetProfileRecord[] = TailnetProfileStore.loadDocument(context.filesDir)?.profiles ?? [];
    if (profiles.length !== 1) { return; }
    await this.setSelectedProfileIds([profiles[0].profileId]);
    if (request === this.addRequestGeneration && owner === this.lifetime && this.context === context) {
      this.setConnectionEnabled(true);
    }
  }

  logout(): void {
    const context: common.UIAbilityContext | undefined = this.context;
    const state: AppState | undefined = this.state;
    if (context === undefined || state === undefined || state.connectionBusy || this.logoutInProgress ||
        !state.tailscale.authenticated) {
      return;
    }
    this.logoutInProgress = true;
    OperationLog.info('Tailscale logout requested');
    state.connectionBusy = true;
    state.tailscale.connectionError = '';
    state.tailscale.connectionErrorDetail = '';
    if (state.tailscale.connectionPhase === 'connected') {
      try {
        TailnetRecoveryStore.requestLogout(context.filesDir);
        this.startProductPolling();
      } catch (error) {
        this.logoutInProgress = false;
        this.fail(this.errorMessage(error), error);
      }
      return;
    }
    this.loginNetwork.start().then((): Promise<TailnetStatus> => nativeBridge.tailnetStart(
      `${context.filesDir}/tsnet-state`, state.tailscale.deviceName, '', state.tailscale.controlUrl, false, 20000))
      .then((status: TailnetStatus): Promise<boolean> => {
        if (!status.running) {
          throw new Error('Tailnet node is not authenticated');
        }
        return nativeBridge.tailnetLogout();
      }).then((): void => {
        this.finishLogout();
      }).catch((error: Error): void => {
        this.logoutInProgress = false;
        this.loginNetwork.stop();
        this.fail(error.message, error);
      });
  }

  // 目标账号当前是否可测：与页面按钮共用 TailscaleState.canTestPeer，避免两处判断漂移。
  canPing(address: string, profileId: string = ''): boolean {
    const state: AppState | undefined = this.state;
    if (state === undefined) { return false; }
    return state.tailscale.canTestPeer(profileId, address);
  }

  // 账号连接态判定：单账号看默认通道，多账号看所选档案自身。
  private pingTargetConnected(state: AppState, profileId: string): boolean {
    return state.tailscale.testProfileConnected(profileId);
  }

  // 节点连接测试入口：返回新会话身份，空字符串表示未启动。
  // 一次点击开启 10 轮串行探测；普通单轮失败也会结算并继续。
  ping(address: string, profileId: string = ''): string {
    const context: common.UIAbilityContext | undefined = this.context;
    const state: AppState | undefined = this.state;
    if (context === undefined || state === undefined || !this.canPing(address, profileId)) { return ''; }
    try {
      this.activePingSessionId = util.generateRandomUUID(false);
      this.activePingProfileId = profileId;
      this.activePingAddress = address;
      this.pingPollAttempts = 0;
      this.pingRoundsDone = 0;
      state.tailscale.startPeerTest(profileId, address, PING_ROUND_TOTAL);
      this.requestPingRound();
      this.startProductPolling();
    } catch (error) {
      // 发布失败（含写入异常）立即结束本次会话，不留下空进度卡片。
      const detail: string = this.errorMessage(error);
      if (this.activePingSessionId.length > 0) {
        state.tailscale.finishPeerTest(true, false, detail);
        this.withdrawPing();
      }
      OperationLog.warn(`Tailscale connection test request failed: ${detail}`);
      this.finishPing();
      return '';
    }
    return this.activePingSessionId;
  }

  // 用户关闭弹窗或离开页面：停止推进后续轮次，并通知 Extension 丢弃未领取请求。
  cancelPing(sessionId: string): void {
    if (sessionId.length === 0 || sessionId !== this.activePingSessionId) { return; }
    this.withdrawPing();
    this.state?.tailscale.finishPeerTest(false, true);
    this.finishPing();
  }

  // 失败终态同样撤回未领取请求；保留失败文案，且必须在清零会话号前调用。
  private withdrawPing(): void {
    const context: common.UIAbilityContext | undefined = this.context;
    // 取消标记按会话号写入，Extension 只丢弃同会话的请求与迟到结果。
    const sessionId: string = this.activePingSessionId;
    if (context !== undefined && sessionId.length > 0) {
      try {
        TailnetRecoveryStore.cancelPing(context.filesDir, sessionId);
      } catch (error) {
        OperationLog.warn(`Tailscale connection test cancel failed: ${this.errorMessage(error)}`);
      }
    }
  }

  // 逐轮发布探测请求；由会话身份和轮次共同关联响应。
  private requestPingRound(): void {
    const context: common.UIAbilityContext | undefined = this.context;
    if (context === undefined) { return; }
    TailnetRecoveryStore.requestPing(context.filesDir, {
      address: this.activePingAddress,
      profileId: this.activePingProfileId,
      session: this.activePingSessionId,
      round: this.pingRoundsDone + 1
    });
  }

  // 首页应用已保存的网络参数；先等旧 Extension 完全停止，再按当前通道集合启动。
  applyNetworkPreferences(): void {
    void this.reconnectActiveScope('network-preferences');
  }

  reconnectActiveScope(launchSource: string = 'scope-reconnect'): Promise<void> {
    const context: common.UIAbilityContext | undefined = this.context;
    const state: AppState | undefined = this.state;
    if (context === undefined || state === undefined || state.connectionBusy || state.protocolSwitchBusy ||
        !state.tailscale.connectionEnabled || state.tailscale.connectionPhase !== 'connected') {
      return Promise.resolve();
    }
    const multiSession: boolean = state.tailscale.multiSessionActive;
    const recovery: TailnetRecoveryConfig | undefined = multiSession ? undefined : TailnetRecoveryStore.load(context.filesDir);
    if (!multiSession && recovery?.desired !== true) {
      return Promise.resolve();
    }
    state.tailscale.connectionPhase = 'connecting';
    state.connectionBusy = true;
    this.trace.begin();
    this.connectionStartedAt = Date.now();
    const generation: number = ++this.startGeneration;
    this.armConnectionDeadline(generation);
    this.stopVpnPolling();
    this.stopProductPolling();
    this.vpnCleanup = this.vpnCleanup.then((): Promise<void> => this.stopFailedExtension())
      .then((): Promise<void> => new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, 500);
    }));
    return this.vpnCleanup.then((): void => {
      if (generation !== this.startGeneration || this.context !== context) { return; }
      this.vpnExtensionRequested = false;
      const routes: string = state.tailscale.acceptSubnetRoutes ? recovery?.knownRoutes ?? recovery?.routes ?? '' : '';
      this.startVpn(recovery?.ips ?? '', routes, launchSource);
    }).catch((error: Error): void => {
      if (generation === this.startGeneration) { this.fail(error.message, error); }
    });
  }

  async refresh(): Promise<void> {
    if (this.state === undefined || this.state.tailscale.connectionPhase === 'error' ||
        this.state.connectionBusy || this.vpnStartInProgress ||
        this.authorization.isPreparingWebLogin() ||
        this.authorization.mode() === 'none' && !this.state.tailscale.authenticated) {
      return;
    }
    const generation: number = this.startGeneration;
    try {
      const status: TailnetStatus = await nativeBridge.tailnetStatus();
      if (generation !== this.startGeneration || this.state === undefined || this.state.connectionBusy) { return; }
      if (status.started || status.running || status.needsLogin) {
        this.authorization.applyStatus(status);
      }
    } catch (_) {
    }
  }

  // 以最新数据库投影查询额度，不能用 UI 列表计数放行并发新增。
  private async ensureCanAddProfile(): Promise<boolean> {
    const context: common.UIAbilityContext | undefined = this.context;
    const owner: number = this.lifetime;
    if (context === undefined) { return false; }
    await TailnetProfileStore.refresh(context.filesDir);
    if (owner !== this.lifetime || this.context !== context) { return false; }
    return TailnetProfileStore.loadDocument(context.filesDir) !== undefined;
  }

  // 连接及运行中改选请求均检查实际勾选集合。
  async ensureConnectionAllowed(ids?: string[]): Promise<boolean> {
    ids = ids?.slice();
    const context: common.UIAbilityContext | undefined = this.context;
    const owner: number = this.lifetime;
    if (context === undefined) { return false; }
    await TailnetProfileStore.refresh(context.filesDir);
    if (owner !== this.lifetime || this.context !== context) { return false; }
    const profiles: TailnetProfileRecord[] = TailnetProfileStore.loadDocument(context.filesDir)?.profiles ?? [];
    const allIds: string[] = profiles.map((profile: TailnetProfileRecord): string => profile.profileId);
    const selectedIds: string[] = (ids ?? TailnetProfileStore.loadDocument(context.filesDir)?.selectedProfileIds ?? []).slice();
    const allowed: boolean = VpnChannelPolicy.allowsConnection(allIds, selectedIds);
    if (!allowed || owner !== this.lifetime || this.context !== context) { return false; }
    await TailnetProfileStore.refresh(context.filesDir);
    if (owner !== this.lifetime || this.context !== context) { return false; }
    const current: TailnetProfileDocument | undefined = TailnetProfileStore.loadDocument(context.filesDir);
    const currentIds: string[] = current?.profiles.map((profile: TailnetProfileRecord): string => profile.profileId) ?? [];
    const currentSelected: string[] = ids ?? current?.selectedProfileIds ?? [];
    return allIds.join(',') === currentIds.join(',') && selectedIds.join(',') === currentSelected.join(',') ?
      true : this.ensureConnectionAllowed(ids);
  }

  // 桌面卡片和主窗口共用启动及配置校验。
  startFromDesktop(rejected: () => void, isCurrent: () => boolean): void { this.start(rejected, isCurrent); }

  // 自动重连和手动连接都先校验有效选择；取消后清除恢复意图。
  private start(rejected?: () => void, isCurrent?: () => boolean): Promise<void> {
    if (this.connectionGatePending || this.state?.tailscale.connectionEnabled) { rejected?.(); return Promise.resolve(); }
    const generation: number = ++this.connectionGateGeneration;
    this.connectionGatePending = true;
    return this.ensureConnectionAllowed().then((allowed: boolean): Promise<void> => {
      if (generation !== this.connectionGateGeneration || isCurrent?.() === false) { return Promise.resolve(); }
      if (allowed) { return this.startSelected(rejected, isCurrent); }
      this.connectionDesired = false;
      rejected?.();
      return Promise.resolve();
    }).catch((error: Error): void => {
      if (generation === this.connectionGateGeneration && isCurrent?.() !== false) {
        this.connectionDesired = false;
        rejected?.();
        AppErrorReporter.report('操作失败', error, '操作失败', false);
      }
    }).finally((): void => {
      if (generation === this.connectionGateGeneration) { this.connectionGatePending = false; }
    });
  }

  private startSelected(rejected?: () => void, isCurrent?: () => boolean): Promise<void> {
    const generation: number = this.startGeneration;
    const context: common.UIAbilityContext | undefined = this.context;
    // 人工权限确认属于连接前置条件；取消或离页后不能用迟到授权恢复连接。
    if (context === undefined || this.state === undefined || this.state.connectionBusy ||
      this.state.tailscale.connectionEnabled || this.profileAuthorizationBusy) { rejected?.(); return Promise.resolve(); }
    return VpnAuthorization.ensure().then((): void => {
      if (generation === this.startGeneration && this.context === context && isCurrent?.() !== false) {
        this.startAuthorized();
        if (!this.state?.tailscale.connectionEnabled) { rejected?.(); }
      }
    }).catch((error: Error): void => {
      if (generation !== this.startGeneration || this.context !== context || isCurrent?.() === false) { return; }
      this.connectionDesired = false;
      rejected?.();
      AppErrorReporter.report('操作失败', error, '操作失败', false);
    });
  }

  // 系统权限获准后才建立连接状态、准备控制面并启动连接预算。
  private startAuthorized(): void {
    if (this.profileAuthorizationBusy) { return; }
    const context: common.UIAbilityContext | undefined = this.context;
    const state: AppState | undefined = this.state;
    if (context === undefined || state === undefined || state.connectionBusy) { return; }
    const storedAuthorizationFailure: string = TailnetSessionPolicy.authorizationFailureSummary(
      state.tailscale.sessions, false);
    if (storedAuthorizationFailure.length > 0) {
      this.fail(storedAuthorizationFailure,
        TailnetSessionPolicy.authorizationFailureDetails(state.tailscale.sessions), true);
      return;
    }
    if (!state.tailscale.canConnect()) {
      const selected: TailnetSessionState | undefined = state.tailscale.sessions.find(
        (session: TailnetSessionState): boolean => session.selected);
      if (selected !== undefined) { this.fail('所选账号需要重新授权'); }
      return;
    }
    state.tailscale.multiSessionActive = state.tailscale.sessions.length > 0;
    state.tailscale.connectionEnabled = true;
    this.connectionDesired = true;
    state.connectionBusy = true;
    state.tailscale.connectionPhase = 'connecting';
    state.tailscale.connectionError = '';
    state.tailscale.connectionErrorDetail = '';
    this.connectionStartedAt = Date.now();
    OperationLog.info('Tailscale connection requested');
    this.trace.begin();
    this.tracedPeerCount = -1;
    this.lastPeerTrace = 0;
    this.lastLoggedDnsAvailable = undefined;
    OperationLog.info(`Tailscale control server type: ${state.tailscale.controlUrl === OFFICIAL_CONTROL_URL ?
      'official' : 'custom'}`);
    OperationLog.info(`Tailscale DNS mode: ${state.tailscale.useTailnetDns ? 'Tailnet' : 'system'}`);
    const generation: number = ++this.startGeneration;
    this.armConnectionDeadline(generation);
    const recovery: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.load(context.filesDir);
    // 上次清理失败时允许本次重试清理，仍不能把清理失败当成已停止。
    this.vpnCleanup = this.vpnCleanup.catch((): Promise<void> => {
      if (generation !== this.startGeneration) { return Promise.reject(new Error('Connection request superseded')); }
      return this.stopFailedExtension();
    });
    // 多账号直接由 Extension 恢复各自 stateDir，不启动旧单账号控制面。
    if (state.tailscale.sessions.length > 0) {
      state.tailscale.multiSessionActive = true;
      this.startVpn('', '', 'multi-profile');
      return;
    }
    try {
      TailnetRecoveryStore.markStartRequested(context.filesDir);
    } catch (error) {
      this.fail(this.errorMessage(error), error);
      return;
    }
    if (state.tailscale.authenticated && recovery !== undefined &&
        recovery.controlUrl === state.tailscale.controlUrl && this.hasReusableAddresses(recovery.ips)) {
      this.fastReconnectGeneration = generation;
      state.tailscale.routes = recovery.routes;
      state.tailscale.currentIp = this.firstIPv4(recovery.ips);
      hilog.info(DOMAIN, TAG, 'TAILNET_CONNECT START|path=fast-reconnect');
      OperationLog.info('Tailscale connection path: fast reconnect');
      this.trace.mark('fast-reconnect');
      this.startVpn(recovery.ips, state.tailscale.acceptSubnetRoutes ? recovery.routes : '', 'fast-reconnect');
      return;
    }
    this.startControlPlane(generation);
  }

  private startControlPlane(generation: number): void {
    const context: common.UIAbilityContext | undefined = this.context;
    const state: AppState | undefined = this.state;
    if (context === undefined || state === undefined || generation !== this.startGeneration) {
      return;
    }
    hilog.info(DOMAIN, TAG, 'TAILNET_CONNECT START|path=control-plane');
    OperationLog.info('Tailscale connection path: control plane');
    this.trace.mark('control-plane-begin');
    if (this.authorization.mode() === 'web') {
      // tailnetStart 可能仍悬着而控制面已产出认证链接；立即轮询让浏览器
      // 尽早打开，而不是等待启动超时。
      state.connectionBusy = false;
      state.tailscale.connectionPhase = 'disconnected';
      this.startStatusPolling();
    }
    const prepared: Promise<TailnetStatus> | undefined =
      this.authorization.preparedStartIfFresh(state.tailscale.controlUrl, state.tailscale.deviceName);
    const previousPreparation: Promise<TailnetStatus> | undefined = this.authorization.preparedStart();
    if (prepared === undefined) {
      this.authorization.invalidatePreparedStart();
    }
    Promise.all([this.authorization.cleanupBarrier(), this.vpnCleanup, this.nativeStopPending.catch((): boolean => false)])
      .then(async (): Promise<TailnetStatus> => {
      if (generation !== this.startGeneration) {
        throw new Error('Connection request superseded');
      }
      if (prepared !== undefined) {
        await (prepared as Promise<TailnetStatus>);
        if (generation !== this.startGeneration) {
          throw new Error('Connection request superseded');
        }
        const status = await nativeBridge.tailnetStatus();
        if (generation !== this.startGeneration) { throw new Error('Connection request superseded'); }
        if (status.started) {
          return status;
        }
        this.authorization.invalidatePreparedStart();
      }
      if (previousPreparation !== undefined) {
        await (previousPreparation as Promise<TailnetStatus>);
      }
      if (generation !== this.startGeneration) {
        throw new Error('Connection request superseded');
      }
      this.trace.mark('login-network-begin');
      await this.loginNetwork.start();
      this.trace.mark('login-network-end');
      if (generation !== this.startGeneration) {
        throw new Error('Connection request superseded');
      }
      const authKey: string = state.tailscale.authKey;
      this.trace.mark('login-native-begin');
      const startPromise: Promise<TailnetStatus> = nativeBridge.tailnetStart(
        `${context.filesDir}/tsnet-state`, state.tailscale.deviceName, authKey, state.tailscale.controlUrl, false, 20000,
        this.trace.getId());
      state.tailscale.authKey = '';
      if (this.authorization.mode() === 'web') {
        this.authorization.capturePreparedStart(startPromise, state.tailscale.controlUrl, state.tailscale.deviceName);
      }
      return startPromise;
    }).then((status: TailnetStatus): void => {
      this.trace.mark('login-native-end', status.running ? 1 : 0);
      if (generation === this.startGeneration) {
        state.connectionBusy = false;
        this.authorization.applyStatus(status, true);
      }
    }).catch((error: Error): void => {
      if (generation === this.startGeneration) {
        this.authorization.failAuthorizationAttempt(error.message, error);
      }
    });
  }







  private startVpn(ips: string, routes: string, launchSource: string = 'ui-request'): void {
    OperationLog.info(`Tailscale address availability: IPv4=${this.firstIPv4(ips).length > 0}, ` +
      `IPv6=${ips.split(',').some((value: string): boolean => value.trim().includes(':'))}`);
    this.expectedProductTraceId = this.trace.getId();
    const context: common.UIAbilityContext | undefined = this.context;
    const state: AppState | undefined = this.state;
    if (context === undefined || state === undefined || this.vpnStartInProgress) {
      return;
    }
    this.vpnStartInProgress = true;
    const generation: number = this.startGeneration;
    if (!this.operationDeadline.isActive()) { this.armConnectionDeadline(generation); }
    state.connectionBusy = true;
    state.tailscale.connectionPhase = 'connecting';
    try {
      if (!state.tailscale.multiSessionActive) { this.persistPendingVpnConfig(ips, routes); }
    } catch (error) {
      this.vpnStartInProgress = false;
      this.fail(this.errorMessage(error), error);
      return;
    }
    this.removeVpnResult();
    this.trace.mark('ui-core-stop-begin');
    this.vpnCleanup.then((): Promise<boolean> => {
      if (generation !== this.startGeneration || this.context !== context) { return Promise.resolve(false); }
      return this.stopCore(generation);
    }).then((): Promise<void> => {
      if (generation !== this.startGeneration || this.context !== context) {
        return Promise.resolve();
      }
      this.trace.mark('ui-core-stop-end');
      this.loginNetwork.stop();
      this.trace.mark('extension-request');
      this.vpnExtensionRequested = true;
      return vpnExtension.startVpnExtensionAbility(this.getVpnWant(ips, routes, launchSource));
    }).then((): void => {
      if (generation !== this.startGeneration || this.context !== context) { return; }
      this.trace.mark('extension-request-return');
      this.pollVpnResult();
    }).catch((error: Error): void => {
      if (generation === this.startGeneration) { this.fail(error.message, error); }
    }).finally((): void => {
      if (generation !== this.startGeneration || this.context !== context) { return; }
      this.vpnStartInProgress = false;
      if (this.state !== undefined && this.vpnPollTimer < 0 && !this.vpnExtensionRequested) {
        this.state.connectionBusy = false;
      }
    });
  }

  private persistPendingVpnConfig(ips: string, routes: string): void {
    const context: common.UIAbilityContext = this.context!;
    const state: AppState = this.state!;
    const previous: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.load(context.filesDir);
    const config: TailnetRecoveryConfig = {
      version: 1,
      desired: true,
      stateDir: `${context.filesDir}/tsnet-state`,
      hostname: state.tailscale.deviceName,
      controlUrl: state.tailscale.controlUrl,
      ips: ips,
      routes: routes,
      knownRoutes: routes.length > 0 ? routes : previous?.knownRoutes ?? previous?.routes ?? '',
      exitNodeAddress: state.tailscale.selectedExitNodeAddress,
      resultFile: VPN_RESULT_FILE,
      pendingConnectionTraceId: this.trace.getId(),
      acceptSubnetRoutes: state.tailscale.acceptSubnetRoutes,
      useTailnetDns: state.tailscale.useTailnetDns,
      allowLocalLanAccess: state.tailscale.allowLocalLanAccess,
      recoveryGeneration: previous?.recoveryGeneration ?? 1,
      updatedAt: Date.now()
    };
    TailnetRecoveryStore.save(context.filesDir, config);
  }

  private pollVpnResult(): void {
    if (this.context === undefined || this.vpnPollTimer >= 0) {
      return;
    }
    this.vpnPollAttempts = 0;
    const generationAtPoll: number = this.startGeneration;
    const traceAtPoll: string = this.trace.getId();
    this.vpnPollTimer = setInterval((): void => {
      if (generationAtPoll !== this.startGeneration || this.context === undefined || traceAtPoll !== this.trace.getId()) { return; }
      if (this.state?.tailscale.multiSessionActive) {
        this.refreshProfileList();
        const authorizationFailure: string = TailnetSessionPolicy.authorizationFailureSummary(
          this.state.tailscale.sessions, true);
        if (authorizationFailure.length > 0) {
          this.stopVpnPolling();
          this.fail(authorizationFailure,
            TailnetSessionPolicy.authorizationFailureDetails(this.state.tailscale.sessions), true);
          return;
        }
      }
      this.vpnPollAttempts++;
      if (this.vpnPollAttempts === 1 || this.vpnPollAttempts % 10 === 0) {
        this.trace.mark('vpn-result-wait', this.vpnPollAttempts);
      }
      try {
        const result: string = fileIo.readTextSync(this.vpnResultPath());
        // Old asynchronous writers must never complete a newer attempt.
        if (!result.endsWith(`|trace=${this.trace.getId()}`)) {
          if (this.vpnPollAttempts === 1 || this.vpnPollAttempts % 10 === 0) {
            const received: string = /\|trace=([0-9-]{1,40})$/.exec(result)?.[1] ?? 'missing';
            hilog.warn(DOMAIN, TAG, 'CONNECT_RESULT_REJECT expected=%{public}s|actual=%{public}s',
              this.trace.getId(), received);
          }
          throw new Error('stale-vpn-result');
        }
        if (result.startsWith('PASS|')) {
          if (this.readyFinalizationInProgress) { return; }
          this.readyFinalizationInProgress = true;
          this.trace.mark('vpn-result-ready', this.vpnPollAttempts);
          const usedFastPath: boolean = this.fastReconnectGeneration > 0;
          this.fastReconnectGeneration = 0;
          const recovery: TailnetRecoveryConfig | undefined =
            TailnetRecoveryStore.load(this.context!.filesDir);
          this.stopVpnPolling();
          const generation: number = this.startGeneration;
          this.httpConnectionInvalidator.invalidateAfterVpnTransition().then((): void => {
            if (generation !== this.startGeneration || this.state === undefined) { return; }
            this.operationDeadline.cancel();
            this.state.tailscale.connectionEnabled = true;
            this.state.connectionBusy = false;
            this.state.tailscale.connectionPhase = 'connected';
            this.retryAttempt = 0;
            this.state.tailscale.connectionError = '';
            this.state.tailscale.connectionErrorDetail = '';
            if (recovery !== undefined) {
              this.state.tailscale.currentIp = this.firstIPv4(recovery.ips);
              this.state.tailscale.routes = recovery.routes;
            }
            this.refreshProductState();
            this.startProductPolling();
            OperationLog.info('Tailscale connected');
            hilog.info(DOMAIN, TAG, 'TAILNET_CONNECT READY|path=%{public}s|elapsedMs=%{public}d',
              usedFastPath ? 'fast-reconnect' : 'control-plane',
              Math.max(0, Date.now() - this.connectionStartedAt));
          }).finally((): void => {
            this.readyFinalizationInProgress = false;
          });
          return;
        }
        if (result.startsWith('FAIL|')) {
          this.stopVpnPolling();
          if (this.fallbackFromFastReconnect()) {
            return;
          }
          // Extension 的失败记录已脱敏，保留原始多行异常而不是只展示固定摘要。
          const offset: number = result.indexOf('|detail=');
          const traceOffset: number = result.lastIndexOf('|trace=');
          const detail: string = offset >= 0 ? result.substring(offset + 8,
            traceOffset > offset ? traceOffset : result.length) : result;
          this.fail(detail, detail);
          return;
        }
      } catch (_) {
      }
      if (this.vpnPollAttempts >= VPN_RESULT_MAX_ATTEMPTS) {
        this.stopVpnPolling();
        if (this.fallbackFromFastReconnect()) {
          return;
        }
        this.fail('VPN 启动超时');
      }
    }, VPN_RESULT_POLL_INTERVAL_MS);
  }

  private stop(): void {
    this.connectionGateGeneration++;
    this.connectionGatePending = false;
    const context: common.UIAbilityContext | undefined = this.context;
    const state: AppState | undefined = this.state;
    if (context === undefined || state === undefined || state.connectionBusy) {
      return;
    }
    this.authorization.resetForStop();
    TailnetRecoveryStore.clearWebAuthorizationPending(context.filesDir);
    state.tailscale.connectionEnabled = false;
    state.connectionBusy = true;
    state.tailscale.connectionPhase = 'connecting';
    const generation: number = ++this.startGeneration;
    this.operationDeadline.start(DISCONNECTION_TIMEOUT_MS, (): void => this.expireOperation(generation, true));
    OperationLog.info('Tailscale disconnect requested');
    this.fastReconnectGeneration = 0;
    this.connectionStartedAt = 0;
    this.stopStatusPolling();
    this.stopVpnPolling();
    this.stopProductPolling('目标账号当前未连接');
    this.loginNetwork.stop();
    try {
      const stopped: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.markStopped(context.filesDir);
      state.tailscale.selectedExitNodeAddress = '';
      if (stopped !== undefined) {
        stopped.exitNodeAddress = '';
        TailnetRecoveryStore.save(context.filesDir, stopped);
      }
    } catch (error) {
      this.fail(this.errorMessage(error), error);
      return;
    }
    vpnExtension.stopVpnExtensionAbility(this.getVpnWant('', '')).then((): Promise<boolean> => {
      if (generation !== this.startGeneration || this.context !== context) { return Promise.resolve(false); }
      return this.stopCore(generation);
    }).then((): void => {
      if (generation !== this.startGeneration || this.context !== context) { return; }
      this.vpnExtensionRequested = false;
      this.vpnCleanup = Promise.resolve();
      this.setDisconnected();
      OperationLog.info('Tailscale disconnected');
    }).catch((error: Error): void => {
      if (generation === this.startGeneration) { this.fail(error.message, error); }
    }).finally((): void => {
      if (generation === this.startGeneration && this.state !== undefined) {
        this.operationDeadline.cancel();
        this.state.connectionBusy = false;
      }
      if (generation === this.startGeneration && this.context === context) {
        // 仅内部重连保留连接意图；取消最后一项后不自动恢复。
        this.resumeSelectionAfterStop();
      }
    });
  }



  private getVpnWant(ips: string, routes: string, launchSource: string = 'ui-request'): Want {
    const context: common.UIAbilityContext = this.context!;
    const state: AppState = this.state!;
    return {
      deviceId: '',
      bundleName: BUNDLE_NAME,
      abilityName: VPN_ABILITY_NAME,
      parameters: {
        multiTailnet: state.tailscale.multiSessionActive,
        stateDir: `${context.filesDir}/tsnet-state`,
        hostname: state.tailscale.deviceName,
        controlUrl: state.tailscale.controlUrl,
        ips: ips,
        routes: routes,
        exitNodeAddress: state.tailscale.selectedExitNodeAddress,
        alternateExitNodeAddress: '',
        resultFile: VPN_RESULT_FILE,
        acceptSubnetRoutes: state.tailscale.acceptSubnetRoutes,
        useTailnetDns: state.tailscale.useTailnetDns,
        customDns: state.tailscale.customDns,
        allowLocalLanAccess: state.tailscale.allowLocalLanAccess,
        launchSource: launchSource,
        connectionTraceId: this.trace.getId(),
      }
    };
  }

  private startStatusPolling(): void {
    if (this.statusPollTimer >= 0) {
      return;
    }
    this.statusPollTimer = setInterval(async (): Promise<void> => {
      if (this.statusPollReadInProgress) { return; }
      this.statusPollReadInProgress = true;
      const generation: number = this.startGeneration;
      // 状态轮询可能与启动工作线程重叠；等待其工作线程读取完成，
      // 绝不让 UI 线程等待核心生命周期互斥锁。
      try {
        if (this.authorization.mode() === 'web' && !this.authorization.isPreparingWebLogin() &&
            !this.vpnStartInProgress) {
          try {
            const status: TailnetStatus = await nativeBridge.tailnetStatus();
            if (generation === this.startGeneration && this.authorization.mode() === 'web' &&
                !this.vpnStartInProgress && this.state !== undefined && !this.state.connectionBusy) {
              this.authorization.applyStatus(status);
            }
          } catch (_) {
          }
        } else {
          await this.refresh();
        }
      } finally {
        this.statusPollReadInProgress = false;
      }
    }, this.authorization.statusPollIntervalMs());
  }

  private stopStatusPolling(): void {
    if (this.statusPollTimer >= 0) {
      clearInterval(this.statusPollTimer);
      this.statusPollTimer = -1;
    }
  }



  private stopVpnPolling(): void {
    if (this.vpnPollTimer >= 0) {
      clearInterval(this.vpnPollTimer);
      this.vpnPollTimer = -1;
    }
  }

  private startProductPolling(): void {
    if (this.productPollTimer >= 0) {
      return;
    }
    this.productPollTimer = setInterval((): void => {
      this.refreshProductState();
      this.refreshPingResult();
      this.refreshLogoutResult();
    }, PRODUCT_POLL_INTERVAL_MS);
  }

  private stopProductPolling(pingError: string = ''): void {
    if (this.productPollTimer >= 0) {
      clearInterval(this.productPollTimer);
      this.productPollTimer = -1;
    }
    // 停止轮询即结束当前测试会话：先写取消标记，再清理本地状态与单槽文件，
    // 保证重连或重建后不会有上一轮的迟到结果落到新会话。
    const context: common.UIAbilityContext | undefined = this.context;
    if (this.activePingSessionId.length > 0) {
      this.withdrawPing();
      // 弹窗可能仍在显示；只结束进行中的测试，保留已完成结果和轮数。
      this.state?.tailscale.finishPeerTest(false, true, pingError);
    }
    this.finishPing();
    if (context !== undefined) {
      // 轮询停止后不再有人消费响应，清掉请求/结果单槽；取消标记保留给
      // Extension 领取，让仍在执行的探测在返回时自行丢弃结果。
      try {
        TailnetRecoveryStore.clearPingSession(context.filesDir);
      } catch (_) {
      }
    }
  }

  // 从档案仓储投影账号列表；历史 IP 只作详情，不能作为在线判据。
  private refreshProfileList(): void {
    if (this.context === undefined || this.state === undefined) { return; }
    const document: TailnetProfileDocument | undefined = TailnetProfileStore.loadDocument(this.context.filesDir);
    if (document === undefined) { return; }
    const sessions: TailnetSessionState[] = [];
    for (const profile of document.profiles) {
      const session: TailnetSessionState = new TailnetSessionState();
      session.profileId = profile.profileId;
      session.accountId = TailnetProfileStore.loadAccountId(this.context.filesDir, profile.profileId);
      session.displayName = profile.displayName;
      session.selected = document.selectedProfileIds.includes(profile.profileId);
      session.authenticated = TailnetRecoveryStore.isProfileAuthenticated(this.context.filesDir, profile.profileId);
      session.authorizationState = TailnetProfileStore.loadAuthorizationState(this.context.filesDir, profile.profileId);
      session.currentIp = profile.recovery.ips;
      session.deviceName = profile.recovery.hostname;
      session.routes = profile.recovery.routes.split(',').map((route: string): string => route.trim())
        .filter((route: string): boolean => route.length > 0);
      const status: TailnetProductStatus | undefined =
        TailnetRecoveryStore.loadProfileProductStatus(this.context.filesDir, profile.profileId);
      if (status !== undefined) {
        session.keyExpiresAt = status.keyExpiresAt ?? 0;
        session.dnsName = status.dnsName;
        session.displayName = status.account || profile.displayName;
        session.peers = status.peers.map((peer: TailnetProductPeer): TailnetPeerState => ({
          name: peer.name, dnsName: peer.dnsName, ip: peer.ip, accessIp: peer.accessIp, online: peer.online,
          exitNodeOption: peer.exitNodeOption, tags: peer.tags ?? []
        }));
      }
      // 只保留本次授权失败的终态；断开后不得用运行快照恢复连接中或在线状态。
      const runtime: TailnetRuntimeSnapshot | undefined = TailnetRuntimeStore.load(
        this.context.filesDir, profile.profileId, this.expectedProductTraceId);
      const authorizationFailed: boolean = runtime?.phase === 'expired' || runtime?.phase === 'loginRequired';
      if (runtime !== undefined && (this.state.tailscale.connectionEnabled || authorizationFailed)) {
        session.phase = runtime.phase;
        if (authorizationFailed) {
          session.authorizationState = runtime.phase;
          session.authenticated = false;
        }
        session.error = runtime.error;
        session.errorDetail = runtime.errorDetail ?? '';
        session.currentIp = runtime.ips || session.currentIp;
        session.routes = runtime.routes.split(',').map((route: string): string => route.trim())
          .filter((route: string): boolean => route.length > 0);
      }
      // 地址族投影放在最后，确保恢复快照与运行快照都已合并。
      session.currentIpv4 = TailnetSessionPolicy.firstAddress(session.currentIp, false);
      session.currentIpv6 = TailnetSessionPolicy.firstAddress(session.currentIp, true);
      sessions.push(session);
    }
    this.state.tailscale.sessions = sessions;
    const exit: TailnetExitSelection = TailnetExitStore.load(this.context.filesDir);
    this.state.tailscale.selectedExitProfileId = exit.profileId;
    if (exit.profileId.length > 0) {
      this.state.tailscale.selectedExitNodeAddress = exit.address;
      const owner: TailnetSessionState | undefined = sessions.find((session: TailnetSessionState): boolean =>
        session.profileId === exit.profileId);
      const runtime: TailnetRuntimeSnapshot | undefined = TailnetRuntimeStore.load(
        this.context.filesDir, exit.profileId, this.expectedProductTraceId);
      this.state.tailscale.exitUnavailable = TailnetSessionPolicy.exitUnavailable(owner, exit.address,
        exit.updatedAt, runtime?.exitSelectionUpdatedAt ?? 0, runtime?.exitNodeStatus ?? '', Date.now());
    } else { this.state.tailscale.exitUnavailable = false; }
    const saved: TailnetRouteChoice[] = TailnetRouteChoiceStore.load(this.context.filesDir);
    this.state.tailscale.routeConflicts = TailnetSessionPolicy.conflicts(sessions)
      .filter((conflict: TailnetRouteChoice): boolean => !saved.some((choice: TailnetRouteChoice): boolean =>
        choice.prefix === conflict.prefix && choice.candidates.slice().sort().join(',') === conflict.candidates.join(',')));
  }

  // 账号行显示开启/重开期间主动从数据库读回授权与到期状态，避免只显示旧投影。
  // 页面可见时最多每秒刷新一次；force 用于前台回归与探针事件。
  private refreshProfileProjection(force: boolean = false): void {
    const context: common.UIAbilityContext | undefined = this.context;
    if (context === undefined || this.profileRefreshBusy ||
        (!force && Date.now() - this.lastProfileDbRefresh < 1000)) { return; }
    this.profileRefreshBusy = true;
    this.lastProfileDbRefresh = Date.now();
    TailnetProfileStore.refresh(context.filesDir).then((): void => {
      if (this.context === context) { this.refreshProfileList(); }
    }).catch((): void => {
    }).finally((): void => {
      this.profileRefreshBusy = false;
    });
  }

  private refreshProductState(): void {
    this.refreshProfileList();
    this.refreshProfileProjection();
    // 勾选变化可能发生在启动/断开收尾期间而被跳过，产品心跳补一次对齐。
    this.reconcileSelectionConnection();
    this.syncConnectionIntent();
    if (this.context === undefined || this.state === undefined ||
        this.state.tailscale.connectionPhase !== 'connected') {
      return;
    }
    const status: TailnetProductStatus | undefined =
      TailnetRecoveryStore.loadProductStatus(this.context.filesDir);
    if (status === undefined) {
      if (Date.now() - this.lastPeerTrace >= 5000) {
        this.trace.mark('product-file-missing');
        this.lastPeerTrace = Date.now();
      }
      return;
    }
    if (this.expectedProductTraceId.length > 0 && status.traceId !== this.expectedProductTraceId) {
      return;
    }
    this.state.tailscale.dnsName = status.dnsName;
    const dnsAvailable: boolean = status.dnsName.length > 0;
    if (this.lastLoggedDnsAvailable !== dnsAvailable) {
      OperationLog.info(`Tailscale MagicDNS name available: ${dnsAvailable}`);
      this.lastLoggedDnsAvailable = dnsAvailable;
    }
    this.state.tailscale.accountEmail = status.account;
    const peers: TailnetPeerState[] = [];
    for (let index: number = 0; index < status.peers.length; index++) {
      const peer: TailnetProductPeer = status.peers[index];
      if (peer.ip.length > 0) {
        peers.push({
          name: peer.name,
          dnsName: peer.dnsName,
          ip: peer.ip,
          online: peer.online,
          exitNodeOption: peer.exitNodeOption === true,
          tags: peer.tags ?? []
        });
      }
    }
    this.state.tailscale.peers = peers;
    if (this.tracedPeerCount !== peers.length ||
        (peers.length === 0 && Date.now() - this.lastPeerTrace >= 5000)) {
      this.trace.mark('ui-peers-applied', peers.length);
      this.trace.mark('product-file-age', status.updatedAt === undefined ? -1 :
        Math.max(0, Date.now() - status.updatedAt));
      this.tracedPeerCount = peers.length;
      this.lastPeerTrace = Date.now();
      OperationLog.info(`Tailscale peer list received: count=${peers.length}`);
    }
    if (peers.length === 0) {
      this.state.tailscale.selectedPeerIndex = -1;
    } else if (this.state.tailscale.selectedPeerIndex < 0 || this.state.tailscale.selectedPeerIndex >= peers.length) {
      this.state.tailscale.selectedPeerIndex = 0;
    }
  }

  private refreshPingResult(): void {
    if (this.context === undefined || this.state === undefined || this.activePingSessionId.length === 0) {
      return;
    }
    // 目标账号断开或整条连接结束：立即结束序列，不再继续轮次。
    const tailscale: TailscaleState = this.state.tailscale;
    if (!this.pingTargetConnected(this.state, this.activePingProfileId)) {
      tailscale.finishPeerTest(false, true, '目标账号当前未连接');
      OperationLog.warn('Tailscale connection test stopped: target account is no longer connected');
      this.withdrawPing();
      this.finishPing();
      return;
    }
    // 轮间等待不是响应超时；此时仍检查上面的断开条件。
    if (this.pingRoundTimer >= 0) { return; }
    const result: TailnetPingResult | undefined = TailnetRecoveryStore.consumePingResult(
      this.context.filesDir, this.activePingSessionId, this.pingRoundsDone + 1);
    if (result !== undefined) {
      if (result.terminal === true) {
        tailscale.finishPeerTest(false, true, result.error);
        this.finishPing();
        return;
      }
      this.pingPollAttempts = 0;
      this.pingRoundsDone++;
      tailscale.testRoundsCompleted = this.pingRoundsDone;
      let failed: boolean = !result.success;
      if (result.success) {
        const summary: NativePingPathSummary | undefined = this.parsePingSummary(result.result);
        if (summary === undefined) {
          // native 摘要无法解析时按本轮失败显示，不伪造 0ms 成功。
          failed = true;
          tailscale.applyPeerTestFailure('连接测试失败');
          OperationLog.warn('Tailscale connection test round failed: invalid native summary');
        } else {
          // 每轮成功都刷新最新延迟与路径，进度由已完成轮数体现。
          tailscale.applyPeerTestSuccess(summary.latencyMs, summary.via, summary.relayCode);
        }
      } else {
        // 单轮失败只更新本轮结果，序列继续，最终显示最新一轮的成功或失败。
        tailscale.applyPeerTestFailure(result.error.length > 0 ? result.error : '连接测试失败');
        OperationLog.warn(`Tailscale connection test round failed: ${result.error}`);
      }
      if (this.pingRoundsDone >= PING_ROUND_TOTAL) {
        tailscale.finishPeerTest(true, false);
        OperationLog.info(`Tailscale connection test finished: rounds=${this.pingRoundsDone} lastFailed=${failed}`);
        this.finishPing();
        return;
      }
      this.scheduleNextPingRound();
      return;
    }
    this.pingPollAttempts++;
    if (this.pingPollAttempts >= PING_ROUND_MAX_ATTEMPTS) {
      // 取不到响应（含会话已断）：立即终止，避免 UI 永远停在“测试中”。
      tailscale.finishPeerTest(true, false, 'Ping 超时');
      OperationLog.warn('Tailscale connection test failed: Ping response timed out');
      this.withdrawPing();
      this.finishPing();
    }
  }

  // 每轮结算后安排下一轮；取消或重开后的旧回调不能清除新计时器或发布探测。
  private scheduleNextPingRound(): void {
    const sessionId: string = this.activePingSessionId;
    this.pingRoundTimer = setTimeout((): void => {
      if (this.activePingSessionId !== sessionId) { return; }
      this.pingRoundTimer = -1;
      const state: AppState | undefined = this.state;
      if (state === undefined || !this.pingTargetConnected(state, this.activePingProfileId)) {
        this.refreshPingResult();
        return;
      }
      try {
        this.requestPingRound();
      } catch (error) {
        const detail: string = this.errorMessage(error);
        state.tailscale.finishPeerTest(true, false, detail);
        OperationLog.warn(`Tailscale connection test request failed: ${detail}`);
        this.withdrawPing();
        this.finishPing();
      }
    }, PING_ROUND_GAP_MS);
  }

  // 解析原生归一化摘要；字段缺失或类型不符一律返回 undefined，由调用方按失败处理。
  private parsePingSummary(value: string): NativePingPathSummary | undefined {
    try {
      const summary: NativePingPathSummary = JSON.parse(value) as NativePingPathSummary;
      if (summary === null || typeof summary !== 'object') { return undefined; }
      if (typeof summary.via !== 'string' || summary.via.length === 0) { return undefined; }
      if (typeof summary.latencyMs !== 'number' || !Number.isFinite(summary.latencyMs) || summary.latencyMs < 0) {
        return undefined;
      }
      return {
        via: summary.via,
        latencyMs: Math.round(summary.latencyMs),
        relayCode: typeof summary.relayCode === 'string' ? summary.relayCode : ''
      };
    } catch (_) {
      return undefined;
    }
  }

  private finishPing(): void {
    if (this.pingRoundTimer >= 0) {
      clearTimeout(this.pingRoundTimer);
      this.pingRoundTimer = -1;
    }
    this.activePingSessionId = '';
    this.activePingProfileId = '';
    this.activePingAddress = '';
    this.pingPollAttempts = 0;
    this.pingRoundsDone = 0;
  }

  private refreshLogoutResult(): void {
    if (this.context === undefined || !this.logoutInProgress) {
      return;
    }
    const result: TailnetLogoutResult | undefined =
      TailnetRecoveryStore.consumeLogoutResult(this.context.filesDir);
    if (result === undefined) {
      return;
    }
    if (!result.success) {
      this.logoutInProgress = false;
      this.fail(result.error.length > 0 ? result.error : '注销失败');
      return;
    }
    this.finishLogout();
  }

  private finishLogout(): void {
    const context: common.UIAbilityContext | undefined = this.context;
    if (context === undefined) {
      this.logoutInProgress = false;
      return;
    }
    this.stopProductPolling();
    try {
      TailnetRecoveryStore.markStopped(context.filesDir);
      TailnetRecoveryStore.clearAuthenticated(context.filesDir);
    } catch (_) {
    }
    vpnExtension.stopVpnExtensionAbility(this.getVpnWant('', '')).catch((): void => {
    }).then((): Promise<boolean> => nativeBridge.tailnetStop()).catch((): void => {
    }).finally((): void => {
      this.loginNetwork.stop();
      this.logoutInProgress = false;
      if (this.state !== undefined) {
        this.state.tailscale.authenticated = false;
        this.setDisconnected();
      }
      OperationLog.info('Tailscale logged out');
    });
  }

  private removeVpnResult(): void {
    try {
      fileIo.unlinkSync(this.vpnResultPath());
    } catch (_) {
    }
  }

  private vpnResultPath(): string {
    return `${this.context!.filesDir}/${VPN_RESULT_FILE}`;
  }



  private firstIPv4(ips: string): string {
    const values: string[] = ips.split(',');
    for (let index: number = 0; index < values.length; index++) {
      const value: string = values[index].trim();
      if (value.includes('.') && value !== 'invalid IP') {
        return value;
      }
    }
    return '';
  }

  private hasReusableAddresses(ips: string): boolean {
    return this.firstIPv4(ips).length > 0 && ips.split(',').some((value: string): boolean => {
      const address: string = value.trim();
      return address.includes(':') && address !== 'invalid IP';
    });
  }

  private fallbackFromFastReconnect(): boolean {
    const generation: number = this.fastReconnectGeneration;
    if (generation <= 0 || generation !== this.startGeneration || this.context === undefined) {
      return false;
    }
    this.fastReconnectGeneration = 0;
    hilog.warn(DOMAIN, TAG, 'TAILNET_CONNECT FALLBACK|from=fast-reconnect|to=control-plane');
    this.vpnCleanup = this.stopFailedExtension().then((): void => {
      this.vpnExtensionRequested = false;
    });
    this.vpnCleanup.then((): void => {
      if (generation !== this.startGeneration) { return; }
      this.trace.begin();
      this.startControlPlane(generation);
    }).catch((error: Error): void => {
      this.fail(error.message, error);
    });
    return true;
  }

  private restorePreferences(recovery: TailnetRecoveryConfig | undefined): void {
    if (this.state === undefined || recovery === undefined) {
      return;
    }
    // Network preferences live in AppPreferences, independently of a running
    // tunnel's recovery snapshot (which can be older than an idle edit).
    this.state.tailscale.selectedExitNodeAddress = recovery.exitNodeAddress;
  }

  private hasFreshProductStatus(filesDir: string): boolean {
    const live = VpnCardStatus.read(filesDir);
    if (live.mode !== ConnectionMode.TAILSCALE || live.phase !== 'connected' || live.pid <= 0) { return false; }
    const status: TailnetProductStatus | undefined = TailnetRecoveryStore.loadProductStatus(filesDir);
    return status !== undefined && typeof status.updatedAt === 'number' &&
      Date.now() - status.updatedAt <= PRODUCT_STATUS_FRESH_MS;
  }

  private stopRestoreStatusPolling(): void {
    if (this.restoreStatusTimer >= 0) {
      clearInterval(this.restoreStatusTimer);
      this.restoreStatusTimer = -1;
    }
  }

  private confirmRestoredConnection(recovery: TailnetRecoveryConfig): void {
    this.stopRestoreStatusPolling();
    if (this.context === undefined || this.state === undefined) { return; }
    const startedAt: number = Date.now();
    this.state.connectionBusy = true;
    this.state.tailscale.connectionEnabled = false;
    this.state.tailscale.connectionPhase = 'connecting';
    this.restoreStatusTimer = setInterval((): void => {
      if (this.context === undefined || this.state === undefined) {
        this.stopRestoreStatusPolling();
        return;
      }
      const current: TailnetRecoveryConfig | undefined = TailnetRecoveryStore.load(this.context.filesDir);
      const status: TailnetProductStatus | undefined = TailnetRecoveryStore.loadProductStatus(this.context.filesDir);
      if (current?.desired && status?.updatedAt !== undefined && status.updatedAt > startedAt) {
        this.expectedProductTraceId = status.traceId ?? '';
        if (this.expectedProductTraceId.length > 0) {
          this.trace.begin(this.expectedProductTraceId);
        }
        this.stopRestoreStatusPolling();
        this.state.connectionBusy = false;
        this.state.tailscale.connectionEnabled = true;
        this.state.tailscale.connectionPhase = 'connected';
        this.state.tailscale.currentIp = this.firstIPv4(recovery.ips);
        this.state.tailscale.routes = recovery.routes;
        this.refreshProductState();
        this.startProductPolling();
        hilog.info(DOMAIN, TAG, 'TAILNET_RESTORE LIVE_HEARTBEAT');
      } else if (!current?.desired || Date.now() - startedAt >= PRODUCT_STATUS_FRESH_MS) {
        this.stopRestoreStatusPolling();
        this.state.connectionBusy = false;
        this.setDisconnected(current?.desired === true);
        hilog.info(DOMAIN, TAG, 'TAILNET_RESTORE NO_LIVE_HEARTBEAT');
      }
    }, PRODUCT_POLL_INTERVAL_MS);
  }

  private fail(detail: string, original: Object = detail, showDetailDirectly: boolean = false): void {
    if (this.state === undefined) { return; }
    const retry: boolean = this.connectionDesired && !this.profileAuthorizationBusy &&
      this.state.tailscale.sessions.some((session: TailnetSessionState): boolean =>
        TailnetSessionPolicy.canRetry(session, Date.now()));
    this.cancelConnectionRetry();
    const retryRevision: number = this.retryRevision;
    this.operationDeadline.cancel();
    this.startGeneration++;
    this.vpnStartInProgress = false;
    this.readyFinalizationInProgress = false;
    this.stopStatusPolling();
    this.stopRestoreStatusPolling();
    this.loginNetwork.stop();
    AppErrorReporter.reportConnection(this.state.tailscale,
      showDetailDirectly ? detail : AppErrorReporter.connectionMessage('Tailscale', detail), original);
    this.trace.mark('failed');
    this.stopVpnPolling();
    this.authorization.resetForFailure();
    this.fastReconnectGeneration = 0;
    this.connectionStartedAt = 0;
    this.stopProductPolling();
    if (this.state !== undefined) {
      this.state.tailscale.webLoginOpening = false;
      this.state.tailscale.connectionEnabled = false;
      this.state.connectionBusy = false;
      this.state.tailscale.connectionPhase = 'error';
      // 先停止心跳自动恢复；可重试的网络失败另在清理成功后按退避节奏发起。
      this.connectionDesired = false;
      this.state.tailscale.currentIp = '';
      this.state.tailscale.dnsName = '';
      this.state.tailscale.accountEmail = '';
      this.state.tailscale.peers = [];
      this.state.tailscale.selectedPeerIndex = -1;
    }
    this.refreshProfileList();
    this.refreshProfileProjection(true);
    hilog.error(DOMAIN, TAG, 'TAILNET_PRODUCT FAIL|detail=%{public}s', detail);
    if (this.vpnExtensionRequested && this.context !== undefined) {
      const generation: number = this.startGeneration;
      if (this.state !== undefined) { this.state.connectionBusy = true; }
      this.trace.mark('extension-cleanup-begin');
      this.vpnCleanup = this.stopFailedExtension().then((): void => {
        if (generation !== this.startGeneration) { return; }
        this.vpnExtensionRequested = false;
        this.trace.mark('extension-cleanup-end');
        if (retry && retryRevision === this.retryRevision) { this.scheduleConnectionRetry(); }
      });
      // Observe errors without converting the cleanup barrier to success.
      // The next start awaits it and cannot reuse a failed live Extension.
      this.vpnCleanup.catch((error: Error): void => {
        if (this.state !== undefined && generation === this.startGeneration) {
          AppErrorReporter.reportConnection(this.state.tailscale,
            'VPN 清理失败，未重新启动；请重试断开连接', error);
        }
      }).finally((): void => {
        if (this.state !== undefined && generation === this.startGeneration) {
          this.state.connectionBusy = false;
        }
      });
    } else if (retry) {
      this.scheduleConnectionRetry();
    }
  }

  // 主窗口重建只恢复显示和轮询：用桌面卡片同样的存活归属校验确认 Extension，
  // 再用多档案启动结果中的 trace 读取逐档案运行状态；旧单账号仍走原恢复流程。
  private restoreLiveProfileConnection(filesDir: string): boolean {
    const state: AppState | undefined = this.state;
    if (state === undefined || state.connectionBusy || state.protocolSwitchBusy || this.profileAuthorizationBusy ||
        !state.tailscale.sessions.some((session: TailnetSessionState): boolean => session.selected)) { return false; }
    const live = VpnCardStatus.read(filesDir);
    if (live.mode !== ConnectionMode.TAILSCALE || live.phase !== 'connected' || live.pid <= 0) { return false; }
    let traceId: string;
    try {
      const result: string = fileIo.readTextSync(this.vpnResultPath());
      // 多档案结果没有单账号启动中的 probe 和路由诊断字段。
      traceId = /^PASS\|fd=\d+\|mode=tailnet\|ips=[^|]*\|trace=([0-9-]{1,40})$/.exec(result)?.[1] ?? '';
    } catch (_) {
      return false;
    }
    if (traceId.length === 0) { return false; }
    this.expectedProductTraceId = traceId;
    this.trace.begin(traceId);
    this.connectionDesired = true;
    this.vpnExtensionRequested = true;
    state.tailscale.multiSessionActive = true;
    state.tailscale.connectionEnabled = true;
    state.tailscale.connectionPhase = 'connected';
    state.tailscale.connectionError = '';
    state.tailscale.connectionErrorDetail = '';
    this.refreshProductState();
    this.startProductPolling();
    hilog.info(DOMAIN, TAG, 'TAILNET_RESTORE LIVE_PROFILE_SESSION|vpn_pid=%{public}d', live.pid);
    return true;
  }

  // 清理成功后才计时；回调再次核对代次、模式、选择和授权，禁止迟到重连。
  private scheduleConnectionRetry(): void {
    const generation: number = this.startGeneration;
    const delay: number = TailnetSessionPolicy.retryDelay(this.retryAttempt++);
    this.retryTimer = setTimeout((): void => {
      this.retryTimer = -1;
      if (generation !== this.startGeneration || this.state === undefined || this.context === undefined ||
          this.state.activeMode !== ConnectionMode.TAILSCALE || this.state.protocolSwitchBusy ||
          this.state.connectionBusy || this.profileAuthorizationBusy) { return; }
      this.refreshProfileList();
      if (!this.state.tailscale.sessions.some((session: TailnetSessionState): boolean =>
        TailnetSessionPolicy.canRetry(session, Date.now()))) { return; }
      OperationLog.info('Tailscale scheduled connection retry');
      this.start();
    }, delay);
  }

  // 手动关闭、重新发起和宿主销毁都撤销尚未执行的重试。
  private cancelConnectionRetry(): void {
    this.retryRevision++;
    if (this.retryTimer >= 0) { clearTimeout(this.retryTimer); this.retryTimer = -1; }
  }



  private async stopFailedExtension(): Promise<void> {
    // async converts both synchronous SDK throws and asynchronous rejection
    // into the same cleanup barrier. Neither is treated as success.
    await vpnExtension.stopVpnExtensionAbility(this.getVpnWant('', ''));
  }



  private showToast(message: string): void {
    try {
      this.onToast(message);
    } catch (_) {
    }
  }

  private setDisconnected(recoveryPending: boolean = false): void {
    this.operationDeadline.cancel();
    this.stopProductPolling('目标账号当前未连接');
    if (this.state !== undefined) {
      this.state.tailscale.webLoginOpening = false;
      this.state.tailscale.connectionEnabled = false;
      this.state.connectionBusy = false;
      this.state.tailscale.connectionPhase = 'disconnected';
      this.state.tailscale.multiSessionActive = false;
      this.state.tailscale.connectionError = '';
      this.state.tailscale.connectionErrorDetail = '';
      this.state.tailscale.currentIp = '';
      this.state.tailscale.routes = '';
      this.state.tailscale.dnsName = '';
      this.state.tailscale.accountEmail = '';
      this.state.tailscale.peers = [];
      this.state.tailscale.selectedPeerIndex = -1;
      // 断开后的出口语义固定为 Off；否则刷新档案会重新投影持久化的旧出口，
      // 首页显示“出口不可用”，菜单也会把 Off 标为未选中。
      if (!recoveryPending && this.context !== undefined) {
        try {
          TailnetExitStore.save(this.context.filesDir, '', '');
        } catch (error) {
          OperationLog.warn(`Failed to clear selected exit node after disconnect: ${this.errorMessage(error)}`);
        }
      }
      this.state.tailscale.selectedExitProfileId = '';
      this.state.tailscale.selectedExitNodeAddress = '';
      this.state.tailscale.exitUnavailable = false;
      // Extension 销毁后旧请求代次的 runtime 快照仍可能被当前 UI 读取；
      // 关闭总开关时同步清除每账号在线相位，避免全局已断开、账号仍显示已连接。
      for (const session of this.state.tailscale.sessions) {
        if (!recoveryPending && this.context !== undefined) {
          TailnetRuntimeStore.clear(this.context.filesDir, session.profileId);
        }
        if (session.phase === 'connected' || session.phase === 'connecting') {
          session.phase = 'disconnected';
          session.error = '';
          session.errorDetail = '';
        }
      }
    }
    this.refreshProfileList();
  }

  private errorMessage(error: Object): string {
    return error instanceof Error ? error.message : 'unknown-error';
  }

  // 单次预算贯穿准备、控制面、Extension 和结果收口，快速重连回退不重新计时。
  private armConnectionDeadline(generation: number): void {
    this.operationDeadline.start(CONNECTION_TIMEOUT_MS, (): void => this.expireOperation(generation, false));
  }

  // 即使 SDK 的停止迟迟未返回，后续启动也必须等待该请求结束，避免旧停止关闭新核心。
  private stopCore(generation: number): Promise<boolean> {
    this.nativeStopPending = this.nativeStopPending.catch((): boolean => false).then((): Promise<boolean> => {
      if (generation !== this.startGeneration || this.context === undefined) { return Promise.resolve(false); }
      return nativeBridge.tailnetStop();
    });
    return this.nativeStopPending;
  }

  private expireOperation(generation: number, disconnecting: boolean): void {
    if (generation !== this.startGeneration || this.context === undefined || this.state === undefined) { return; }
    const budget: number = disconnecting ? DISCONNECTION_TIMEOUT_MS : CONNECTION_TIMEOUT_MS;
    const detail: string = `CONNECTION_TIMEOUT protocol=Tailscale operation=${disconnecting ? 'stop' : 'start'} ` +
      `timeout_ms=${budget} trace=${this.trace.getId()}`;
    try { TailnetRecoveryStore.markStopped(this.context.filesDir); } catch (error) {
      OperationLog.error('Could not cancel timed out connection intent', error);
    }
    if (this.authorization.mode() !== 'none') {
      this.authorization.failAuthorization('连接 Tailscale 超时，请检查网络和服务端状态', 'connection-timeout', detail);
    } else {
      this.fail(detail, detail);
    }
    // 清理仍串行保留在 vpnCleanup；重试可进入新的预算，但不能越过未完成的清理。
    this.state.connectionBusy = false;
  }
}
