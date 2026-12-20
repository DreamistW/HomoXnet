import nativeBridge, { TailnetStatus } from '../../native/TailscaleNativeBridge';
import { TailnetProfileRecord, TailnetProfileStore } from '../../recovery/TailnetProfileStore';
import { TailnetRuntimeStore } from '../../recovery/TailnetRuntimeStore';
import { TailnetRecoveryStore, TailnetProductStatus } from '../../recovery/TailnetRecoveryStore';
import { TailnetRouteChoiceStore } from '../../recovery/TailnetRouteChoiceStore';
import { TailnetExitStore } from '../../recovery/TailnetExitStore';
import { AppErrorReporter } from '../../services/AppErrorReporter';
import { TailnetSessionState, TailnetSessionPolicy } from '../../models/TailnetSessionState';

// VPN Extension 独占此注册表；凭据仅作为单次调用参数，不写入档案。
export interface TailnetRuntimeUpdate {
  profileId: string;
  phase: string;
  status?: TailnetStatus;
  error: string;
  errorDetail?: string;
}

// 只读取自身节点密钥的到期字段，不把完整状态中的认证 URL 写入快照。
interface TailnetExpiryStatus {
  BackendState?: string;
  Self?: TailnetExpirySelf;
}
interface TailnetExpirySelf {
  KeyExpiry?: string;
  Expired?: boolean;
}

interface TailnetAuthorizationSnapshot {
  state: string;
  keyExpiresAt: number;
}

// 以单飞队列协调共享 mux；一条档案失败不会停止其他已运行档案。
export class TailnetSessionRegistry {
  private active: Set<string> = new Set<string>();
  private desired: Set<string> = new Set<string>();
  private queue: Promise<void> = Promise.resolve();
  private generation: number = 0;
  private muxStarted: boolean = false;
  private refreshing: boolean = false;
  private routeSnapshots: Map<string, string> = new Map<string, string>();
  private routeChoices: string = '';
  private appliedRoutePlan: string = '';
  private exitProfile: string = '';
  private exitAddress: string = '';
  private exitReady: boolean = false;
  private configuredExit: string = '';
  private exitSelectionUpdatedAt: number = 0;
  // 每账号独立退避，文档的出口/路由变动不能绕过重试时间或授权终态。
  private retryAttempts: Map<string, number> = new Map<string, number>();
  private retryAt: Map<string, number> = new Map<string, number>();
  private acceptSubnetRoutes: boolean = true;
  // 每个档案的绑定代次：摘除后同名重挂会得到新代次，旧异步结果不得落到新实例。
  private profileGenerations: Map<string, number> = new Map<string, number>();

  // 当前档案绑定代次；从未绑定过返回 0。
  profileGeneration(profileId: string): number {
    return this.profileGenerations.get(profileId) ?? 0;
  }

  // 绑定状态变化（attach/detach）时递增，使在途结果失效。
  private bumpProfileGeneration(profileId: string): void {
    this.profileGenerations.set(profileId, (this.profileGenerations.get(profileId) ?? 0) + 1);
  }

  // 跨进程测试请求只允许发往当前健康的档案，避免使用默认 server 误测其他账号。
  isActive(profileId: string): boolean {
    return profileId.length > 0 && this.active.has(profileId);
  }

  // 后台收件只扫描已绑定的账号，快照不会随异步注册表更新而改变。
  activeProfileIds(): string[] { return Array.from(this.active); }

  // 全局子网开关只影响公告前缀，节点与唯一公网出口仍保留各自规则。
  setAcceptSubnetRoutes(enabled: boolean): void {
    this.acceptSubnetRoutes = enabled;
    this.applyRoutes();
  }

  // needsLogin 可能是首次登录或身份撤销，只有自身节点证据才可标记到期。
  private async requiresAuthorization(profileId: string, status: TailnetStatus): Promise<boolean> {
    if (status.running) { return false; }
    if (status.needsLogin || /^(?:Tailscale|Tailnet) authorization is required\.?$/i.test(status.error?.trim() ?? '')) {
      return true;
    }
    try {
      const backend: TailnetExpiryStatus = JSON.parse(
        await nativeBridge.tailnetMuxBackendStatus(profileId)) as TailnetExpiryStatus;
      // 等待管理员批准也是授权阻塞，不能按网络超时反复重建核心。
      return backend.BackendState === 'NeedsLogin' || backend.BackendState === 'NeedsMachineAuth' ||
        backend.Self?.Expired === true;
    } catch (_) { return false; }
  }

  // 只有明确的自身节点到期证据可把授权阻塞细分为 expired。
  private async authorizationSnapshot(profileId: string): Promise<TailnetAuthorizationSnapshot> {
    try {
      const backend: TailnetExpiryStatus = JSON.parse(await nativeBridge.tailnetMuxBackendStatus(profileId)) as TailnetExpiryStatus;
      const expiry: string = backend.Self?.KeyExpiry ?? '';
      const time: number = typeof expiry === 'string' ? Date.parse(expiry) : NaN;
      const keyExpiresAt: number = Number.isFinite(time) && time > 0 ? time : 0;
      if (backend.Self?.Expired === true || (keyExpiresAt > 0 && keyExpiresAt <= Date.now())) {
        return { state: 'expired', keyExpiresAt: keyExpiresAt };
      }
      // needsLogin 本身表示当前凭据不能使用；未来节点密钥到期只提供独立临期信息。
      return { state: 'loginRequired', keyExpiresAt: keyExpiresAt };
    } catch (_) {
      return { state: 'loginRequired', keyExpiresAt: 0 };
    }
  }

  // 运行状态由 Native 确证；节点密钥到期时间缺失时不猜测其寿命。
  private async persistSuccessfulAuthorization(filesDir: string, profileId: string): Promise<void> {
    let state: string = 'valid';
    let keyExpiresAt: number = 0;
    try {
      const backend: TailnetExpiryStatus = JSON.parse(
        await nativeBridge.tailnetMuxBackendStatus(profileId)) as TailnetExpiryStatus;
      const expiry: string = backend.Self?.KeyExpiry ?? '';
      const parsed: number = typeof expiry === 'string' ? Date.parse(expiry) : NaN;
      if (Number.isFinite(parsed) && parsed > 0) {
        keyExpiresAt = parsed;
        state = parsed <= Date.now() ? 'expired' :
          parsed - Date.now() <= 7 * 24 * 60 * 60 * 1000 ? 'expiring' : 'valid';
      }
      if (backend.Self?.Expired === true) { state = 'expired'; }
    } catch (_) {
      // 在线状态已确认但到期字段不可读时只记录 valid，不合成到期时间。
    }
    const existing: string = TailnetProfileStore.loadAuthorizationState(filesDir, profileId);
    // 后台在线快照不能替代 Controller 对重新授权结果的确认。
    if ((existing === 'expired' || existing === 'loginRequired') && state !== 'expired') { return; }
    await TailnetProfileStore.saveAuthorizationState(filesDir, profileId, state, keyExpiresAt);
  }

  // 先暂停 mux 公网转发，再就地修改目标账号出口；健康子网和节点路由不变。
  async refreshExit(filesDir: string, requestId: string = ''): Promise<void> {
    const selection = TailnetExitStore.load(filesDir);
    const generation: number = this.generation;
    const changed: boolean = selection.profileId !== this.exitProfile || selection.address !== this.exitAddress;
    if (changed) {
      this.exitReady = false;
      this.applyRoutes();
      if (this.exitProfile.length > 0 && this.active.has(this.exitProfile)) {
        await nativeBridge.tailnetMuxSetExit(this.exitProfile, '');
      }
      if (generation !== this.generation) { return; }
      this.exitProfile = selection.profileId;
      this.exitAddress = selection.address;
    }
    if (this.exitProfile.length === 0) { this.exitReady = false; this.applyRoutes(); return; }
    if (!this.active.has(this.exitProfile)) { this.exitReady = false; this.applyRoutes(); return; }
    if (changed || this.configuredExit !== `${this.exitProfile}|${this.exitAddress}`) {
      this.applyRoutes();
      await nativeBridge.tailnetMuxSetExit(this.exitProfile, this.exitAddress);
      if (generation !== this.generation) { return; }
      this.configuredExit = `${this.exitProfile}|${this.exitAddress}`;
    }
    const status: TailnetStatus = await nativeBridge.tailnetMuxStatus(this.exitProfile);
    if (generation !== this.generation) { return; }
    this.exitReady = status.running && TailnetSessionPolicy.exitAvailable(status.exitNodeStatus, this.exitAddress);
    this.applyRoutes();
    // 设置接口返回不代表出口已经就绪；首次成功前继续保留切换中的确认边界。
    if (this.exitReady) { this.exitSelectionUpdatedAt = selection.updatedAt; }
    if (requestId.length > 0) {
      TailnetRuntimeStore.save(filesDir, {
        profileId: this.exitProfile, phase: status.running ? 'connected' : 'error',
        error: status.running ? '' : 'Tailnet 连接不可用', ips: status.ips, routes: status.routes,
        updatedAt: Date.now(), generation: requestId, exitNodeStatus: status.exitNodeStatus,
        exitSelectionUpdatedAt: this.exitSelectionUpdatedAt
      });
    }
  }

  // 心跳仅在失败账号退避到期后触发差集，不靠无关文档改动重试。
  hasRetryDue(filesDir: string): boolean {
    let due: boolean = false;
    this.retryAt.forEach((at: number, id: string): void => {
      if (this.desired.has(id) && !this.active.has(id) && Date.now() >= at && this.canStart(filesDir, id)) { due = true; }
    });
    return due;
  }

  // 成功重置节奏；授权终态只等待重新授权，网络错误按账号递增退避。
  private recordOutcome(id: string, phase: string): void {
    if (phase === 'connected') { this.retryAt.delete(id); this.retryAttempts.delete(id); }
    if (phase === 'expired' || phase === 'loginRequired') { this.retryAt.delete(id); }
    if (phase === 'error' && !this.retryAt.has(id)) {
      const attempt: number = this.retryAttempts.get(id) ?? 0;
      this.retryAt.set(id, Date.now() + TailnetSessionPolicy.retryDelay(attempt));
      this.retryAttempts.set(id, attempt + 1);
    }
  }

  // 数据库授权标记优先，禁止改出口时重新附加已失效账号。
  private canStart(filesDir: string, id: string): boolean {
    const authorization: string = TailnetProfileStore.loadAuthorizationState(filesDir, id);
    return authorization !== 'expired' && authorization !== 'loginRequired' &&
      Date.now() >= (this.retryAt.get(id) ?? 0);
  }

  // 只用于汇总是否存在已注册会话，不替代每条账号的实时 running 状态。
  activeCount(): number { return this.active.size; }

  // 重新匹配当前在线候选，防止 UI 决策沿用到已经变化的账号集合。
  refreshRouteChoices(filesDir: string): void {
    const sessions: TailnetSessionState[] = [];
    this.routeSnapshots.forEach((routes: string, id: string): void => {
      if (!this.active.has(id) || !this.acceptSubnetRoutes) { return; }
      const session: TailnetSessionState = new TailnetSessionState();
      session.profileId = id;
      session.selected = true;
      session.phase = 'connected';
      session.routes = routes.split(',').map((prefix: string): string => prefix.trim())
        .filter((prefix: string): boolean => prefix.length > 0);
      sessions.push(session);
    });
    this.setRouteChoices(TailnetRouteChoiceStore.encode(filesDir, TailnetSessionPolicy.conflicts(sessions)));
  }

  // 公告路由只来自当前健康档案，冲突未决时交给 mux 暂停该前缀。
  private applyRoutes(): void {
    if (!this.muxStarted) { this.appliedRoutePlan = ''; return; }
    const routes: string[] = [];
    this.routeSnapshots.forEach((csv: string, id: string): void => {
      if (!this.active.has(id) || !this.acceptSubnetRoutes) { return; }
      for (const raw of csv.split(',')) {
        const prefix: string = raw.trim();
        if (prefix.length > 0 && prefix !== '0.0.0.0/0' && prefix !== '::/0') {
          routes.push(`${prefix}|${id}`);
        }
      }
    });
    const spec: string = routes.sort().join(',');
    let exit: string = this.exitProfile;
    if (exit.length > 0 && !this.active.has(exit)) {
      // 配置的出口账号不可用时仍保留暂停意图，选任一现存档案作为 mux 占位。
      exit = '';
      this.active.forEach((id: string): void => { if (exit.length === 0) { exit = id; } });
    }
    // 原出口账号离线时占位账号只能暂停公网，不能继承原来的 ready 状态。
    const exitReady: boolean = this.exitReady && this.active.has(this.exitProfile);
    const plan: string = `${spec}#${this.routeChoices}#${exit}#${exitReady}`;
    if (plan === this.appliedRoutePlan) { return; }
    if (nativeBridge.tailnetMuxSetRoutes(spec, this.routeChoices, exit, exitReady) !== 'ok') {
      throw new Error('Tailnet route update failed');
    }
    this.appliedRoutePlan = plan;
  }

  // 由冲突弹窗提交完整决策集合；空 owner 的编码为「不路由」。
  setRouteChoices(choices: string): void {
    const previous: string = this.routeChoices;
    this.routeChoices = choices;
    try { this.applyRoutes(); } catch (_) {
      this.routeChoices = previous;
      throw new Error('Tailnet route update failed');
    }
  }

  // 心跳单飞且绑定代次；停止或改选后迟到的查询不能覆盖新状态。
  async refresh(filesDir: string, requestId: string,
    onUpdate: (update: TailnetRuntimeUpdate) => void): Promise<void> {
    if (this.refreshing) { return; }
    this.refreshing = true;
    const generation: number = this.generation;
    const ids: string[] = [];
    this.active.forEach((id: string): void => { ids.push(id); });
    try {
      for (const id of ids) {
        if (generation !== this.generation) { return; }
        try {
          const status: TailnetStatus = await nativeBridge.tailnetMuxStatus(id);
          if (generation !== this.generation || !this.active.has(id)) { return; }
          const authorization: TailnetAuthorizationSnapshot | undefined = await this.requiresAuthorization(id, status) ?
            await this.authorizationSnapshot(id) : undefined;
          const phase: string = status.running ? 'connected' : authorization?.state ?? 'error';
          if (generation !== this.generation || !this.active.has(id)) { return; }
          if (status.running) {
            await this.persistSuccessfulAuthorization(filesDir, id);
          } else if (authorization !== undefined) {
            await TailnetProfileStore.saveAuthorizationState(filesDir, id, authorization.state,
              authorization.keyExpiresAt);
          }
          const update: TailnetRuntimeUpdate = {
            profileId: id, phase,
            status, error: status.running ? '' : authorization !== undefined ? '请重新授权' : 'Tailnet 连接不可用',
            errorDetail: status.running ? '' : AppErrorReporter.safeDetail(status.error || 'Tailnet 连接不可用')
          };
          this.recordOutcome(id, phase);
          if (!status.running && id === this.exitProfile) { this.exitReady = false; }
          this.routeSnapshots.set(id, status.running ? status.routes : '');
          this.applyRoutes();
          TailnetRuntimeStore.save(filesDir, {
            profileId: id, phase: update.phase, error: update.error,
            ips: status.ips, routes: status.routes, updatedAt: Date.now(), generation: requestId,
            exitNodeStatus: status.exitNodeStatus, errorDetail: update.errorDetail ?? '',
            exitSelectionUpdatedAt: id === this.exitProfile ? this.exitSelectionUpdatedAt : 0
          });
          if (status.running) {
            const raw: string = await nativeBridge.tailnetMuxProductStatus(id);
            if (generation !== this.generation || !this.active.has(id)) { return; }
            if (raw.length > 0) {
              const product: TailnetProductStatus = JSON.parse(raw) as TailnetProductStatus;
              const backend: TailnetExpiryStatus = JSON.parse(await nativeBridge.tailnetMuxBackendStatus(id)) as TailnetExpiryStatus;
              if (generation !== this.generation || !this.active.has(id)) { return; }
              const expiry: string = backend.Self?.KeyExpiry ?? '';
              const parsedExpiry: number = typeof expiry === 'string' ? Date.parse(expiry) : NaN;
              product.keyExpiresAt = Number.isFinite(parsedExpiry) && parsedExpiry > 0 ? parsedExpiry : 0;
              for (const peer of product.peers) {
                // 规范地址仍用于出口选择；访问地址按账号隔离，允许两个 tailnet 地址重叠。
                peer.accessIp = nativeBridge.tailnetMuxEffective(id, peer.ip);
              }
              product.traceId = requestId;
              product.updatedAt = Date.now();
              // 存储层再次按白名单投影，不持久化原始核心 JSON。
              TailnetRecoveryStore.saveProfileProductStatus(filesDir, id, JSON.stringify(product));
            }
          }
          onUpdate(update);
          if (!status.running) {
            const detached: boolean = await nativeBridge.tailnetMuxDetach(id);
            if (generation !== this.generation) { return; }
            if (detached) {
              this.active.delete(id);
              this.routeSnapshots.delete(id);
              this.bumpProfileGeneration(id);
              if (this.active.size === 0) { this.muxStarted = false; }
              this.applyRoutes();
            }
          }
        } catch (error) {
          if (generation !== this.generation) { return; }
          TailnetRuntimeStore.save(filesDir, {
            profileId: id, phase: 'error', error: '无法读取 tailnet 状态',
            errorDetail: AppErrorReporter.safeDetail(error), ips: '', routes: '',
            updatedAt: Date.now(), generation: requestId
          });
          onUpdate({ profileId: id, phase: 'error', error: '无法读取 tailnet 状态' });
        }
      }
    } finally { this.refreshing = false; }
  }

  // 每次请求立即替换意图，迟到的 attach 必须 detach 后才能发布结果。
  reconcile(profiles: TailnetProfileRecord[], selected: string[], tunFd: number,
    onUpdate: (update: TailnetRuntimeUpdate) => void, filesDir: string, requestId: string): Promise<void> {
    // 只投影必要字段，Native 返回的认证链接不能进入文件。
    const publish = (update: TailnetRuntimeUpdate): void => {
      this.recordOutcome(update.profileId, update.phase);
      TailnetRuntimeStore.save(filesDir, {
        profileId: update.profileId, phase: update.phase, error: update.error,
        ips: update.status?.ips ?? '', routes: update.status?.routes ?? '',
        updatedAt: Date.now(), generation: requestId,
        exitNodeStatus: update.status?.exitNodeStatus ?? '',
        exitSelectionUpdatedAt: update.profileId === this.exitProfile ? this.exitSelectionUpdatedAt : 0,
        errorDetail: update.errorDetail ?? ''
      });
      onUpdate(update);
    };
    this.desired = new Set<string>(selected);
    this.retryAt.forEach((_at: number, id: string): void => {
      if (!this.desired.has(id)) { this.retryAt.delete(id); this.retryAttempts.delete(id); }
    });
    const generation: number = ++this.generation;
    this.queue = this.queue.catch((): void => {}).then(async (): Promise<void> => {
      if (generation !== this.generation) { return; }
      const removed: string[] = [];
      this.active.forEach((id: string): void => { if (!this.desired.has(id)) { removed.push(id); } });
      // 先发布新选择的过渡态。旧核心关闭可能超过首页的陈旧连接阈值，不能因此重启整个 Extension。
      for (const profile of profiles) {
        const id = profile.profileId;
        if (!this.desired.has(id) || this.active.has(id)) { continue; }
        const authorization = TailnetProfileStore.loadAuthorizationState(filesDir, id);
        if (authorization === 'expired' || authorization === 'loginRequired') {
          publish({ profileId: id, phase: authorization, error: '请重新授权' });
        } else if (this.canStart(filesDir, id)) {
          publish({ profileId: id, phase: 'connecting', error: '' });
        }
      }
      for (const id of removed) {
        if (generation !== this.generation) { return; }
        try {
          if (!await nativeBridge.tailnetMuxDetach(id)) { throw new Error('Tailnet detach failed'); }
          this.active.delete(id);
          this.routeSnapshots.delete(id);
          this.bumpProfileGeneration(id);
          if (this.active.size === 0) { this.muxStarted = false; }
          this.applyRoutes();
          publish({ profileId: id, phase: 'disconnected', error: '' });
        } catch (_) {
          publish({ profileId: id, phase: 'error', error: '无法断开 tailnet，请重试' });
        }
      }
      const pendingProfiles: TailnetProfileRecord[] = [];
      for (const profile of profiles) {
        const id: string = profile.profileId;
        if (generation !== this.generation) {
          for (const pending of pendingProfiles) { await nativeBridge.tailnetMuxDetach(pending.profileId).catch((): boolean => false); }
          if (this.active.size === 0) { this.muxStarted = false; }
          return;
        }
        if (!this.desired.has(id) || this.active.has(id) || !this.canStart(filesDir, id)) { continue; }
        this.retryAt.delete(id);
        try {
          // Native 仅在锁内完成短暂注册；零超时返回后各账号控制面可并行推进。
          const status: TailnetStatus = this.muxStarted ?
            await nativeBridge.tailnetMuxAttach(id, profile.recovery.stateDir, profile.recovery.hostname,
              '', 0, `${generation}-${id}`) :
            await nativeBridge.tailnetMuxStart(id, profile.recovery.stateDir, profile.recovery.hostname,
              '', tunFd, 1280, 0, `${generation}-${id}`);
          if (generation !== this.generation || !this.desired.has(id)) {
            await nativeBridge.tailnetMuxDetach(id).catch((): boolean => false);
            for (const pending of pendingProfiles) { await nativeBridge.tailnetMuxDetach(pending.profileId).catch((): boolean => false); }
            if (this.active.size === 0) { this.muxStarted = false; }
            return;
          }
          if (!status.started || status.profile !== id) {
            const authorization: TailnetAuthorizationSnapshot | undefined = await this.requiresAuthorization(id, status) ?
              await this.authorizationSnapshot(id) : undefined;
            if (generation !== this.generation || !this.desired.has(id)) {
              await nativeBridge.tailnetMuxDetach(id).catch((): boolean => false);
              continue;
            }
            if (authorization !== undefined) {
              await TailnetProfileStore.saveAuthorizationState(filesDir, id, authorization.state,
                authorization.keyExpiresAt);
            }
            await nativeBridge.tailnetMuxDetach(id).catch((): boolean => false);
            if (generation !== this.generation || !this.desired.has(id)) { continue; }
            publish({ profileId: id, phase: authorization?.state ?? 'error',
              error: authorization !== undefined ? '请重新授权' : 'Tailnet 启动失败',
              errorDetail: AppErrorReporter.safeDetail(status.error || 'Tailnet server registration failed') });
            continue;
          }
          this.muxStarted = true;
          pendingProfiles.push(profile);
        } catch (error) {
          publish({ profileId: id, phase: 'error', error: 'Tailnet 启动失败',
            errorDetail: AppErrorReporter.safeDetail(error) });
        }
      }
      // 慢账号仍在授权时，继续刷新先就绪账号的runtime时间戳，避免健康快照过期。
      let heartbeatBusy: boolean = false;
      const heartbeatTimer: number = setInterval(async (): Promise<void> => {
        if (heartbeatBusy || generation !== this.generation) { return; }
        heartbeatBusy = true;
        try {
          const ids: string[] = Array.from(this.active);
          for (const id of ids) {
            if (generation !== this.generation || !this.desired.has(id) || !this.active.has(id)) { continue; }
            const status: TailnetStatus = await nativeBridge.tailnetMuxStatus(id);
            if (generation !== this.generation || !this.desired.has(id) || !this.active.has(id)) { continue; }
            if (status.running && status.profile === id) {
              publish({ profileId: id, phase: 'connected', status, error: '' });
            } else {
              const authorization: TailnetAuthorizationSnapshot | undefined = await this.requiresAuthorization(id, status) ?
                await this.authorizationSnapshot(id) : undefined;
              if (generation !== this.generation || !this.desired.has(id)) { continue; }
              const phase: string = authorization?.state ?? 'error';
              if (authorization !== undefined) {
                await TailnetProfileStore.saveAuthorizationState(filesDir, id, authorization.state,
                  authorization.keyExpiresAt);
              }
              publish({ profileId: id, phase, error: authorization !== undefined ? '请重新授权' : 'Tailnet 连接失败',
                status: status, errorDetail: AppErrorReporter.safeDetail(status.error || 'Tailnet session stopped') });
              const detached: boolean = await nativeBridge.tailnetMuxDetach(id).catch((): boolean => false);
              if (generation !== this.generation) { continue; }
              if (detached) {
                this.active.delete(id);
                this.routeSnapshots.delete(id);
                this.applyRoutes();
                if (this.active.size === 0) { this.muxStarted = false; }
              }
            }
          }
        } catch (_) {
          // 单次健康快照失败不覆盖连接结果，下一轮继续读取最新 Native 状态。
        } finally { heartbeatBusy = false; }
      }, 2000);
      // 先完成全体 mux 注册，再并发等待每个控制面，避免首账号登录失败拆掉共享 TUN。
      try {
        await Promise.all(pendingProfiles.map(async (profile: TailnetProfileRecord): Promise<void> => {
        const id: string = profile.profileId;
        const deadline: number = Date.now() + 25000;
        let outcome: TailnetRuntimeUpdate | undefined = undefined;
        let terminalPublished: boolean = false;
        try {
          while (generation === this.generation && Date.now() < deadline) {
            const status: TailnetStatus = await nativeBridge.tailnetMuxStatus(id);
            if (generation !== this.generation || !this.desired.has(id)) {
              await nativeBridge.tailnetMuxDetach(id).catch((): boolean => false);
              if (this.active.size === 0) { this.muxStarted = false; }
              return;
            }
            if (status.running && status.profile === id) {
              await this.persistSuccessfulAuthorization(filesDir, id);
              if (generation !== this.generation || !this.desired.has(id)) { return; }
              outcome = { profileId: id, phase: 'connected', status, error: '' };
              // 新核心尚未应用旧出口配置，必须重新设置并等待本轮就绪确认。
              if (id === this.exitProfile) {
                this.configuredExit = '';
                this.exitReady = false;
                this.exitSelectionUpdatedAt = 0;
              }
              this.active.add(id);
              this.bumpProfileGeneration(id);
              this.routeSnapshots.set(id, status.routes);
              this.applyRoutes();
              publish(outcome);
              return;
            }
            const authorizationRequired: boolean = await this.requiresAuthorization(id, status);
            if (generation !== this.generation || !this.desired.has(id)) {
              await nativeBridge.tailnetMuxDetach(id).catch((): boolean => false);
              if (this.active.size === 0) { this.muxStarted = false; }
              return;
            }
            if (authorizationRequired || !status.started) {
              if (authorizationRequired) {
                const authorization: TailnetAuthorizationSnapshot = await this.authorizationSnapshot(id);
                await TailnetProfileStore.saveAuthorizationState(filesDir, id, authorization.state,
                  authorization.keyExpiresAt);
                outcome = { profileId: id, phase: authorization.state, error: '请重新授权',
                  errorDetail: AppErrorReporter.safeDetail(status.error || 'Tailnet authorization is required') };
              } else {
                outcome = { profileId: id, phase: 'error', error: 'Tailnet 连接失败',
                  errorDetail: AppErrorReporter.safeDetail(status.error || 'Tailnet server stopped during connect') };
              }
              if (outcome !== undefined) {
                publish(outcome);
                terminalPublished = true;
              }
              break;
            }
            await new Promise<void>((resolve): void => { setTimeout(resolve, 250); });
          }
          if (generation !== this.generation) { return; }
          if (outcome === undefined) {
            outcome = { profileId: id, phase: 'error', error: 'Tailnet 连接超时',
              errorDetail: 'Control plane did not become ready before the connection deadline' };
          }
        } catch (error) {
          outcome = { profileId: id, phase: 'error', error: 'Tailnet 连接失败',
            errorDetail: AppErrorReporter.safeDetail(error) };
        }
        if (outcome !== undefined && !terminalPublished) {
          publish(outcome);
          terminalPublished = true;
        }
        if (generation !== this.generation) { return; }
        // 其他档案已全部注册，单账号失败不会撤销它们的 owner/TUN。
        const detached: boolean = await nativeBridge.tailnetMuxDetach(id).catch((): boolean => false);
        if (!detached) {
          // 清理未确认时保留句柄归属，后续 stop 可以再次收尾。
          this.active.add(id);
          this.bumpProfileGeneration(id);
          publish({ profileId: id, phase: 'error', error: '无法清理 tailnet，请重试',
            errorDetail: outcome?.errorDetail ?? 'Tailnet detach was not confirmed' });
          return;
        }
        if (outcome !== undefined && !terminalPublished) { publish(outcome); }
        }));
      } finally {
        clearInterval(heartbeatTimer);
      }
      if (generation !== this.generation) { return; }
      this.applyRoutes();
      if (this.active.size === 0) { this.muxStarted = false; }

    });
    return this.queue;
  }

  // 停止等待正在运行的 attach 收尾，避免 stop-all 后迟到结果复活账号。
  stop(): Promise<void> {
    this.desired.clear();
    ++this.generation;
    this.queue = this.queue.catch((): void => {}).then(async (): Promise<void> => {
      if (!await nativeBridge.tailnetStop()) { throw new Error('Tailnet stop failed'); }
      // 所有档案随核心关闭失效：逐一代次递增，使在途探测结果无法落到重挂实例。
      this.active.forEach((id: string): void => { this.bumpProfileGeneration(id); });
      this.active.clear();
      this.routeSnapshots.clear();
      this.routeChoices = '';
      this.appliedRoutePlan = '';
      this.exitProfile = '';
      this.exitAddress = '';
      this.exitReady = false;
      this.configuredExit = '';
      this.exitSelectionUpdatedAt = 0;
      this.retryAt.clear();
      this.retryAttempts.clear();
      this.muxStarted = false;
    });
    return this.queue;
  }
}
