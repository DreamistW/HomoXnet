import { common, Want } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppState, ConnectionMode } from '../models/AppState';
import { WireGuardState, WireGuardTunnelState } from '../models/WireGuardState';
import { WireGuardConfig, WireGuardConfigError, WireGuardDuplicateNameError } from '../wireguard/WireGuardConfig';
import { readWireGuardConfigFile, selectWireGuardConfig } from '../wireguard/WireGuardConfigFile';
import { WIREGUARD_DATABASE_NAME, WIREGUARD_DEFAULT_METRIC, WireGuardRepository, WireGuardTunnel } from '../wireguard/WireGuardRepository';
import { projectState, refreshWireGuardState } from '../wireguard/WireGuardStateSync';
import { runLegacyMigration } from '../wireguard/WireGuardConfigMigration';
import { OperationLog } from './OperationLog';
import { AppErrorReporter } from './AppErrorReporter';
import { OperationDeadline, CONNECTION_TIMEOUT_MS, DISCONNECTION_TIMEOUT_MS } from './OperationDeadline';
import { VpnAuthorization } from './VpnAuthorization';
import { WireGuardTunnelSupervisor } from '../wireguard/WireGuardTunnelSupervisor';
import { VpnChannelPolicy } from './VpnChannelPolicy';
import { VpnCardStatus } from '../vpncard/VpnCardStatus';

const BUNDLE_NAME = 'com.dreamist.homoxnet_oh';
const VPN_ABILITY_NAME = 'HomoXnetVpnExtension';
const VPN_RESULT_FILE = 'homoxnet-vpn-result.txt';
const RESULT_POLL_INTERVAL_MS = 500;
const RESULT_POLL_MAX_ATTEMPTS = 120;
const RETRY_TICK_MS = 1000;

// 结果文件会话快照的单隧道条目：核心状态投影白名单字段（缺失字段保持空值）。
class SessionTunnelSnapshot {
  id: string = '';
  phase: string = '';
  lastError: string = '';
  lastHandshakeAt: number = 0;
}

export class WireGuardController {
  // 同进程各控制器共用最终创建屏障，额度必须以屏障内的实时仓储为准。
  private static creationQueue: Promise<void> = Promise.resolve();
  private lifetime: number = 0;
  private connectionGateGeneration: number = 0;
  private connectionGatePending: boolean = false;
  private selectionGateGeneration: number = 0;
  private importGeneration: number = 0;
  private context: common.UIAbilityContext | undefined = undefined;
  private state: AppState | undefined = undefined;
  private repository: WireGuardRepository | undefined = undefined;
  private onConfigChanged: (current: WireGuardState) => void = (): void => {};
  // 由页面显示操作结果，控制器仅在仓储成功写入后通知。
  private onTunnelSaved: (message: string) => void = (): void => {};
  private resultPollTimer: number = -1;
  private resultPollAttempts: number = 0;
  private transitionGeneration: number = 0;
  // 启动中标记：connecting 阶段为 true，用于“用户关闭开关即取消连接”的判断，
  // 并与断开收尾（stopInternal 中 phase 也为 connecting）区分。
  private starting: boolean = false;
  private operationDeadline: OperationDeadline = new OperationDeadline();
  private cleanup: Promise<void> = Promise.resolve();
  private supervisor: WireGuardTunnelSupervisor = new WireGuardTunnelSupervisor();
  private retryTimer: number = -1;
  // 待落库的导入草稿；密钥生命周期（取消/失效/窗口关闭清理）由本控制器托管。
  private importDraft: WireGuardConfig | undefined = undefined;
  // 断开收口信号：连接中改选隧道时据此串行衔接新的启动。
  private stopCompletion: Promise<void> = Promise.resolve();
  // 改选重连意图代次；用户手动开关连接会使未完成的重连意图失效。
  private reselectionGeneration: number = 0;

  attach(context: common.UIAbilityContext, state: AppState,
    onConfigChanged: (current: WireGuardState) => void = (): void => {},
    onTunnelSaved: (message: string) => void = (): void => {}): void {
    this.context = context;
    this.lifetime++;
    this.state = state;
    this.repository = new WireGuardRepository(context, WIREGUARD_DATABASE_NAME);
    this.onConfigChanged = onConfigChanged;
    this.onTunnelSaved = onTunnelSaved;
    void this.restoreConfig();
  }

  // 启动时先补旧配置迁移，再投影多配置快照；迁移失败保留旧记录并重试。
  private async restoreConfig(): Promise<void> {
    const state: AppState = this.state!;
    const context: common.UIAbilityContext = this.context!;
    const repository: WireGuardRepository = this.repository!;
    const lifetime: number = this.lifetime;
    state.wireGuard.configLoading = true;
    try {
      try {
        // 旧配置迁移也会创建首条，必须参与同一最终写入屏障。
        const migration: Promise<void> = WireGuardController.creationQueue.then(async (): Promise<void> => {
          await runLegacyMigration(context);
        });
        WireGuardController.creationQueue = migration.then((): void => {}, (): void => {});
        await migration;
      } catch (_) {
        hilog.error(0, 'WireGuardConfig', 'WIREGUARD_CONFIG MIGRATION_RETAINED');
      }
      if (lifetime !== this.lifetime) { return; }
      const loaded: boolean = await refreshWireGuardState(state.wireGuard, repository, this.onConfigChanged);
      if (lifetime !== this.lifetime) { return; }
      if (loaded) {
        this.restoreLiveConnection(context.filesDir);
      } else {
        const wireGuard: WireGuardState = state.wireGuard;
        wireGuard.connectionError = '安全配置读取失败，请解锁后重新打开应用';
        AppErrorReporter.report('安全配置读取失败，请解锁后重新打开应用', new Error('repository read failed'));
      }
    } finally {
      if (lifetime === this.lifetime) { state.wireGuard.configLoading = false; }
    }
  }

  // 窗口重建时接管存活 Extension 的展示；仓储选择或旧握手结果不能单独证明已连接。
  private restoreLiveConnection(filesDir: string): void {
    const state: AppState | undefined = this.state;
    if (state === undefined || state.connectionBusy || state.protocolSwitchBusy || state.wireGuard.stopInProgress) {
      return;
    }
    const wireGuard: WireGuardState = state.wireGuard;
    const selected: WireGuardTunnelState[] = wireGuard.tunnels.filter((tunnel: WireGuardTunnelState): boolean =>
      tunnel.selected);
    if (selected.length === 0) { return; }
    const live = VpnCardStatus.read(filesDir);
    if (live.mode !== ConnectionMode.WIREGUARD || live.phase !== 'connected' || live.pid <= 0) { return; }
    this.supervisor = new WireGuardTunnelSupervisor();
    this.supervisor.attach(selected.map((tunnel: WireGuardTunnelState): string => tunnel.id), Date.now());
    this.startRetryTicker();
    wireGuard.connectionEnabled = true;
    wireGuard.connectionPhase = 'connected';
    wireGuard.connectionError = '';
    wireGuard.connectionErrorDetail = '';
    // 快照正在更新时先保留总体开关与已选隧道，下一轮再读取真实握手时间。
    this.applySessionHandshakeRefresh();
    selected.forEach((tunnel: WireGuardTunnelState): void => {
      tunnel.connectionEnabled = true;
      if (tunnel.connected) { this.supervisor.markReady(tunnel.id, tunnel.lastHandshakeAt); }
    });
    wireGuard.tunnels = wireGuard.tunnels.slice();
    hilog.info(0, 'WireGuardConfig', 'WIREGUARD_RESTORE LIVE_SESSION|vpn_pid=%{public}d', live.pid);
  }

  // 首页/设置重新进入时刷新，运行中不改变选择与编辑锁。
  async refresh(): Promise<void> {
    if (this.repository === undefined || this.state === undefined) { return; }
    await refreshWireGuardState(this.state.wireGuard, this.repository, this.onConfigChanged);
    // 已连接期间持续回填各隧道最新握手时间；结果文件由 Extension 每秒重写。
    if (this.state.wireGuard.connectionEnabled && this.state.wireGuard.connectionPhase === 'connected') {
      this.applySessionHandshakeRefresh();
    }
  }

  // 从结果文件解析会话快照并按隧道 ID 回填握手时间与运行相位；缺失或损坏时
  // 保持上一次取值，不用轮询时间伪造。
  private applySessionHandshakeRefresh(): void {
    const state: AppState | undefined = this.state;
    if (state === undefined) { return; }
    try {
      const result: string = fileIo.readTextSync(this.resultPath());
      if (!result.startsWith('PASS|mode=wireguard|')) { return; }
      this.applyTunnelSnapshots(state.wireGuard, result);
    } catch (_) {
    }
  }

  // 仅回填快照中的已选隧道，其余行保留当前状态。
  private applyTunnelSnapshots(wireGuard: WireGuardState, result: string): void {
    const snapshots: Map<string, SessionTunnelSnapshot> = this.parseSessionSnapshot(result);
    if (snapshots.size === 0) { return; }
    for (let index = 0; index < wireGuard.tunnels.length; index++) {
      const tunnel: WireGuardTunnelState = wireGuard.tunnels[index];
      if (!tunnel.selected) { continue; }
      const snapshot: SessionTunnelSnapshot | undefined = snapshots.get(tunnel.id);
      if (snapshot === undefined) { continue; }
      if (snapshot.lastHandshakeAt > 0 && snapshot.lastHandshakeAt !== tunnel.lastHandshakeAt) {
        tunnel.lastHandshakeAt = snapshot.lastHandshakeAt;
        tunnel.handshakeAgeMs = Math.max(0, Date.now() - snapshot.lastHandshakeAt);
      }
      this.applyTunnelSnapshot(tunnel, snapshot);
    }
  }

  // 把单隧道核心快照投影到 UI：核心 phase 直接映射；ready 清除错误快照；
  // 非 ready 相位携带 lastError 时写入脱敏错误快照（行尾感叹号与错误弹窗的数据源）。
  // 快照缺 phase 时保持既有相位，避免旧格式核心把已连接相位打回连接中。
  private applyTunnelSnapshot(tunnel: WireGuardTunnelState, snapshot: SessionTunnelSnapshot): void {
    if (snapshot.phase.length > 0) {
      const mapped: string = this.phaseText(snapshot.phase);
      tunnel.connectionPhase = mapped;
      tunnel.connected = mapped === 'connected';
      if (mapped === 'connected') {
        tunnel.clearError();
      }
    }
    if (tunnel.connected || snapshot.lastError.length === 0) { return; }
    tunnel.connectionError = AppErrorReporter.connectionMessage('WireGuard', snapshot.lastError);
    tunnel.connectionErrorDetail = AppErrorReporter.safeDetail(snapshot.lastError);
    tunnel.connectionErrorTitle = '连接失败';
    tunnel.connectionErrorShowStack = true;
  }

  private canEdit(id?: string): boolean {
    const state: AppState | undefined = this.state;
    const tunnel: WireGuardTunnelState | undefined = id === undefined ? undefined :
      state?.wireGuard.tunnels.find((item: WireGuardTunnelState): boolean => item.id === id);
    const lockedBySession: boolean = state?.wireGuard.connectionEnabled === true &&
      (id === undefined || tunnel === undefined || tunnel.selected);
    if (state === undefined || state.connectionBusy || state.wireGuard.configLoading || lockedBySession) {
      // 操作前置条件不满足属于预期配置提示。
      throw new WireGuardConfigError('请先断开 WireGuard 并等待操作完成');
    }
    return true;
  }

  // 新增与导入落库在连接期允许执行（设置页横幅承诺“只能添加隧道”）；
  // 仅忙碌与配置加载期拒绝。
  private canAdd(): boolean {
    const state: AppState | undefined = this.state;
    if (state === undefined || state.connectionBusy || state.wireGuard.configLoading) {
      throw new WireGuardConfigError('请等待当前操作完成');
    }
    return true;
  }

  // 单条编辑器保存：库内只有一条就地更新，否则新建。
  async saveConfig(config: WireGuardConfig, name: string = '',
    metric: number = WIREGUARD_DEFAULT_METRIC): Promise<void> {
    const owner: number = this.lifetime;
    const task: Promise<void> = WireGuardController.creationQueue.then(async (): Promise<void> => {
      if (owner !== this.lifetime || this.repository === undefined) { config.clearSecrets(); return; }
      await this.saveSingleConfig(config, name, metric);
    });
    WireGuardController.creationQueue = task.then((): void => {}, (): void => {});
    return task;
  }

  // 兼容单配置入口也与多配置创建共用屏障，避免两个免费首条同时落库。
  private async saveSingleConfig(config: WireGuardConfig, name: string,
    metric: number): Promise<void> {
    this.canEdit();
    const state: AppState = this.state!;
    state.wireGuard.configLoading = true;
    try {
      const tunnel: WireGuardTunnel = await this.repository!.upsertSingle(config, name);
      await this.refresh();
      state.wireGuard.connectionError = '';
      state.wireGuard.connectionErrorDetail = '';
      state.wireGuard.connectionPhase = 'disconnected';
      hilog.info(0, 'WireGuardConfig', 'WIREGUARD_CONFIG SAVED|source=manual');
      OperationLog.info('WireGuard configuration saved manually');
      // 新建记录的 revision 为 1，兼容入口更新已有记录时会递增。
      this.onTunnelSaved(tunnel.revision === 1 ? '添加隧道成功' : '编辑隧道信息成功');
    } catch (error) {
      OperationLog.error('WireGuard configuration save failed', error);
      throw error as Error;
    } finally {
      config.clearSecrets();
      state.wireGuard.configLoading = false;
    }
  }

  // 新增隧道：连接期一律未选中（不入当前会话，首页勾选触发整体重连），
  // 未连接时沿用请求值。首页允许全不选，新建隧道默认选中由调用方传入。
  async addTunnel(config: WireGuardConfig, name: string,
    metric: number = WIREGUARD_DEFAULT_METRIC, selected: boolean = true): Promise<string> {
    const owner: number = this.lifetime;
    const task: Promise<string> = WireGuardController.creationQueue.then(async (): Promise<string> => {
      if (owner !== this.lifetime || this.repository === undefined) { config.clearSecrets(); return ''; }
      return this.createEntitledTunnel(config, name, metric, selected);
    });
    WireGuardController.creationQueue = task.then((): void => {}, (): void => {});
    return task;
  }

  // 写入前重新核对宿主，避免在页面关闭后创建配置。
  private async createEntitledTunnel(config: WireGuardConfig, name: string,
    metric: number, selected: boolean): Promise<string> {
    try {
      if (!await this.ensureCanAddChannel()) { config.clearSecrets(); return ''; }
      // 编辑器或导入名称窗可在支付期间取消；已清空的草稿不能再落库。
      if (!config.hasSecrets()) { return ''; }
      this.canAdd();
    } catch (error) {
      config.clearSecrets();
      throw error as Error;
    }
    const state: AppState = this.state!;
    const effectiveSelected: boolean = state.wireGuard.connectionEnabled ? false : selected;
    state.wireGuard.configLoading = true;
    let keepDraft: boolean = false;
    try {
      const tunnel: WireGuardTunnel = await this.repository!.create(config, name, metric, effectiveSelected);
      await this.refresh();
      hilog.info(0, 'WireGuardConfig', 'WIREGUARD_TUNNEL CREATED');
      OperationLog.info('WireGuard tunnel created');
      this.onTunnelSaved('添加隧道成功');
      return tunnel.id;
    } catch (error) {
      // 重名只需改名重试，导入配置无需重新选择文件。
      keepDraft = error instanceof WireGuardDuplicateNameError;
      if (!keepDraft) {
        OperationLog.error('WireGuard tunnel create failed', error);
      }
      throw error as Error;
    } finally {
      if (!keepDraft) {
        config.clearSecrets();
      }
      state.wireGuard.configLoading = false;
    }
  }

  // 编辑必须带 revision；并发修改会被仓储拒绝而不是互相覆盖。
  async updateTunnel(id: string, expectedRevision: number, config: WireGuardConfig, name: string,
    metric: number): Promise<void> {
    this.canEdit(id);
    const state: AppState = this.state!;
    state.wireGuard.configLoading = true;
    try {
      await this.repository!.update(id, expectedRevision, config, name, metric);
      await this.refresh();
      hilog.info(0, 'WireGuardConfig', 'WIREGUARD_TUNNEL UPDATED');
      OperationLog.info('WireGuard tunnel updated');
      this.onTunnelSaved('编辑隧道信息成功');
    } catch (error) {
      OperationLog.error('WireGuard tunnel update failed', error);
      throw error as Error;
    } finally {
      config.clearSecrets();
      state.wireGuard.configLoading = false;
    }
  }

  async removeTunnel(id: string): Promise<void> {
    this.canEdit(id);
    const state: AppState = this.state!;
    state.wireGuard.configLoading = true;
    try {
      await this.repository!.remove(id);
      await this.refresh();
      hilog.info(0, 'WireGuardConfig', 'WIREGUARD_TUNNEL REMOVED');
      OperationLog.info('WireGuard tunnel removed');
      this.onTunnelSaved('删除隧道成功');
    } catch (error) {
      OperationLog.error('WireGuard tunnel removal failed', error);
      throw error as Error;
    } finally {
      state.wireGuard.configLoading = false;
    }
  }

  // 多选批量删除：一次校验后整体落库，再统一刷新；任何一条失败即整体回滚。
  async removeTunnels(ids: string[]): Promise<void> {
    if (ids.length === 0) { return; }
    for (const id of ids) { this.canEdit(id); }
    const state: AppState = this.state!;
    state.wireGuard.configLoading = true;
    try {
      await this.repository!.removeMany(ids);
      await this.refresh();
      hilog.info(0, 'WireGuardConfig', 'WIREGUARD_TUNNEL REMOVED_BATCH|count=%{public}d', ids.length);
      OperationLog.info(`WireGuard tunnels removed (${ids.length})`);
      this.onTunnelSaved('删除隧道成功');
    } catch (error) {
      OperationLog.error('WireGuard tunnel batch removal failed', error);
      throw error as Error;
    } finally {
      state.wireGuard.configLoading = false;
    }
  }

  // 首页勾选：连接期间允许改选并触发整体重连；启动中改选取消当次启动并按
  // 新选择重启（启动期间勾选项保持可用）；连接中全不选保存
  // 空选择并直接停连接（开关随 0 选择自动禁用）。未连接时沿用直接落库路径。
  async setSelectedIds(ids: string[]): Promise<void> {
    ids = ids.slice();
    const selectionOwner: number = ++this.selectionGateGeneration;
    const owner: number = this.lifetime;
    // 运行中改选触发重连前先校验目标配置。
    if (((this.state?.wireGuard.connectionEnabled || this.starting) && ids.length > 1 &&
      !await this.ensureConnectionAllowed(ids)) || owner !== this.lifetime ||
      selectionOwner !== this.selectionGateGeneration) { return; }
    const state: AppState | undefined = this.state;
    if (state === undefined || state.wireGuard.configLoading || state.wireGuard.stopInProgress ||
        state.protocolSwitchBusy) {
      throw new WireGuardConfigError('请等待当前操作完成');
    }
    // 启动中改选：整体失效当次启动链，随后按未连接路径落库并按需重启。
    const resumingStart: boolean = state.connectionBusy && this.starting;
    if (state.connectionBusy) {
      if (!this.starting) { throw new WireGuardConfigError('请等待当前操作完成'); }
      this.cancelStart();
    }
    if (state.wireGuard.connectionEnabled) {
      if (ids.length === 0) {
        state.wireGuard.selectionSaving = true;
        try {
          await this.repository!.setSelection(ids);
          await this.refresh();
          hilog.info(0, 'WireGuardConfig', 'WIREGUARD_SELECTION SAVED|count=0|stop=true');
          OperationLog.info('WireGuard selection cleared; connection stopped');
        } catch (error) {
          OperationLog.error('WireGuard selection save failed', error);
          throw error as Error;
        } finally {
          state.wireGuard.selectionSaving = false;
        }
        this.setConnectionEnabled(false);
        return;
      }
      await this.repository!.setSelection(ids);
      await this.refresh();
      hilog.info(0, 'WireGuardConfig', 'WIREGUARD_SELECTION SAVED|count=%{public}d|reconnect=true', ids.length);
      const selected: WireGuardTunnelState[] = state.wireGuard.selectedTunnels();
      if (ids.length === 1 && selected.length === 1 && selected[0].id === ids[0] &&
        state.wireGuard.connectionPhase === 'connected') {
        this.stopCompletion = this.stopInternal(++this.reselectionGeneration);
      } else {
        this.restartWithSelection();
      }
      return;
    }
    state.wireGuard.selectionSaving = true;
    try {
      await this.repository!.setSelection(ids);
      await this.refresh();
      hilog.info(0, 'WireGuardConfig', 'WIREGUARD_SELECTION SAVED|count=%{public}d', ids.length);
      // 全部取消时也作废尚未进入启动流程的旧连接请求。
      if (ids.length === 0 && this.connectionGatePending) { this.setConnectionEnabled(false); }
      if (resumingStart && ids.length > 0) {
        // 启动中改选：按新选择重新发起连接，等效用户重开开关。
        this.start();
      }
    } catch (error) {
      OperationLog.error('WireGuard selection save failed', error);
      throw error as Error;
    } finally {
      state.wireGuard.selectionSaving = false;
    }
  }

  // 连接中改选：先整体断开，收口后再按新选择启动；用户手动开关连接会
  // 使未完成的重连意图失效（代次不匹配即放弃）。
  private restartWithSelection(): void {
    const state: AppState | undefined = this.state;
    if (state === undefined) { return; }
    const generation: number = ++this.reselectionGeneration;
    OperationLog.info('WireGuard reselection reconnect requested');
    this.stop();
    this.stopCompletion.then((): void => {
      if (this.state !== state || generation !== this.reselectionGeneration || state.connectionBusy ||
          state.wireGuard.connectionPhase !== 'disconnected') {
        return;
      }
      this.start();
    });
  }

  async setDefaultDnsTunnel(id: string): Promise<void> {
    const state: AppState | undefined = this.state;
    if (state === undefined || state.connectionBusy || state.wireGuard.configLoading ||
        state.wireGuard.connectionEnabled) {
      throw new WireGuardConfigError('请先断开 WireGuard 再修改 DNS 设置');
    }
    await this.repository!.setDefaultDns(id);
    await this.refresh();
  }

  // 导入第一步：选择并解析 .conf 文件，只返回草稿不落库。
  // 解析成功的草稿由控制器托管；名称必填由 UI 在解析成功后通过名称弹窗
  // 收集，再交给 confirmImport 落库。取消、失效与窗口关闭路径的密钥清理
  // 全部收敛在控制器内，UI 只负责弹窗展示。
  async importConfigDraft(uri: string = ''): Promise<WireGuardConfig | undefined> {
    const context: common.UIAbilityContext | undefined = this.context;
    if (context === undefined) { return undefined; }
    const owner: number = ++this.importGeneration;
    if (!await this.ensureCanAddChannel() || this.context !== context || owner !== this.importGeneration) {
      return undefined;
    }
    this.canAdd();
    let config: WireGuardConfig | undefined;
    try {
      config = uri.length > 0 ? readWireGuardConfigFile(uri) : await selectWireGuardConfig(context);
      if (this.context !== context || owner !== this.importGeneration) {
        config?.clearSecrets();
        return undefined;
      }
      if (config === undefined) {
        hilog.info(0, 'WireGuardConfig', 'WIREGUARD_CONFIG CANCELLED|source=picker');
        return undefined;
      }
      this.importDraft = config;
      hilog.info(0, 'WireGuardConfig', 'WIREGUARD_CONFIG PARSED|source=picker');
      return config;
    } catch (error) {
      hilog.info(0, 'WireGuardConfig', 'WIREGUARD_CONFIG REJECTED|source=picker');
      OperationLog.error('WireGuard configuration import failed', error);
      throw error as Error;
    }
  }

  // 导入第二步：用托管草稿落库。仓储写入失败时 addTunnel 已清空草稿密钥，
  // 此时释放托管，让重试得到明确的失效提示，而不是静默保存空私钥配置；
  // 前置条件拒绝或名称重复时保留托管，弹窗重试仍然有效。
  async confirmImport(name: string): Promise<void> {
    const draft: WireGuardConfig | undefined = this.importDraft;
    if (draft === undefined) {
      throw new WireGuardConfigError('导入会话已失效，请重新选择配置文件');
    }
    try {
      await this.addTunnel(draft, name);
      this.importDraft = undefined;
    } catch (error) {
      if (!draft.hasSecrets()) {
        this.importDraft = undefined;
      }
      throw error as Error;
    }
  }

  // 导入取消：立即清理托管草稿中的私钥与预共享密钥。
  cancelImport(): void {
    this.importGeneration++;
    const draft: WireGuardConfig | undefined = this.importDraft;
    this.importDraft = undefined;
    if (draft !== undefined) {
      draft.clearSecrets();
    }
  }

  detach(): void {
    this.lifetime++;
    this.connectionGateGeneration++;
    this.connectionGatePending = false;
    this.selectionGateGeneration++;
    this.transitionGeneration++;
    this.operationDeadline.cancel();
    this.starting = false;
    this.stopResultPolling();
    this.stopRetryTicker();
    this.supervisor.stopAll();
    // 窗口关闭时导入名称弹窗可能仍开着，托管草稿随控制器一起清理密钥。
    this.cancelImport();
    this.context = undefined;
    this.state = undefined;
    this.repository = undefined;
    this.onConfigChanged = (): void => {};
    this.onTunnelSaved = (): void => {};
  }

  setConnectionEnabled(enabled: boolean): Promise<void> {
    // 手动开关连接使未完成的改选重连意图失效。
    this.reselectionGeneration++;
    if (enabled) {
      return this.start();
    }
    this.connectionGateGeneration++;
    this.connectionGatePending = false;
    if (this.state === undefined || this.state.wireGuard.connectionEnabled ||
        this.state.wireGuard.connectionPhase !== 'error') {
      this.stop();
    }
    return Promise.resolve();
  }

  // UI 打开前与最终创建前共用仓储额度查询，查询返回的秘密立即清理。
  async ensureCanAddChannel(): Promise<boolean> {
    const repository: WireGuardRepository | undefined = this.repository;
    const owner: number = this.lifetime;
    if (repository === undefined) { return false; }
    const tunnels: WireGuardTunnel[] = await repository.list();
    tunnels.forEach((tunnel: WireGuardTunnel): void => tunnel.clearSecrets());
    return owner === this.lifetime && repository === this.repository;
  }

  // 核对仓储中的选择；异步刷新期间的改选须用最新快照重新检查。
  async ensureConnectionAllowed(ids?: string[]): Promise<boolean> {
    ids = ids?.slice();
    const repository: WireGuardRepository | undefined = this.repository;
    const owner: number = this.lifetime;
    if (repository === undefined) { return false; }
    const tunnels: WireGuardTunnel[] = await repository.list();
    const allIds: string[] = tunnels.map((tunnel: WireGuardTunnel): string => tunnel.id);
    const selectedIds: string[] = ids ?? tunnels.filter((tunnel: WireGuardTunnel): boolean => tunnel.selected)
      .map((tunnel: WireGuardTunnel): string => tunnel.id);
    tunnels.forEach((tunnel: WireGuardTunnel): void => tunnel.clearSecrets());
    if (owner !== this.lifetime || repository !== this.repository) { return false; }
    const allowed: boolean = VpnChannelPolicy.allowsConnection(allIds, selectedIds);
    if (!allowed || owner !== this.lifetime || repository !== this.repository) { return false; }
    const current: WireGuardTunnel[] = await repository.list();
    const currentIds: string[] = current.map((tunnel: WireGuardTunnel): string => tunnel.id);
    const currentSelected: string[] = ids ?? current.filter((tunnel: WireGuardTunnel): boolean => tunnel.selected)
      .map((tunnel: WireGuardTunnel): string => tunnel.id);
    current.forEach((tunnel: WireGuardTunnel): void => tunnel.clearSecrets());
    if (owner !== this.lifetime || repository !== this.repository) { return false; }
    return allIds.join(',') === currentIds.join(',') && selectedIds.join(',') === currentSelected.join(',') ?
      true : this.ensureConnectionAllowed(ids);
  }

  // 桌面卡片和主窗口共用启动及配置校验。
  startFromDesktop(rejected: () => void, isCurrent: () => boolean): void { this.start(rejected, isCurrent); }

  // 启动和改选重连都校验配置；关闭开关作废尚未完成的启动请求。
  private start(rejected?: () => void, isCurrent?: () => boolean): Promise<void> {
    if (this.connectionGatePending || this.state?.wireGuard.connectionEnabled) { rejected?.(); return Promise.resolve(); }
    const generation: number = ++this.connectionGateGeneration;
    this.connectionGatePending = true;
    return this.ensureConnectionAllowed().then((allowed: boolean): Promise<void> => {
      if (generation !== this.connectionGateGeneration || isCurrent?.() === false) { return Promise.resolve(); }
      if (allowed) { return this.startSelected(rejected, isCurrent); }
      rejected?.();
      return Promise.resolve();
    }).catch((error: Error): void => {
      if (generation === this.connectionGateGeneration && isCurrent?.() !== false) {
        rejected?.();
        AppErrorReporter.report('操作失败', error, '操作失败', false);
      }
    }).finally((): void => {
      if (generation === this.connectionGateGeneration) { this.connectionGatePending = false; }
    });
  }

  private startSelected(rejected?: () => void, isCurrent?: () => boolean): Promise<void> {
    const generation: number = this.transitionGeneration;
    const context: common.UIAbilityContext | undefined = this.context;
    // 权限等待不启动引擎或预算；取消和离页均使迟到许可失效。
    if (context === undefined || this.state === undefined || this.state.connectionBusy ||
      this.state.wireGuard.connectionEnabled || this.state.wireGuard.configLoading ||
      !this.state.wireGuard.configured) { rejected?.(); return Promise.resolve(); }
    return VpnAuthorization.ensure().then((): void => {
      if (generation === this.transitionGeneration && this.context === context && isCurrent?.() !== false) {
        this.startAuthorized();
        if (!this.state?.wireGuard.connectionEnabled) { rejected?.(); }
      }
    }).catch((error: Error): void => {
      if (generation === this.transitionGeneration && this.context === context && isCurrent?.() !== false) {
        rejected?.();
        AppErrorReporter.report('操作失败', error, '操作失败', false);
      }
    });
  }

  // 仅在系统已授予 VPN 权限后开始连接计时与隧道准备。
  private startAuthorized(extensionStopped: boolean = false): void {
    const context: common.UIAbilityContext | undefined = this.context;
    const state: AppState | undefined = this.state;
    if (context === undefined || state === undefined || state.connectionBusy || state.wireGuard.configLoading ||
        !state.wireGuard.configured) {
      return;
    }
    const selected: WireGuardTunnelState[] = state.wireGuard.selectedTunnels();
    if (selected.length === 0) {
      AppErrorReporter.report('请至少选择一条 WireGuard 隧道', new WireGuardConfigError('empty selection'), '操作失败', false);
      return;
    }
    state.connectionBusy = true;
    state.wireGuard.connectionEnabled = true;
    state.wireGuard.connectionPhase = 'connecting';
    state.wireGuard.connectionError = '';
    state.wireGuard.connectionErrorDetail = '';
    this.starting = true;
    const selectedIds: string[] = selected.map((tunnel: WireGuardTunnelState): string => tunnel.id);
    this.supervisor = new WireGuardTunnelSupervisor();
    this.supervisor.attach(selectedIds, Date.now());
    this.startRetryTicker();
    for (let index: number = 0; index < state.wireGuard.tunnels.length; index++) {
      const tunnel: WireGuardTunnelState = state.wireGuard.tunnels[index];
      tunnel.connectionEnabled = tunnel.selected;
      tunnel.connectionPhase = tunnel.selected ? 'connecting' : 'disconnected';
      tunnel.connected = false;
      tunnel.clearError();
    }
    OperationLog.info('WireGuard connection requested');
    OperationLog.info(`WireGuard selected tunnel count: ${selected.length}`);
    const generation: number = ++this.transitionGeneration;
    const startupRequest: string = `${Date.now()}-${generation}`;
    this.operationDeadline.start(CONNECTION_TIMEOUT_MS, (): void => {
      if (generation !== this.transitionGeneration || this.state !== state) { return; }
      this.fail('WireGuard connection timeout', `CONNECTION_TIMEOUT protocol=WireGuard timeout_ms=${CONNECTION_TIMEOUT_MS}`);
      this.cleanup = vpnExtension.stopVpnExtensionAbility(this.want());
      this.cleanup.catch((error: Error): void => OperationLog.error('Timed out WireGuard cleanup failed', error));
    });
    this.removeResult();
    this.cleanup.catch((): Promise<void> => vpnExtension.stopVpnExtensionAbility(this.want())).then((): Promise<void> => {
      if (extensionStopped || generation !== this.transitionGeneration || this.state !== state) { return Promise.resolve(); }
      return vpnExtension.stopVpnExtensionAbility(this.want()).catch((): void => {});
    }).then((): Promise<void> => {
      if (generation !== this.transitionGeneration || this.state !== state) { return Promise.resolve(); }
      return vpnExtension.startVpnExtensionAbility(this.want(startupRequest));
    }).then((): void => {
      if (generation !== this.transitionGeneration || this.state !== state) { return; }
      this.startResultPolling(generation, startupRequest);
    }).catch((error: Error): void => {
      if (this.state !== state || generation !== this.transitionGeneration) { return; }
      this.fail(error.message, error);
    });
  }

  private stop(): void {
    this.connectionGateGeneration++;
    this.connectionGatePending = false;
    // 断开收口信号：改选重连据此衔接新启动；重复调用直接复用既有收口。
    this.stopCompletion = this.stopInternal();
  }

  private stopInternal(scopeGeneration?: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      const state: AppState | undefined = this.state;
      if (state === undefined) {
        resolve();
        return;
      }
      // 启动中直接关闭开关：按“启动中取消”收口，不进入断开流程。
      if (this.starting) {
        this.cancelStart();
        resolve();
        return;
      }
      if (state.connectionBusy) {
        resolve();
        return;
      }
      state.connectionBusy = true;
      const wasEnabled: boolean = state.wireGuard.connectionEnabled;
      // 断开收尾标记：UI 据此禁用开关，避免与“启动中可取消”混淆。
      state.wireGuard.stopInProgress = true;
      const generation: number = ++this.transitionGeneration;
      this.operationDeadline.start(DISCONNECTION_TIMEOUT_MS, (): void => {
        if (generation !== this.transitionGeneration || this.state !== state) { return; }
        this.transitionGeneration++;
        state.connectionBusy = false;
        state.wireGuard.stopInProgress = false;
        state.wireGuard.connectionPhase = 'error';
        resolve();
        AppErrorReporter.reportConnection(state.wireGuard, 'WireGuard 停止失败，请重试',
          `DISCONNECTION_TIMEOUT protocol=WireGuard timeout_ms=${DISCONNECTION_TIMEOUT_MS}`, '断开连接失败');
      });
      state.wireGuard.connectionPhase = 'connecting';
      state.wireGuard.connectionError = '';
      state.wireGuard.connectionErrorDetail = '';
      for (let index: number = 0; index < state.wireGuard.tunnels.length; index++) {
        state.wireGuard.tunnels[index].connectionPhase = 'disconnecting';
      }
      OperationLog.info('WireGuard disconnect requested');
      this.stopResultPolling();
      // 断开即整体取消重试，监督器会拒绝迟到的到期与回调。
      this.stopRetryTicker();
      this.supervisor.stopAll();
      this.cleanup = vpnExtension.stopVpnExtensionAbility(this.want());
      this.cleanup.then((): void => {
        if (generation !== this.transitionGeneration || this.state !== state) { return; }
        this.operationDeadline.cancel();
        if (scopeGeneration !== undefined && scopeGeneration === this.reselectionGeneration &&
          !state.protocolSwitchBusy && this.context !== undefined && state.wireGuard.configured &&
          !state.wireGuard.configLoading && state.wireGuard.selectedTunnels().length > 0) {
          state.wireGuard.stopInProgress = false;
          state.connectionBusy = false;
          this.startAuthorized(true);
          return;
        }
        if (this.state !== undefined) {
          this.state.connectionBusy = false;
          this.state.wireGuard.connectionEnabled = false;
          this.state.wireGuard.connectionPhase = 'disconnected';
          this.state.wireGuard.connectionError = '';
          this.state.wireGuard.connectionErrorDetail = '';
          this.resetTunnelRuntime(this.state.wireGuard);
        }
        OperationLog.info('WireGuard disconnected');
      }).catch((error: Error): void => {
        if (this.state !== state || generation !== this.transitionGeneration) { return; }
        this.operationDeadline.cancel();
        state.connectionBusy = false;
        state.wireGuard.connectionEnabled = wasEnabled;
        state.wireGuard.connectionPhase = 'error';
        AppErrorReporter.reportConnection(state.wireGuard, 'WireGuard 停止失败，请重试', error, '断开连接失败');
      }).finally((): void => {
        if (generation === this.transitionGeneration) { state.wireGuard.stopInProgress = false; }
        resolve();
      });
    });
  }

  // 启动中取消：用户在 connecting 阶段直接关闭开关。整体失效启动链的
  // 迟到回调（各 then 均校验代次），停止 Extension 与本地重试机械，并把
  // 开关打回未启动。
  private cancelStart(): void {
    const state: AppState | undefined = this.state;
    this.transitionGeneration++;
    this.operationDeadline.cancel();
    this.stopResultPolling();
    this.stopRetryTicker();
    this.supervisor.stopAll();
    this.starting = false;
    if (state === undefined) { return; }
    state.connectionBusy = false;
    state.wireGuard.stopInProgress = false;
    state.wireGuard.connectionEnabled = false;
    state.wireGuard.connectionPhase = 'disconnected';
    state.wireGuard.connectionError = '';
    state.wireGuard.connectionErrorDetail = '';
    this.resetTunnelRuntime(state.wireGuard);
    OperationLog.info('WireGuard connection cancelled during start');
    this.cleanup = vpnExtension.stopVpnExtensionAbility(this.want());
    this.cleanup.catch((error: Error): void => OperationLog.error('Cancelled WireGuard cleanup failed', error));
  }

  private resetTunnelRuntime(wireGuard: WireGuardState): void {
    for (let index: number = 0; index < wireGuard.tunnels.length; index++) {
      const tunnel: WireGuardTunnelState = wireGuard.tunnels[index];
      tunnel.connectionEnabled = false;
      tunnel.connectionPhase = 'disconnected';
      tunnel.connected = false;
      tunnel.lastHandshakeAt = 0;
      tunnel.handshakeAgeMs = 0;
      tunnel.statusStale = false;
      tunnel.clearError();
    }
  }

  stopForModeSwitch(): void {
    this.stop();
  }

  // 配置变化后替换活跃 Extension；同一已授权会话内不重复请求 VPN 授权。
  async reconnectActiveScope(): Promise<void> {
    const state: AppState | undefined = this.state;
    if (state === undefined || state.connectionBusy || state.wireGuard.stopInProgress ||
        state.protocolSwitchBusy || state.wireGuard.configLoading ||
        !state.wireGuard.connectionEnabled || state.wireGuard.connectionPhase !== 'connected' ||
        state.wireGuard.selectedTunnels().length === 0) { return; }
    const generation: number = ++this.reselectionGeneration;
    this.stopCompletion = this.stopInternal(generation);
    await this.stopCompletion;
  }

  private want(startupRequest: string = ''): Want {
    const parameters: Record<string, Object> = {
      'tunnelMode': 'wireguard',
      'resultFile': VPN_RESULT_FILE
    } as Record<string, Object>;
    if (startupRequest.length > 0) {
      parameters['wireGuardStartupRequest'] = startupRequest;
    }
    return {
      deviceId: '',
      bundleName: BUNDLE_NAME,
      abilityName: VPN_ABILITY_NAME,
      parameters: parameters
    };
  }

  // 进度帧只更新隧道行，最终结果负责结束启动。
  private startResultPolling(generation: number, startupRequest: string): void {
    this.stopResultPolling();
    this.resultPollAttempts = 0;
    let previousProgress: string = '';
    this.resultPollTimer = setInterval((): void => {
      if (generation !== this.transitionGeneration || this.state === undefined) { return; }
      this.resultPollAttempts++;
      try {
        const result: string = fileIo.readTextSync(this.resultPath());
        if (result.startsWith('PROGRESS|mode=wireguard|') && result.endsWith(`|request=${startupRequest}`) &&
            result !== previousProgress) {
          previousProgress = result;
          const wireGuard: WireGuardState = this.state.wireGuard;
          this.applyTunnelSnapshots(wireGuard, result);
          // 更新数组引用以触发首页列表重新计算各行的状态。
          wireGuard.tunnels = wireGuard.tunnels.slice();
        }
        if (result.startsWith('PASS|mode=wireguard|')) {
          this.operationDeadline.cancel();
          this.stopResultPolling();
          this.starting = false;
          if (this.state !== undefined) {
            this.state.connectionBusy = false;
            this.state.wireGuard.connectionEnabled = true;
            this.state.wireGuard.connectionPhase = 'connected';
            this.state.wireGuard.connectionError = '';
            this.state.wireGuard.connectionErrorDetail = '';
            this.applyHandshake(this.state.wireGuard, result);
            this.state.wireGuard.tunnels = this.state.wireGuard.tunnels.slice();
          }
          OperationLog.info('WireGuard connected');
          return;
        }
        if (result.startsWith('FAIL|mode=wireguard|')) {
          this.stopResultPolling();
          const marker: string = '|detail=';
          const offset: number = result.indexOf(marker);
          this.fail(offset >= 0 ? result.substring(offset + marker.length) : 'WireGuard 启动失败');
          return;
        }
      } catch (_) {
      }
      if (this.resultPollAttempts >= RESULT_POLL_MAX_ATTEMPTS) {
        this.stopResultPolling();
        this.fail('WireGuard 握手超时');
      }
    }, RESULT_POLL_INTERVAL_MS);
  }

  // 握手时间是核心上报的绝对时间戳，不用轮询时间伪造。
  // 多隧道会话的 PASS 结果内嵌会话快照 JSON；优先按快照逐隧道回填，
  // 旧单隧道格式仍使用 handshakeAgeMs 标记。
  private applyHandshake(wireGuard: WireGuardState, result: string): void {
    const marker: string = 'handshakeAgeMs=';
    const index: number = result.indexOf(marker);
    let age: number = -1;
    if (index >= 0) {
      const end: number = result.indexOf('|', index + marker.length);
      age = Number.parseInt(result.substring(index + marker.length, end < 0 ? result.length : end));
    }
    const handshakeAt: number = Number.isSafeInteger(age) && age >= 0 ? Date.now() - age : Date.now();
    const snapshots: Map<string, SessionTunnelSnapshot> = this.parseSessionSnapshot(result);
    for (let cursor: number = 0; cursor < wireGuard.tunnels.length; cursor++) {
      const tunnel: WireGuardTunnelState = wireGuard.tunnels[cursor];
      if (!tunnel.selected) { continue; }
      tunnel.connectionEnabled = true;
      const snapshot: SessionTunnelSnapshot | undefined = snapshots.get(tunnel.id);
      if (snapshot !== undefined) {
        // 快照路径：相位/错误/握手时间均以核心上报为准。
        this.applyTunnelSnapshot(tunnel, snapshot);
        if (snapshot.lastHandshakeAt > 0) {
          tunnel.lastHandshakeAt = snapshot.lastHandshakeAt;
          tunnel.handshakeAgeMs = Date.now() - snapshot.lastHandshakeAt;
        } else if (Number.isSafeInteger(age) && age >= 0) {
          tunnel.lastHandshakeAt = handshakeAt;
          tunnel.handshakeAgeMs = age;
        }
        if (tunnel.connected) {
          this.supervisor.markReady(tunnel.id, tunnel.lastHandshakeAt > 0 ? tunnel.lastHandshakeAt : handshakeAt);
        }
      } else {
        // 旧格式无快照：保持整体 PASS 语义，全部选中隧道按已连接处理。
        tunnel.connectionPhase = 'connected';
        tunnel.connected = true;
        if (Number.isSafeInteger(age) && age >= 0) {
          tunnel.lastHandshakeAt = handshakeAt;
          tunnel.handshakeAgeMs = age;
        }
        this.supervisor.markReady(tunnel.id, tunnel.lastHandshakeAt > 0 ? tunnel.lastHandshakeAt : handshakeAt);
      }
    }
  }

  // 会话快照里的 lastHandshakeAt 是核心上报的 UnixMilli 毫秒时间戳，按隧道 ID 直接回填。
  private parseSessionSnapshot(result: string): Map<string, SessionTunnelSnapshot> {
    const snapshots: Map<string, SessionTunnelSnapshot> = new Map();
    const modeMarker: string = 'mode=wireguard|';
    const tunnelMarker: string = '|tunnels=';
    const modeIndex: number = result.indexOf(modeMarker);
    const tunnelIndex: number = result.indexOf(tunnelMarker, modeIndex);
    if (modeIndex < 0 || tunnelIndex <= modeIndex) { return snapshots; }
    try {
      const snapshotStart: number = modeIndex + modeMarker.length;
      const parsed: Record<string, Object> =
        JSON.parse(result.substring(snapshotStart, tunnelIndex)) as Record<string, Object>;
      const entries: Object[] = parsed['tunnels'] as Object[];
      for (let cursor: number = 0; cursor < entries.length; cursor++) {
        const entry: Record<string, Object> = entries[cursor] as Record<string, Object>;
        const id: string = entry['id'] as string;
        if (typeof id !== 'string' || id.length === 0) { continue; }
        const snapshot: SessionTunnelSnapshot = new SessionTunnelSnapshot();
        snapshot.id = id;
        const phase: Object | undefined = entry['phase'];
        if (typeof phase === 'string') { snapshot.phase = phase; }
        const lastError: Object | undefined = entry['lastError'];
        if (typeof lastError === 'string') { snapshot.lastError = lastError; }
        const seconds: number = Number(entry['lastHandshakeAt']);
        if (Number.isSafeInteger(seconds) && seconds > 0) { snapshot.lastHandshakeAt = seconds; }
        snapshots.set(id, snapshot);
      }
    } catch (_) {
      // 快照缺失或损坏时保持旧值，不伪造握手时间或错误快照。
    }
    return snapshots;
  }

  private phaseText(state: string): string {
    if (state === 'ready') { return 'connected'; }
    if (state === 'retrying') { return 'retrying'; }
    if (state === 'configError') { return 'configError'; }
    if (state === 'stopped') { return 'disconnected'; }
    return 'connecting';
  }

  // 退避重试只在 UI 可见连接期间推进；断开后整体取消，迟到回调被监督器拒绝。
  private startRetryTicker(): void {
    this.stopRetryTicker();
    this.retryTimer = setInterval((): void => {
      const state: AppState | undefined = this.state;
      if (state === undefined || !state.wireGuard.connectionEnabled) { return; }
      const due: string[] = this.supervisor.due(Date.now());
      for (let index: number = 0; index < due.length; index++) {
        this.supervisor.markRetried(due[index]);
        const runtime = this.supervisor.get(due[index]);
        OperationLog.info(`WireGuard tunnel retry started attempt=${runtime !== undefined ? runtime.attempt : 0}`);
      }
      if (due.length > 0) {
        OperationLog.info(`WireGuard retry batch size=${due.length}`);
      }
    }, RETRY_TICK_MS);
  }

  private stopRetryTicker(): void {
    if (this.retryTimer >= 0) {
      clearInterval(this.retryTimer);
      this.retryTimer = -1;
    }
  }

  private stopResultPolling(): void {
    if (this.resultPollTimer >= 0) {
      clearInterval(this.resultPollTimer);
      this.resultPollTimer = -1;
    }
    this.resultPollAttempts = 0;
  }

  private resultPath(): string {
    return `${this.context!.filesDir}/${VPN_RESULT_FILE}`;
  }

  private removeResult(): void {
    try {
      fileIo.unlinkSync(this.resultPath());
    } catch (_) {
    }
  }

  private fail(detail: string, original: Object = detail): void {
    if (this.state === undefined) { return; }
    this.operationDeadline.cancel();
    this.starting = false;
    this.transitionGeneration++;
    this.stopResultPolling();
    this.stopRetryTicker();
    this.supervisor.stopAll();
    AppErrorReporter.reportConnection(this.state.wireGuard,
      AppErrorReporter.connectionMessage('WireGuard', detail), original);
    if (this.state !== undefined) {
      this.state.connectionBusy = false;
      this.state.wireGuard.connectionEnabled = false;
      this.state.wireGuard.connectionPhase = 'error';
      // 连接失败：复位相位但保留各隧道历史握手时间，并把格式化错误落到
      // 选中隧道行（首页直接显示“错误文本, 上次握手时间: …/NA”）。
      this.failTunnelRuntime(this.state.wireGuard, detail, original);
    }
  }

  // 失败收口的隧道行状态：相位复位、错误快照写入选中隧道；lastHandshakeAt
  // 保留（从未握手的隧道由状态文案显示 NA），与正常断开清零路径区分。
  private failTunnelRuntime(wireGuard: WireGuardState, detail: string, original: Object): void {
    const message: string = AppErrorReporter.connectionMessage('WireGuard', detail);
    const tunnels: WireGuardTunnelState[] = wireGuard.tunnels;
    if (tunnels === undefined) { return; }
    for (let index: number = 0; index < tunnels.length; index++) {
      const tunnel: WireGuardTunnelState = tunnels[index];
      tunnel.connectionEnabled = false;
      tunnel.connectionPhase = 'disconnected';
      tunnel.connected = false;
      tunnel.handshakeAgeMs = 0;
      tunnel.statusStale = false;
      if (tunnel.selected) {
        AppErrorReporter.snapshot(tunnel, message, original);
      } else {
        tunnel.clearError();
      }
    }
  }
}
