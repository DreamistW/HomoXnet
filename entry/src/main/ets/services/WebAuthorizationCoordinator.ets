import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeBridge, { TailnetStatus } from '../native/TailscaleNativeBridge';
import { AppState } from '../models/AppState';
import { PhysicalNetworkMonitor } from '../network/PhysicalNetworkMonitor';
import { AppErrorReporter } from './AppErrorReporter';
import {
  TailnetRecoveryStore
} from '../recovery/TailnetRecoveryStore';

const DOMAIN = 0x0000;
const TAG = 'TailnetProduct';
const TAILSCALE_LOGIN_URL_PREFIX = 'https://login.tailscale.com/';
const WEB_LOGIN_STATUS_POLL_INTERVAL_MS = 250;
const WEB_RETURN_GRACE_MS = 4000;
const WEB_RETURN_POLL_INTERVAL_MS = 250;
// 非 web 模式的常规状态轮询间隔。
const DEFAULT_STATUS_POLL_INTERVAL_MS = 2000;

// 授权方式：none 无进行中的授权；web 浏览器网页登录；auth-key 授权码直连。
export type AuthorizationMode = 'none' | 'web' | 'auth-key';

// 授权协调器对宿主控制器的能力诉求。宿主在装配时实现并注入，
// 协调器只通过该窄接口触碰连接编排与轮询，不反向依赖具体控制器类型。
export interface WebAuthorizationHost {
  authorizationContext(): common.UIAbilityContext | undefined;
  authorizationState(): AppState | undefined;
  // state.connectionBusy 的当前值；授权流程在检查与迟到回调中都会重读。
  authorizationBusy(): boolean;
  // VPN Extension 是否正在拉起；期间授权状态检查必须让位。
  authorizationVpnStartInProgress(): boolean;
  // 连接代次；授权回调必须先核对代次再应用结果，防止旧回调回填新请求。
  authorizationGeneration(): number;
  // 本轮连接发起时刻；网页登录链接超时判断依赖该时间戳。
  authorizationConnectionStartedAt(): number;
  authorizationLoginNetwork(): PhysicalNetworkMonitor;
  authorizationShowTip(message: string): void;
  authorizationStartStatusPolling(): void;
  authorizationStopStatusPolling(): void;
  // 以当前授权模式重新发起核心启动（start()）。
  authorizationRequestStart(): void;
  // 授权完成后启动 VPN 数据面（startVpn）。
  authorizationLaunchVpn(ips: string, routes: string): void;
  // 授权流程主动使当前连接代次失效（授权失败/取消后的自增），
  // 让在途回调被代次校验拒绝。
  authorizationInvalidateGeneration(): void;
  // 取消当前连接预算：等待用户在浏览器授权不属于连接计时范围。
  authorizationCancelDeadline(): void;
  // 非授权路径的连接失败上报（fail）。
  authorizationFailConnection(detail: string, original: Object): void;
  // 状态无法归类且无待处理授权时回到未连接展示。
  authorizationMarkDisconnected(): void;
}

// Tailscale 授权与登录状态机：网页登录、授权码直连、浏览器回跳确认、
// 授权成功/失败/取消的状态迁移，以及控制面启动预备（prepared start）。
// 持有的字段只在授权域内有效；连接代次、轮询计时器与 VPN 管线仍归宿主。
export class WebAuthorizationCoordinator {
  private host: WebAuthorizationHost;
  private authorizationMode: AuthorizationMode = 'none';
  private webLoginPending: boolean = false;
  private webReturnNotified: boolean = false;
  private openedAuthUrl: string = '';
  // 预备的 Native 启动结果：prepareWebLogin 提前拨号，真正 start() 时
  // 若控制面与主机名未变且未过期则直接复用，避免二次等待。
  private preparedWebLogin: Promise<TailnetStatus> | undefined = undefined;
  private preparedControlUrl: string = '';
  private preparedHostname: string = '';
  private preparingWebLogin: boolean = false;
  private preparedAt: number = 0;
  private webReturnTimer: number = -1;
  private webReturnReadInProgress: boolean = false;
  // 已串行化的授权清理（tailnetStop/tailnetLogout）；下一次启动必须等待它。
  private authorizationCleanup: Promise<void> = Promise.resolve();

  constructor(host: WebAuthorizationHost) {
    this.host = host;
  }

  mode(): AuthorizationMode {
    return this.authorizationMode;
  }

  pending(): boolean {
    return this.webLoginPending;
  }

  isPreparingWebLogin(): boolean {
    return this.preparingWebLogin;
  }

  // 控制面启动读取未过期的预备启动；控制地址或主机名变化即失效。
  preparedStartIfFresh(controlUrl: string, hostname: string): Promise<TailnetStatus> | undefined {
    if (this.authorizationMode === 'web' &&
        this.preparedControlUrl === controlUrl &&
        this.preparedHostname === hostname && Date.now() - this.preparedAt < 120000) {
      return this.preparedWebLogin;
    }
    return undefined;
  }

  preparedStart(): Promise<TailnetStatus> | undefined {
    return this.preparedWebLogin;
  }

  invalidatePreparedStart(): void {
    this.preparedWebLogin = undefined;
  }

  // 当前授权清理屏障；宿主启动管线等待它，避免旧清理关闭新核心。
  cleanupBarrier(): Promise<void> {
    return this.authorizationCleanup;
  }

  // 状态轮询间隔：网页登录期间 250ms 加快授权确认，其余 2s 常规轮询。
  statusPollIntervalMs(): number {
    return this.authorizationMode === 'web' ? WEB_LOGIN_STATUS_POLL_INTERVAL_MS : DEFAULT_STATUS_POLL_INTERVAL_MS;
  }

  // Native start 已发出：在 web 模式下记录预备启动供后续复用。
  capturePreparedStart(startPromise: Promise<TailnetStatus>, controlUrl: string, hostname: string): void {
    this.preparedWebLogin = startPromise;
    this.preparedControlUrl = controlUrl;
    this.preparedHostname = hostname;
    this.preparedAt = Date.now();
  }

  // attach 时恢复待确认的网页授权状态。
  restorePending(filesDir: string): void {
    this.webLoginPending = TailnetRecoveryStore.isWebAuthorizationPending(filesDir);
    if (this.webLoginPending) {
      this.authorizationMode = 'web';
    }
  }

  // 断开连接：清空授权域状态；持久化标记由宿主按原语义自行清理。
  resetForStop(): void {
    this.webLoginPending = false;
    this.authorizationMode = 'none';
    this.stopWebReturnPolling();
    this.openedAuthUrl = '';
  }

  // 连接失败：只做授权域复位，不重复上报或清理持久化标记。
  resetForFailure(): void {
    this.stopWebReturnPolling();
    this.webLoginPending = false;
    this.authorizationMode = 'none';
  }

  startWebLogin(): void {
    const state: AppState | undefined = this.host.authorizationState();
    if (this.host.authorizationContext() === undefined || state === undefined ||
        this.host.authorizationBusy() || this.webLoginPending) {
      return;
    }
    this.host.authorizationStopStatusPolling();
    this.openedAuthUrl = '';
    this.webReturnNotified = false;
    this.stopWebReturnPolling();
    this.webLoginPending = true;
    this.authorizationMode = 'web';
    state.tailscale.webLoginOpening = true;
    state.tailscale.authKey = '';
    try {
      TailnetRecoveryStore.markWebAuthorizationPending(this.host.authorizationContext()!.filesDir);
    } catch (error) {
      this.failAuthorization('无法保存网页登录状态，请重试', 'web-state-error', error);
      return;
    }
    this.host.authorizationRequestStart();
  }

  startWithAuthKey(authKey: string): void {
    const value: string = authKey.trim();
    const state: AppState | undefined = this.host.authorizationState();
    if (state === undefined || this.host.authorizationBusy() || value.length === 0) {
      return;
    }
    this.webLoginPending = false;
    this.stopWebReturnPolling();
    this.host.authorizationStopStatusPolling();
    this.authorizationMode = 'auth-key';
    state.tailscale.webLoginOpening = false;
    state.tailscale.authKey = value;
    this.host.authorizationRequestStart();
  }

  async checkAuthorizationStatus(notifyPending: boolean = false): Promise<boolean> {
    const state: AppState | undefined = this.host.authorizationState();
    if (state === undefined || this.host.authorizationBusy() || this.host.authorizationVpnStartInProgress()) {
      return false;
    }
    const generation: number = this.host.authorizationGeneration();
    const mode: AuthorizationMode = this.authorizationMode;
    try {
      const status: TailnetStatus = await nativeBridge.tailnetStatus();
      if (generation !== this.host.authorizationGeneration() || mode !== this.authorizationMode ||
          this.host.authorizationState() === undefined || this.host.authorizationBusy() ||
          this.host.authorizationVpnStartInProgress()) { return false; }
      if (status.running && this.firstIPv4(status.ips).length > 0) {
        this.finishAuthorization(status);
        return true;
      }
      if (!status.started && this.authorizationMode === 'web' && this.webLoginPending) {
        this.host.authorizationRequestStart();
        return false;
      }
    } catch (_) {
    }
    if (generation === this.host.authorizationGeneration() && this.authorizationMode === 'web' &&
        this.webLoginPending) {
      // 浏览器完成/窗口激活不是授权结论；保持同一核心，等待其异步送达的 netmap。
      this.host.authorizationStartStatusPolling();
      if (notifyPending && !this.webReturnNotified) {
        this.webReturnNotified = true;
        this.host.authorizationShowTip('正在确认网页授权，可稍候或继续网页登录');
        hilog.info(DOMAIN, TAG, 'TAILNET_AUTH_CHECK|mode=web|result=pending');
      }
    }
    return false;
  }

  prepareWebLogin(): void {
    const context = this.host.authorizationContext();
    const state = this.host.authorizationState();
    if (context === undefined || state === undefined || state.tailscale.authenticated ||
        this.host.authorizationBusy() || this.webLoginPending || state.activeMode !== 'tailscale' ||
        this.preparedWebLogin !== undefined) {
      return;
    }
    this.preparedControlUrl = state.tailscale.controlUrl;
    this.preparedHostname = state.tailscale.deviceName;
    this.preparedAt = Date.now();
    this.preparingWebLogin = true;
    const generation = this.host.authorizationGeneration();
    const controlUrl = this.preparedControlUrl;
    const hostname = this.preparedHostname;
    this.preparedWebLogin = this.authorizationCleanup.then(async (): Promise<TailnetStatus> => {
      if (this.host.authorizationContext() !== context ||
          generation !== this.host.authorizationGeneration() && this.authorizationMode !== 'web') {
        throw new Error('Login preparation superseded');
      }
      await this.host.authorizationLoginNetwork().start();
      if (this.host.authorizationContext() !== context ||
          generation !== this.host.authorizationGeneration() && this.authorizationMode !== 'web') {
        throw new Error('Login preparation superseded');
      }
      // 预备启动不得让用户在网速慢时把 Native start 工作线程占满整个登录
      // 超时预算：网络就绪后只拨号 1 秒，正式启动时再完整重试。
      return nativeBridge.tailnetStart(`${context.filesDir}/tsnet-state`, hostname, '', controlUrl, false, 1000, '0', true);
    }).catch((): TailnetStatus => {
      return { started: false, running: false, needsLogin: false, ips: '', routes: '',
        exitNodeStatus: '', authUrl: '', error: 'Login preparation failed' } as TailnetStatus;
    }).finally((): void => {
      this.preparingWebLogin = false;
    });
  }

  // 控制面/轮询送来的状态分发：授权完成、网页登录链接、auth-key 拒绝
  // 与各中间态。completedAttempt 表示这是一次完整启动尝试的终态。
  applyStatus(status: TailnetStatus, completedAttempt: boolean = false): void {
    const state: AppState | undefined = this.host.authorizationState();
    if (state === undefined) {
      return;
    }
    if (status.running) {
      this.finishAuthorization(status);
      return;
    }
    if (this.authorizationMode === 'web' && Date.now() - this.host.authorizationConnectionStartedAt() >= 20000 &&
        this.openedAuthUrl.length === 0 && !this.isTrustedAuthUrl(status.authUrl)) {
      this.failAuthorization('获取登录链接超时，请检查网络后重试', 'web-url-timeout');
      return;
    }
    if (completedAttempt && this.authorizationMode === 'auth-key') {
      this.failAuthorization('授权码无效或已过期，请检查后重试', 'auth-key-rejected');
      return;
    }
    if (completedAttempt && status.error.length > 0) {
      this.failAuthorizationAttempt(status.error);
      return;
    }
    if (status.needsLogin) {
      state.connectionBusy = false;
      state.tailscale.connectionEnabled = state.tailscale.authenticated;
      state.tailscale.connectionPhase = 'disconnected';
      this.host.authorizationStartStatusPolling();
      if (this.isTrustedAuthUrl(status.authUrl) && this.openedAuthUrl !== status.authUrl) {
        this.openedAuthUrl = status.authUrl;
        hilog.info(DOMAIN, TAG, 'TAILNET_AUTH_URL READY|url=<redacted-auth-url>');
        this.openAuthPage(status.authUrl);
      } else if (status.authUrl.length > 0 && !this.isTrustedAuthUrl(status.authUrl)) {
        this.host.authorizationFailConnection('登录服务返回了不受信任的认证链接', '登录服务返回了不受信任的认证链接');
      }
      return;
    }
    if (status.started) {
      state.connectionBusy = false;
      state.tailscale.connectionEnabled = state.tailscale.authenticated;
      state.tailscale.connectionPhase = this.authorizationMode === 'web' ? 'disconnected' : 'connecting';
      this.host.authorizationStartStatusPolling();
      return;
    }
    if (this.authorizationMode === 'web' && this.webLoginPending) {
      state.connectionBusy = false;
      state.tailscale.connectionEnabled = false;
      state.tailscale.connectionPhase = 'disconnected';
      state.tailscale.webLoginOpening = true;
      this.host.authorizationStartStatusPolling();
      return;
    }
    this.host.authorizationMarkDisconnected();
  }

  private finishAuthorization(status: TailnetStatus): void {
    const state: AppState | undefined = this.host.authorizationState();
    if (state === undefined) {
      return;
    }
    const mode: AuthorizationMode = this.authorizationMode;
    this.webLoginPending = false;
    this.authorizationMode = 'none';
    this.preparedWebLogin = undefined;
    this.stopWebReturnPolling();
    state.tailscale.webLoginOpening = false;
    const context: common.UIAbilityContext | undefined = this.host.authorizationContext();
    if (context !== undefined) {
      TailnetRecoveryStore.clearWebAuthorizationPending(context.filesDir);
    }
    this.host.authorizationStopStatusPolling();
    state.tailscale.authenticated = true;
    state.tailscale.connectionEnabled = true;
    state.tailscale.routes = status.routes;
    state.tailscale.currentIp = this.firstIPv4(status.ips);
    hilog.info(DOMAIN, TAG, 'TAILNET_AUTH_CHECK|mode=%{public}s|result=authorized', mode);
    this.host.authorizationShowTip('授权成功，正在建立连接');
    this.host.authorizationLaunchVpn(status.ips, state.tailscale.acceptSubnetRoutes ? status.routes : '');
  }

  private openAuthPage(url: string): void {
    const context: common.UIAbilityContext | undefined = this.host.authorizationContext();
    if (context === undefined) {
      return;
    }
    // 等待用户在浏览器授权不属于网络连接预算，授权完成后的 VPN 启动重新计时。
    this.host.authorizationCancelDeadline();
    const state: AppState | undefined = this.host.authorizationState();
    if (state !== undefined) {
      state.tailscale.webLoginOpening = false;
    }
    const generation = this.host.authorizationGeneration();
    hilog.info(DOMAIN, TAG, 'TAILNET_AUTH_OPEN REQUEST|elapsedMs=%{public}d',
      Math.max(0, Date.now() - this.host.authorizationConnectionStartedAt()));
    context.openLink(url, { appLinkingOnly: false },
      (error: BusinessError, _result: common.AbilityResult): void => {
        if (generation !== this.host.authorizationGeneration() || this.authorizationMode !== 'web') {
          return;
        }
        hilog.info(DOMAIN, TAG, 'TAILNET_AUTH_BROWSER_RETURN|code=%{public}d|resultCode=%{public}d',
          error?.code ?? 0, _result?.resultCode ?? 0);
        if ((_result?.resultCode ?? 0) !== 0) {
          this.cancelWebAuthorization('browser-cancelled');
          return;
        }
        this.checkAuthorizationStatus().then((authorized: boolean): void => {
          if (!authorized && generation === this.host.authorizationGeneration() && this.authorizationMode === 'web') {
            this.startWebReturnPolling(generation);
          }
        });
      }).catch((error: BusinessError): void => {
      if (generation !== this.host.authorizationGeneration() || this.authorizationMode !== 'web') {
        return;
      }
      hilog.warn(DOMAIN, TAG, 'TAILNET_AUTH_OPEN FAIL|code=%{public}d', error.code);
      this.failAuthorization('无法打开网页登录，请重试', 'open-link-failed', error);
    });
  }

  private startWebReturnPolling(generation: number): void {
    this.stopWebReturnPolling();
    const deadline: number = Date.now() + WEB_RETURN_GRACE_MS;
    this.webReturnTimer = setInterval(async (): Promise<void> => {
      if (this.webReturnReadInProgress) { return; }
      this.webReturnReadInProgress = true;
      try {
        if (generation !== this.host.authorizationGeneration() || this.authorizationMode !== 'web' ||
            !this.webLoginPending) {
          this.stopWebReturnPolling();
          return;
        }
        const authorized: boolean = await this.checkAuthorizationStatus();
        if (generation !== this.host.authorizationGeneration() || this.authorizationMode !== 'web' ||
            !this.webLoginPending) { return; }
        if (authorized) {
          this.stopWebReturnPolling();
          return;
        }
        if (Date.now() >= deadline) {
          this.stopWebReturnPolling();
          this.cancelWebAuthorization('browser-return-without-authorization');
        }
      } finally {
        this.webReturnReadInProgress = false;
      }
    }, WEB_RETURN_POLL_INTERVAL_MS);
  }

  stopWebReturnPolling(): void {
    if (this.webReturnTimer >= 0) {
      clearInterval(this.webReturnTimer);
      this.webReturnTimer = -1;
    }
  }

  private cancelWebAuthorization(reason: string): void {
    const context: common.UIAbilityContext | undefined = this.host.authorizationContext();
    const state: AppState | undefined = this.host.authorizationState();
    if (context === undefined || state === undefined || this.authorizationMode !== 'web') {
      return;
    }
    this.stopWebReturnPolling();
    this.host.authorizationStopStatusPolling();
    this.webLoginPending = false;
    this.authorizationMode = 'none';
    this.openedAuthUrl = '';
    this.preparedWebLogin = undefined;
    this.host.authorizationLoginNetwork().stop();
    try {
      TailnetRecoveryStore.clearWebAuthorizationPending(context.filesDir);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'TAILNET_AUTH_CHECK|mode=web|cleanup=marker-failed|detail=%{public}s',
        error instanceof Error ? error.message : 'unknown-error');
    }
    const generation: number = this.host.authorizationGeneration();
    // 自增代次：取消后旧的状态回调不得再落回本会话状态。
    this.host.authorizationInvalidateGeneration();
    state.tailscale.webLoginOpening = false;
    state.tailscale.authenticated = false;
    state.tailscale.connectionEnabled = false;
    state.connectionBusy = false;
    state.tailscale.connectionPhase = 'disconnected';
    state.tailscale.connectionError = '';
    state.tailscale.connectionErrorDetail = '';
    this.authorizationCleanup = nativeBridge.tailnetStop().then((): void => {
    }).catch((): void => {
    });
    this.authorizationCleanup.then((): void => {
      if (generation === this.host.authorizationGeneration()) {
        this.prepareWebLogin();
      }
    });
    hilog.info(DOMAIN, TAG, 'TAILNET_AUTH_CHECK|mode=web|result=cancelled|reason=%{public}s', reason);
    this.host.authorizationShowTip('已取消网页登录');
  }

  failAuthorizationAttempt(detail: string, original: Object = detail): void {
    if (this.authorizationMode === 'auth-key') {
      this.failAuthorization('授权码验证失败，请检查授权码或网络后重试', 'auth-key-error', original);
    } else if (this.authorizationMode === 'web') {
      this.failAuthorization('网页授权失败，请检查网络后重试', 'web-error', original);
    } else {
      this.host.authorizationFailConnection(detail, original);
    }
  }

  failAuthorization(message: string, reason: string, original: Object = reason): void {
    const state: AppState | undefined = this.host.authorizationState();
    if (state === undefined) { return; }
    this.host.authorizationCancelDeadline();
    AppErrorReporter.reportConnection(state.tailscale, message, original, '连接失败',
      reason !== 'auth-key-rejected');
    const context: common.UIAbilityContext | undefined = this.host.authorizationContext();
    const filesDir: string = context?.filesDir ?? '';
    const mode: AuthorizationMode = this.authorizationMode;
    this.webLoginPending = false;
    this.authorizationMode = 'none';
    if (context !== undefined) {
      TailnetRecoveryStore.clearWebAuthorizationPending(context.filesDir);
    }
    this.openedAuthUrl = '';
    this.stopWebReturnPolling();
    this.host.authorizationStopStatusPolling();
    this.preparedWebLogin = undefined;
    this.host.authorizationLoginNetwork().stop();
    // 自增代次：授权失败后旧回调不得再进入连接管线。
    this.host.authorizationInvalidateGeneration();
    if (state !== undefined) {
      state.tailscale.authKey = '';
      state.tailscale.webLoginOpening = false;
      state.tailscale.authenticated = false;
      state.tailscale.connectionEnabled = false;
      state.connectionBusy = false;
      state.tailscale.connectionPhase = 'error';
      state.tailscale.connectionError = message;
    }
    // 先复位后端登录状态，再清理被拒绝的授权码残留；清理与下一次尝试
    // 串行，但允许立即重试。
    const generation: number = this.host.authorizationGeneration();
    const cleanup: Promise<boolean> = mode === 'auth-key' ?
      nativeBridge.tailnetLogout().catch((): boolean => false).then((): Promise<boolean> => nativeBridge.tailnetStop()) :
      nativeBridge.tailnetStop();
    this.authorizationCleanup = cleanup.then((): void => {
      if (mode === 'auth-key' && filesDir.length > 0) {
        TailnetRecoveryStore.clearUnauthenticatedState(filesDir);
      }
    }).catch((): void => {
    });
    this.authorizationCleanup.then((): void => {
      if (generation === this.host.authorizationGeneration()) {
        this.prepareWebLogin();
      }
    });
    hilog.warn(DOMAIN, TAG, 'TAILNET_AUTH_CHECK|mode=%{public}s|result=failed|reason=%{public}s', mode, reason);
  }

  // 认证链接必须来自官方登录域；其余来源一律视为不受信任。
  private isTrustedAuthUrl(value: string): boolean {
    return value.length > TAILSCALE_LOGIN_URL_PREFIX.length &&
      value.startsWith(TAILSCALE_LOGIN_URL_PREFIX);
  }

  // 提取首个 IPv4 地址；'invalid IP' 等占位值不算有效地址。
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
}
