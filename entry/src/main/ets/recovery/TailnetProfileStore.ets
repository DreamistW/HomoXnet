import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  TAILNET_DATABASE_NAME,
  TAILNET_JSON_MIGRATION_ID,
  TAILNET_LEGACY_MIGRATION_ID,
  TAILNET_STATUS_MIGRATION_ID,
  TailnetExitRow,
  TailnetProfileRepositoryCore,
  TailnetProfileRow,
  TailnetSql,
  TailnetStatusRow,
  TailnetTransactional,
  openTailnetSession
} from './TailnetProfileRepository';

const DOMAIN = 0x0000;
const TAG = 'TailnetProfileStore';
const LEGACY_PROFILE_ID = 'legacy-default';
const LEGACY_PROFILE_NAME = 'Tailnet';
// 旧文件只作为迁移输入；迁移成功后改名保留审计，不再被当作数据源读取。
const PROFILE_FILE = 'tailnet-profiles.json';
const LEGACY_RECOVERY_FILE = 'tailnet-recovery.json';
const MIGRATED_SUFFIX = '.migrated';
const LEGACY_AUTHENTICATED_FILE = 'tailnet-authenticated';
const PROFILE_AUTHENTICATED_PREFIX = 'tailnet-profile-authenticated-';
const PROFILE_STATUS_PREFIX = 'tailnet-profile-status-';
const PRODUCT_STATUS_FILE = 'tailnet-product-status.json';
const AUTHORIZATION_EXPIRING_WINDOW_MS = 7 * 24 * 60 * 60 * 1000;
const AUTHORIZATION_STATES: string[] = ['valid', 'expiring', 'expired', 'loginRequired', 'unknown'];

// 旧快照字段投影所需的只读视图；与 TailnetRecoveryStore 的公开结构保持一致。
interface TailnetStatusPeerView {
  name: string;
  dnsName: string;
  ip: string;
  online: boolean;
  exitNodeOption: boolean;
  tags?: string[];
  accessIp?: string;
}

interface TailnetStatusView {
  keyExpiresAt?: number;
  traceId?: string;
  dnsName: string;
  account: string;
  peers: TailnetStatusPeerView[];
  updatedAt?: number;
}

export interface TailnetProfileRecovery {
  version: number;
  desired: boolean;
  stateDir: string;
  hostname: string;
  controlUrl: string;
  ips: string;
  routes: string;
  knownRoutes?: string;
  exitNodeAddress: string;
  resultFile: string;
  pendingConnectionTraceId?: string;
  acceptSubnetRoutes?: boolean;
  useTailnetDns?: boolean;
  allowLocalLanAccess?: boolean;
  recoveryGeneration: number;
  updatedAt: number;
}

export interface TailnetProfileRecord {
  profileId: string;
  displayName: string;
  recovery: TailnetProfileRecovery;
}

export interface TailnetProfileDocument {
  exitSelection?: TailnetProfileExit;
  schemaVersion: number;
  profiles: TailnetProfileRecord[];
  selectedProfileIds: string[];
  updatedAt: number;
}

// 出口与账号选择处于同一数据库事务，确认断开不会留下半更新状态。
export interface TailnetProfileExit {
  profileId: string;
  address: string;
  updatedAt: number;
}

const RECOVERY_KEYS: string[] = [
  'version', 'desired', 'stateDir', 'hostname', 'controlUrl', 'ips', 'routes', 'knownRoutes',
  'exitNodeAddress', 'resultFile', 'pendingConnectionTraceId', 'acceptSubnetRoutes', 'useTailnetDns',
  'allowLocalLanAccess', 'recoveryGeneration', 'updatedAt'
];

// 单进程账号镜像：界面和 Extension 需要同步读取，因此启动时把数据库投影到内存；
// 写操作同步更新镜像后再按队列异步落库，跨进程变化由 refresh() 定期读回。
// 未登记 Context 时保持纯内存模式，供主机测试和静态校验使用。
interface TailnetMirror {
  context: common.Context | undefined;
  ready: boolean;
  opening: Promise<void> | undefined;
  document: TailnetProfileDocument | undefined;
  // 数据库文档版本：只增不减，跨进程据此判断账号集合或勾选是否变化。
  version: number;
  statuses: Map<string, TailnetStatusRow>;
  authenticated: Map<string, boolean>;
  accountIds: Map<string, string>;
  stopped: Map<string, boolean>;
  // 数据库侧基线，用于只提交本次变化的行，避免覆盖其他进程刚写入的值。
  baseline: Map<string, string>;
  baselineExit: string;
  // 显式删除集合：只有 UI 主动删除的账号才会从数据库移除，
  // 防止并在初始化完成前的局部写入误删其他账号。
  pendingDeletes: Set<string>;
  pending: Promise<void>;
  lastError: string;
}

// 到期状态推进的待写项目，避免在 ArkTS 集合类型中内嵌对象字面类型。
interface TailnetAuthorizationExpiryUpdate {
  profileId: string;
  state: string;
  keyExpiresAt: number;
}

const mirrors: Map<string, TailnetMirror> = new Map();

function emptyMirror(): TailnetMirror {
  return {
    context: undefined, ready: false, opening: undefined, document: undefined, version: 0,
    statuses: new Map<string, TailnetStatusRow>(),
    authenticated: new Map<string, boolean>(),
    accountIds: new Map<string, string>(),
    stopped: new Map<string, boolean>(),
    baseline: new Map<string, string>(),
    baselineExit: '', pending: Promise.resolve(), lastError: '', pendingDeletes: new Set<string>()
  };
}

function mirrorFor(filesDir: string): TailnetMirror {
  let mirror: TailnetMirror | undefined = mirrors.get(filesDir);
  if (mirror === undefined) {
    mirror = emptyMirror();
    mirrors.set(filesDir, mirror);
  }
  return mirror;
}

// 行内容指纹：只包含受控字段，既用于差异写入，也用于断言不含凭据。
function fingerprint(profile: TailnetProfileRecord, selected: boolean): string {
  return JSON.stringify({
    profileId: profile.profileId,
    displayName: profile.displayName,
    selected: selected,
    recovery: TailnetProfileStore.projectRecovery(profile.recovery)
  });
}

function exitFingerprint(exit: TailnetProfileExit | undefined): string {
  return exit === undefined || exit.profileId.length === 0 ? '' : `${exit.profileId}|${exit.address}`;
}

function recoveryFromJson(raw: string): TailnetProfileRecovery {
  return JSON.parse(raw) as TailnetProfileRecovery;
}

// 账号数据与 WireGuard 配置共用同一加密 RDB 契约：账号、勾选集合、出口引用和到期状态
// 都写入系统加密库，普通文件不再承载账号档案。
export class TailnetProfileStore {
  static readonly PROFILES_CHANGED_EVENT: string = 'homoxnet-tailnet-profiles-changed';
  // 跨进程仅提示重新读取数据库，不在事件中携带账号或选择内容。
  static readonly SELECTION_CHANGED: string = 'com.dreamist.homoxnet_oh.TAILNET_SELECTION_CHANGED';
  // UI/Extension 启动时登记 Context；后续所有数据库访问都使用该模块 Context。
  static configure(context: common.Context): void {
    mirrorFor(context.filesDir).context = context;
  }

  // 首次使用前加载数据库；旧文件只在此处导入一次。
  static async initialize(filesDir: string): Promise<void> {
    const mirror: TailnetMirror = mirrorFor(filesDir);
    if (mirror.ready) { return; }
    if (mirror.opening === undefined) {
      mirror.opening = TailnetProfileStore.open(filesDir, mirror);
    }
    const pending: Promise<void> = mirror.opening;
    try {
      await pending;
    } catch (error) {
      mirror.opening = undefined;
      mirror.lastError = error instanceof Error ? error.message : 'unknown-error';
      hilog.error(DOMAIN, TAG, 'TAILNET_PROFILE_DB OPEN_FAILED|detail=%{public}s', mirror.lastError);
      throw error as Error;
    }
  }

  // 跨进程轮询入口：把其他进程写入的账号、勾选、出口与到期状态读入镜像。
  // 同一进程内尚无本地待写时直接读回；有排队写入时先落库再读，避免覆盖本地修改。
  static async refresh(filesDir: string): Promise<void> {
    const mirror: TailnetMirror = mirrorFor(filesDir);
    await TailnetProfileStore.initialize(filesDir);
    if (mirror.context === undefined) { return; }
    await mirror.pending.catch((): void => {
    });
    const session: TailnetTransactional = await openTailnetSession(mirror.context, TAILNET_DATABASE_NAME);
    const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
    const version: number = await core.documentVersion(session);
    if (version !== 0 && version === mirror.version && (mirror.document?.profiles.length ?? 0) > 0) {
      await TailnetProfileStore.refreshStatuses(session, core, mirror);
      await TailnetProfileStore.refreshAuthorizationExpiryStates(filesDir, mirror);
      return;
    }
    await TailnetProfileStore.reload(session, mirror);
    await TailnetProfileStore.refreshAuthorizationExpiryStates(filesDir, mirror);
  }

  // 等待本轮写入落库；测试与退出收尾使用，界面路径不阻塞。
  static async flush(filesDir: string): Promise<void> {
    await mirrorFor(filesDir).pending.catch((): void => {
    });
  }

  static loadDocument(filesDir: string): TailnetProfileDocument | undefined {
    return mirrorFor(filesDir).document;
  }

  static hasDocument(filesDir: string): boolean {
    return mirrorFor(filesDir).document !== undefined;
  }

  static loadDefaultRecovery(document: TailnetProfileDocument): TailnetProfileRecovery | undefined {
    const profile: TailnetProfileRecord | undefined =
      document.profiles.find((item: TailnetProfileRecord): boolean => item.profileId === LEGACY_PROFILE_ID);
    return profile === undefined ? undefined : TailnetProfileStore.projectRecovery(profile.recovery);
  }

  static isProfileAuthenticated(filesDir: string, profileId: string): boolean {
    return mirrorFor(filesDir).authenticated.get(profileId) === true;
  }

  // 授权返回的真实账号 ID；重新授权只与它比对，显示名不参与身份判断。
  static loadAccountId(filesDir: string, profileId: string): string {
    return mirrorFor(filesDir).accountIds.get(profileId) ?? '';
  }

  // 授权成功后写入账号 ID 与授权标记，两处都在同一数据库事务里落库。
  static setAccountId(filesDir: string, profileId: string, accountId: string): boolean {
    if (!TailnetProfileStore.isValidProfileId(profileId) || accountId.trim().length === 0 ||
        !TailnetProfileStore.requireProfile(filesDir, profileId)) {
      return false;
    }
    const id: string = accountId.trim();
    TailnetProfileStore.mirror(filesDir).accountIds.set(profileId, id);
    TailnetProfileStore.enqueue(filesDir, (sql: TailnetSql): Promise<void> =>
      TailnetProfileStore.writeAccountId(sql, profileId, id));
    return true;
  }

  // 授权成功后立即可读，写入由队列异步落库。
  static markProfileAuthenticated(filesDir: string, profileId: string): boolean {
    if (!TailnetProfileStore.isValidProfileId(profileId) || !TailnetProfileStore.requireProfile(filesDir, profileId)) {
      return false;
    }
    TailnetProfileStore.mirror(filesDir).authenticated.set(profileId, true);
    TailnetProfileStore.enqueue(filesDir, (sql: TailnetSql): Promise<void> =>
    TailnetProfileStore.writeAuthenticated(sql, profileId, true));
    return true;
  }

  static clearProfileAuthentication(filesDir: string, profileId: string): boolean {
    if (!TailnetProfileStore.isValidProfileId(profileId)) { return false; }
    const mirror: TailnetMirror = TailnetProfileStore.mirror(filesDir);
    mirror.authenticated.set(profileId, false);
    mirror.statuses.delete(profileId);
    TailnetProfileStore.enqueue(filesDir, (sql: TailnetSql): Promise<void> =>
    TailnetProfileStore.clearAuthenticationRow(sql, profileId));
    return true;
  }

  static documentVersion(filesDir: string): number {
    return mirrorFor(filesDir).version;
  }

  static loadProfileStatus(filesDir: string, profileId: string): TailnetStatusRow | undefined {
    return mirrorFor(filesDir).statuses.get(profileId);
  }

  // 读出数据库中明确记录的授权状态；旧库缺少状态时按自身节点密钥到期时间推导。
  static loadAuthorizationState(filesDir: string, profileId: string): string {
    const row: TailnetStatusRow | undefined = TailnetProfileStore.loadProfileStatus(filesDir, profileId);
    if (row === undefined) { return 'unknown'; }
    return TailnetProfileStore.loadAuthorizationStateFromRow(row);
  }

  // 供产品快照投影使用，数据库状态缺失时仍由节点密钥到期列提供旧库兼容判断。
  static authorizationStateForStatus(row: TailnetStatusRow): string {
    return TailnetProfileStore.loadAuthorizationStateFromRow(row);
  }

  private static loadAuthorizationStateFromRow(row: TailnetStatusRow): string {
    let explicit: string = '';
    try {
      const snapshot: Record<string, Object> = JSON.parse(row.status) as Record<string, Object>;
      const value: Object | undefined = snapshot['authorizationState'];
      if (typeof value === 'string' && AUTHORIZATION_STATES.includes(value)) { explicit = value; }
    } catch (_) {
    }
    // 明确失效标记不会被旧到期时间或常规快照解除。
    if (explicit === 'expired' || explicit === 'loginRequired') { return explicit; }
    // 有可信的自身节点密钥到期时间时按当前时刻派生，允许状态随时间跨过预警和到期边界。
    if (row.keyExpiresAt > 0) {
      if (row.keyExpiresAt <= Date.now()) { return 'expired'; }
      if (row.keyExpiresAt - Date.now() <= AUTHORIZATION_EXPIRING_WINDOW_MS) { return 'expiring'; }
      return 'valid';
    }
    return explicit.length > 0 ? explicit : 'unknown';
  }

  // 只有确认登录结果的调用方可更新状态；本方法等数据库事务完成后才返回。
  static async saveAuthorizationState(filesDir: string, profileId: string, state: string,
    keyExpiresAt: number = 0): Promise<boolean> {
    if (!TailnetProfileStore.isValidProfileId(profileId) || !AUTHORIZATION_STATES.includes(state) ||
        !TailnetProfileStore.requireProfile(filesDir, profileId)) { return false; }
    const mirror: TailnetMirror = TailnetProfileStore.mirror(filesDir);
    const row: TailnetStatusRow = mirror.statuses.get(profileId) ?? new TailnetStatusRow();
    const validWithoutExpiry: boolean = state === 'valid' && (!Number.isFinite(keyExpiresAt) || keyExpiresAt <= 0);
    const nextExpiry: number = Number.isFinite(keyExpiresAt) && keyExpiresAt > 0 ? keyExpiresAt :
      validWithoutExpiry ? 0 : row.keyExpiresAt;
    const currentState: string = TailnetProfileStore.explicitAuthorizationState(row.status);
    if (currentState === state && row.keyExpiresAt === nextExpiry) { return true; }
    row.keyExpiresAt = nextExpiry;
    row.status = TailnetProfileStore.withAuthorizationState(row.status, state);
    row.updatedAt = Date.now();
    const context: common.Context | undefined = mirror.context;
    if (context === undefined) {
      mirror.statuses.set(profileId, row);
      return true;
    }
    const write: Promise<void> = mirror.pending.then(async (): Promise<void> => {
      await TailnetProfileStore.initialize(filesDir);
      const session: TailnetTransactional = await openTailnetSession(context, TAILNET_DATABASE_NAME);
      const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
      await session.transact(async (sql: TailnetSql): Promise<void> => {
        const expiry: number | undefined = row.keyExpiresAt > 0 || state === 'valid' ? row.keyExpiresAt : undefined;
        await core.saveAuthorizationState(sql, profileId, state, row.updatedAt, expiry);
      });
      const persisted: TailnetStatusRow | undefined = await core.readStatus(session, profileId);
      if (persisted !== undefined) { mirror.statuses.set(profileId, persisted); }
    });
    mirror.pending = write.catch((error: Error): void => {
      mirror.lastError = error instanceof Error ? error.message : 'unknown-error';
      hilog.error(DOMAIN, TAG, 'TAILNET_PROFILE_DB AUTH_STATE_WRITE_FAILED|detail=%{public}s', mirror.lastError);
    });
    try {
      await write;
      return true;
    } catch (_) {
      return false;
    }
  }

  // 成功重授权后清除明确的失效结论，并以确证状态 valid 替代旧标记。
  static async clearAuthorizationState(filesDir: string, profileId: string): Promise<boolean> {
    return TailnetProfileStore.saveAuthorizationState(filesDir, profileId, 'valid');
  }

  private static withAuthorizationState(status: string, state: string): string {
    let snapshot: Record<string, Object> = {};
    try { snapshot = JSON.parse(status) as Record<string, Object>; } catch (_) {}
    snapshot['authorizationState'] = state;
    return JSON.stringify(snapshot);
  }

  private static explicitAuthorizationState(status: string): string {
    try {
      const snapshot: Record<string, Object> = JSON.parse(status) as Record<string, Object>;
      const state: Object | undefined = snapshot['authorizationState'];
      return typeof state === 'string' && AUTHORIZATION_STATES.includes(state) ? state : '';
    } catch (_) {
      return '';
    }
  }

  // 授权与到期快照从共享数据库更新，即使账号文档版本未变也能跨进程可见。
  private static async refreshStatuses(session: TailnetTransactional, core: TailnetProfileRepositoryCore,
    mirror: TailnetMirror): Promise<void> {
    for (const profile of mirror.document?.profiles ?? []) {
      const row: TailnetStatusRow | undefined = await core.readStatus(session, profile.profileId);
      if (row === undefined) { mirror.statuses.delete(profile.profileId); }
      else { mirror.statuses.set(profile.profileId, row); }
    }
  }

  // 普通快照在内存和落库前都保留授权失败标记及已知节点密钥到期时间。
  private static mergeAuthorizationMarker(nextStatus: string, existingStatus: string): string {
    let next: Record<string, Object> = {};
    let existing: Record<string, Object> = {};
    try { next = JSON.parse(nextStatus) as Record<string, Object>; } catch (_) {}
    try { existing = JSON.parse(existingStatus) as Record<string, Object>; } catch (_) {}
    const marker: Object | undefined = existing['authorizationState'];
    if (marker === 'expired' || marker === 'loginRequired') {
      next['authorizationState'] = marker;
    } else if (next['authorizationState'] === undefined &&
        typeof marker === 'string' && AUTHORIZATION_STATES.includes(marker)) {
      next['authorizationState'] = marker;
    }
    return JSON.stringify(next);
  }

  // 到期时间与脱敏状态快照同事务写入；账号被删除时拒绝写入。
  static saveProfileStatus(filesDir: string, profileId: string, keyExpiresAt: number,
    statusJson: string, updatedAt: number): boolean {
    if (!TailnetProfileStore.isValidProfileId(profileId) || !TailnetProfileStore.requireProfile(filesDir, profileId)) {
      return false;
    }
    const row: TailnetStatusRow = new TailnetStatusRow();
    const mirror: TailnetMirror = TailnetProfileStore.mirror(filesDir);
    const previous: TailnetStatusRow | undefined = mirror.statuses.get(profileId);
    row.keyExpiresAt = Number.isFinite(keyExpiresAt) && keyExpiresAt > 0 ? keyExpiresAt :
      previous?.keyExpiresAt ?? 0;
    row.status = TailnetProfileStore.mergeAuthorizationMarker(statusJson, previous?.status ?? '');
    row.updatedAt = updatedAt;
    mirror.statuses.set(profileId, row);
    mirror.authenticated.set(profileId, true);
    TailnetProfileStore.enqueue(filesDir, (sql: TailnetSql): Promise<void> =>
    TailnetProfileStore.writeStatus(sql, profileId, row), false);
    return true;
  }

  static isProfileStopped(filesDir: string, profileId: string): boolean {
    return mirrorFor(filesDir).stopped.get(profileId) === true;
  }

  static setProfileStopped(filesDir: string, profileId: string, stopped: boolean): void {
    const mirror: TailnetMirror = TailnetProfileStore.mirror(filesDir);
    mirror.stopped.set(profileId, stopped);
    TailnetProfileStore.enqueue(filesDir, (sql: TailnetSql): Promise<void> =>
    TailnetProfileStore.writeStopped(sql, profileId, stopped));
  }

  static createProfile(filesDir: string, displayName: string, hostname: string): string {
    const name: string = displayName.trim();
    if (name.length === 0 || name.length > 80) { throw new Error('Invalid tailnet name'); }
    const existing: TailnetProfileDocument | undefined = TailnetProfileStore.loadDocument(filesDir);
    if (existing?.profiles.some((profile: TailnetProfileRecord): boolean => profile.displayName === name)) {
      throw new Error('Tailnet name already exists');
    }
    let id: string = `tailnet-${Date.now()}`;
    while (existing?.profiles.some((profile: TailnetProfileRecord): boolean => profile.profileId === id)) {
      id += '-n';
    }
    const profile: TailnetProfileRecord = {
      profileId: id, displayName: name,
      recovery: {
        version: 1, desired: false, stateDir: `${filesDir}/tailnet-states/${id}`,
        hostname, controlUrl: 'https://controlplane.tailscale.com', ips: '', routes: '',
        exitNodeAddress: '', resultFile: `tailnet-result-${id}.txt`, recoveryGeneration: 1, updatedAt: Date.now()
      }
    };
    if (!TailnetProfileStore.saveProfile(filesDir, profile)) { throw new Error('Tailnet profile save failed'); }
    return id;
  }

  // 新增或更新单个账号；数据库尚无文档时先由 initialize 完成旧数据迁移。
  static saveProfile(filesDir: string, profile: TailnetProfileRecord): boolean {
    if (profile === undefined || !TailnetProfileStore.isValidProfileId(profile.profileId) ||
        typeof profile.displayName !== 'string' || profile.displayName.length === 0 ||
        profile.displayName.length > 80 || !TailnetProfileStore.isValidRecovery(profile.recovery)) {
      return false;
    }
    const mirror: TailnetMirror = TailnetProfileStore.mirror(filesDir);
    const document: TailnetProfileDocument = mirror.document ?? {
      schemaVersion: 1, profiles: [], selectedProfileIds: [], updatedAt: Date.now()
    };
    const saved: TailnetProfileRecord = {
      profileId: profile.profileId,
      displayName: profile.displayName,
      recovery: TailnetProfileStore.projectRecovery(profile.recovery)
    };
    const profiles: TailnetProfileRecord[] = document.profiles.slice();
    const index: number = profiles.findIndex((item: TailnetProfileRecord): boolean =>
      item.profileId === saved.profileId);
    // 停止标记已阻止自动恢复；断开时写回的 desired=false 不代表用户取消了账号选择。
    const selected: string[] = document.selectedProfileIds.slice();
    if (index >= 0 && mirror.stopped.get(saved.profileId) === true) {
      saved.recovery.desired = selected.includes(saved.profileId);
    } else {
      const position: number = selected.indexOf(saved.profileId);
      if (saved.recovery.desired && position < 0) { selected.push(saved.profileId); }
      if (!saved.recovery.desired && position >= 0) { selected.splice(position, 1); }
    }
    if (index >= 0) {
      profiles[index] = saved;
    } else {
      profiles.push(saved);
    }
    mirror.document = {
      schemaVersion: 1, profiles, selectedProfileIds: selected,
      exitSelection: document.exitSelection, updatedAt: Date.now()
    };
    TailnetProfileStore.enqueue(filesDir, (sql: TailnetSql): Promise<void> =>
    TailnetProfileStore.persist(sql, mirror));
    return true;
  }

  // 勾选与逐账号 desired 在同一事务提交；遇到未知账号整体拒绝。
  static setSelectedProfiles(filesDir: string, profileIds: string[], closeExit: boolean = false): boolean {
    const mirror: TailnetMirror = TailnetProfileStore.mirror(filesDir);
    const document: TailnetProfileDocument | undefined = mirror.document;
    if (document === undefined || !Array.isArray(profileIds)) {
      return false;
    }
    const selected: string[] = [];
    for (const profileId of profileIds) {
      if (typeof profileId !== 'string' || !TailnetProfileStore.isValidProfileId(profileId) ||
          selected.includes(profileId) ||
          !document.profiles.some((item: TailnetProfileRecord): boolean => item.profileId === profileId)) {
        return false;
      }
      selected.push(profileId);
    }
    const updatedAt: number = Date.now();
    const profiles: TailnetProfileRecord[] = [];
    for (const profile of document.profiles) {
      const recovery: TailnetProfileRecovery = TailnetProfileStore.projectRecovery(profile.recovery);
      const desired: boolean = selected.includes(profile.profileId);
      if (recovery.desired !== desired) {
        recovery.desired = desired;
        recovery.updatedAt = updatedAt;
      }
      profiles.push({ profileId: profile.profileId, displayName: profile.displayName, recovery });
    }
    mirror.document = {
      schemaVersion: 1, profiles, selectedProfileIds: selected,
      exitSelection: closeExit ? { profileId: '', address: '', updatedAt } : document.exitSelection,
      updatedAt
    };
    TailnetProfileStore.enqueue(filesDir, (sql: TailnetSql): Promise<void> =>
    TailnetProfileStore.persist(sql, mirror));
    return true;
  }

  // 仅提交出口字段，账号与勾选原样保留在同一事务中。
  static setExit(filesDir: string, exit: TailnetProfileExit): void {
    const mirror: TailnetMirror = TailnetProfileStore.mirror(filesDir);
    const document: TailnetProfileDocument | undefined = mirror.document;
    if (document === undefined ||
        (exit.profileId !== '' && !document.selectedProfileIds.includes(exit.profileId))) {
      throw new Error('Invalid exit profile');
    }
    mirror.document = {
      schemaVersion: 1, profiles: document.profiles, selectedProfileIds: document.selectedProfileIds,
      exitSelection: exit, updatedAt: Date.now()
    };
    TailnetProfileStore.enqueue(filesDir, (sql: TailnetSql): Promise<void> =>
    TailnetProfileStore.persist(sql, mirror));
  }

  static removeProfile(filesDir: string, profileId: string): boolean {
    return TailnetProfileStore.removeProfiles(filesDir, [profileId]);
  }

  // 批量删除先校验整个集合，镜像只提交一次；数据库侧同事务清理勾选与出口引用。
  static removeProfiles(filesDir: string, ids: string[]): boolean {
    const mirror: TailnetMirror = TailnetProfileStore.mirror(filesDir);
    const document: TailnetProfileDocument | undefined = mirror.document;
    if (document === undefined || ids.length === 0 || !ids.every((id: string): boolean =>
      document.profiles.some((profile: TailnetProfileRecord): boolean => profile.profileId === id))) {
      return false;
    }
    const profiles: TailnetProfileRecord[] = document.profiles.filter((profile: TailnetProfileRecord): boolean =>
      !ids.includes(profile.profileId));
    const selected: string[] = document.selectedProfileIds.filter((id: string): boolean => !ids.includes(id));
    const exit: TailnetProfileExit | undefined = document.exitSelection !== undefined &&
      ids.includes(document.exitSelection.profileId) ?
      { profileId: '', address: '', updatedAt: Date.now() } : document.exitSelection;
    mirror.document = {
      schemaVersion: 1, profiles, selectedProfileIds: selected, exitSelection: exit, updatedAt: Date.now()
    };
    for (const id of ids) {
      mirror.statuses.delete(id);
      mirror.authenticated.delete(id);
      mirror.accountIds.delete(id);
      mirror.stopped.delete(id);
      // 显式删除标记：只有这里列入的账号才会从数据库物理删除。
      mirror.pendingDeletes.add(id);
    }
    TailnetProfileStore.enqueue(filesDir, (sql: TailnetSql): Promise<void> =>
    TailnetProfileStore.persist(sql, mirror));
    for (const id of ids) { TailnetProfileStore.removeProfileArtifacts(filesDir, id); }
    return true;
  }

  // 旧版出口随账号保存；新版路由只读取全局选择，必须与已选账号一起提交。
  private static legacyExit(recovery: TailnetProfileRecovery): TailnetProfileExit | undefined {
    const address: string = recovery.exitNodeAddress.trim();
    if (!recovery.desired || address.length === 0) { return undefined; }
    return { profileId: LEGACY_PROFILE_ID, address, updatedAt: recovery.updatedAt };
  }

  // 旧版单账号恢复记录的迁移入口；数据库已有账号时不再导入。
  static async importLegacyRecovery(filesDir: string, recovery: TailnetProfileRecovery): Promise<boolean> {
    await TailnetProfileStore.initialize(filesDir);
    const mirror: TailnetMirror = TailnetProfileStore.mirror(filesDir);
    if ((mirror.document?.profiles.length ?? 0) > 0 || !TailnetProfileStore.isValidRecovery(recovery)) {
      return false;
    }
    const projected: TailnetProfileRecovery = TailnetProfileStore.projectRecovery(recovery);
    mirror.document = {
      schemaVersion: 1,
      profiles: [{ profileId: LEGACY_PROFILE_ID, displayName: LEGACY_PROFILE_NAME, recovery: projected }],
      selectedProfileIds: projected.desired ? [LEGACY_PROFILE_ID] : [],
      exitSelection: TailnetProfileStore.legacyExit(projected),
      updatedAt: Date.now()
    };
    TailnetProfileStore.enqueue(filesDir, (sql: TailnetSql): Promise<void> =>
    TailnetProfileStore.persist(sql, mirror));
    return true;
  }

  // 兼容旧调用：数据库已有账号时忽略，避免覆盖现有账号。
  static migrateLegacy(filesDir: string, recovery: TailnetProfileRecovery): boolean {
    const mirror: TailnetMirror = mirrorFor(filesDir);
    if (mirror.document !== undefined || !TailnetProfileStore.isValidRecovery(recovery)) {
      return false;
    }
    void TailnetProfileStore.importLegacyRecovery(filesDir, recovery);
    return true;
  }

  static clearDefaultProfile(filesDir: string): boolean {
    const mirror: TailnetMirror = mirrorFor(filesDir);
    if (mirror.document === undefined) {
      TailnetProfileStore.removeProfileArtifacts(filesDir, LEGACY_PROFILE_ID);
      return true;
    }
    return TailnetProfileStore.removeProfile(filesDir, LEGACY_PROFILE_ID);
  }

  static projectRecovery(config: TailnetProfileRecovery): TailnetProfileRecovery {
    const projected: TailnetProfileRecovery = {
      version: config.version,
      desired: config.desired,
      stateDir: config.stateDir,
      hostname: config.hostname,
      controlUrl: config.controlUrl,
      ips: config.ips,
      routes: config.routes,
      exitNodeAddress: config.exitNodeAddress,
      resultFile: config.resultFile,
      recoveryGeneration: config.recoveryGeneration,
      updatedAt: config.updatedAt
    };
    if (config.knownRoutes !== undefined) { projected.knownRoutes = config.knownRoutes; }
    if (config.pendingConnectionTraceId !== undefined) {
      projected.pendingConnectionTraceId = config.pendingConnectionTraceId;
    }
    if (config.acceptSubnetRoutes !== undefined) { projected.acceptSubnetRoutes = config.acceptSubnetRoutes; }
    if (config.useTailnetDns !== undefined) { projected.useTailnetDns = config.useTailnetDns; }
    if (config.allowLocalLanAccess !== undefined) { projected.allowLocalLanAccess = config.allowLocalLanAccess; }
    return projected;
  }

  static isValidRecovery(value: Object): boolean {
    const config: TailnetProfileRecovery = value as TailnetProfileRecovery;
    return config !== undefined && config.version === 1 &&
      typeof config.desired === 'boolean' &&
      typeof config.stateDir === 'string' && config.stateDir.length > 0 &&
      typeof config.hostname === 'string' && config.hostname.length > 0 &&
      typeof config.controlUrl === 'string' && config.controlUrl.length > 0 &&
      typeof config.ips === 'string' &&
      typeof config.routes === 'string' &&
      (config.knownRoutes === undefined || typeof config.knownRoutes === 'string') &&
      typeof config.exitNodeAddress === 'string' &&
      typeof config.resultFile === 'string' && config.resultFile.length > 0 &&
      (config.pendingConnectionTraceId === undefined ||
        (typeof config.pendingConnectionTraceId === 'string' &&
          /^[0-9-]{1,40}$/.test(config.pendingConnectionTraceId))) &&
      (config.acceptSubnetRoutes === undefined || typeof config.acceptSubnetRoutes === 'boolean') &&
      (config.useTailnetDns === undefined || typeof config.useTailnetDns === 'boolean') &&
      (config.allowLocalLanAccess === undefined || typeof config.allowLocalLanAccess === 'boolean') &&
      Number.isInteger(config.recoveryGeneration) && config.recoveryGeneration > 0 &&
      Number.isInteger(config.updatedAt) && config.updatedAt > 0;
  }

  static isValidProfileId(profileId: string): boolean {
    return typeof profileId === 'string' && /^[a-z0-9][a-z0-9_-]{0,63}$/.test(profileId);
  }

  // 仅用于迁移旧 JSON 文档；字段白名单与历史读取器保持一致。
  static isValidLegacyDocument(document: TailnetProfileDocument): boolean {
    if (document === undefined || !TailnetProfileStore.hasOnlyKeys(document,
      ['schemaVersion', 'profiles', 'selectedProfileIds', 'updatedAt', 'exitSelection']) ||
      document.schemaVersion !== 1 ||
      !Array.isArray(document.profiles) || !Array.isArray(document.selectedProfileIds) ||
      !Number.isInteger(document.updatedAt) || document.updatedAt <= 0) {
      return false;
    }
    const ids: string[] = [];
    const exit: TailnetProfileExit | undefined = document.exitSelection;
    if (exit !== undefined && (typeof exit.profileId !== 'string' || typeof exit.address !== 'string' ||
      (exit.profileId === '') !== (exit.address === '') ||
      (exit.profileId !== '' && (!TailnetProfileStore.isValidProfileId(exit.profileId) ||
        !/^[0-9a-fA-F:.]+$/.test(exit.address))) || !Number.isFinite(exit.updatedAt))) { return false; }
    for (const profile of document.profiles) {
      if (!TailnetProfileStore.isValidLegacyProfile(profile) || ids.includes(profile.profileId)) { return false; }
      ids.push(profile.profileId);
    }
    const selected: string[] = [];
    for (const profileId of document.selectedProfileIds) {
      if (typeof profileId !== 'string' || !ids.includes(profileId) || selected.includes(profileId)) { return false; }
      selected.push(profileId);
    }
    return true;
  }

  private static isValidLegacyProfile(profile: TailnetProfileRecord): boolean {
    return profile !== undefined && TailnetProfileStore.hasOnlyKeys(profile,
      ['profileId', 'displayName', 'recovery']) && TailnetProfileStore.isValidProfileId(profile.profileId) &&
      typeof profile.displayName === 'string' && profile.displayName.length > 0 &&
      profile.displayName.length <= 80 && profile.recovery !== undefined &&
      TailnetProfileStore.hasOnlyKeys(profile.recovery, RECOVERY_KEYS) &&
      TailnetProfileStore.isValidRecovery(profile.recovery);
  }

  // ---- 内部：数据库加载、旧数据迁移与行级差异写入 ----

  private static async open(filesDir: string, mirror: TailnetMirror): Promise<void> {
    const context: common.Context | undefined = mirror.context;
    if (context === undefined) {
      // 无 Context（主机测试）时保持纯内存语义。
      mirror.ready = true;
      return;
    }
    const session: TailnetTransactional = await openTailnetSession(context, TAILNET_DATABASE_NAME);
    await TailnetProfileStore.migrateLegacyFiles(session, filesDir, mirror);
    await TailnetProfileStore.reload(session, mirror);
    await TailnetProfileStore.migrateStatusFiles(session, filesDir, mirror);
    await TailnetProfileStore.reload(session, mirror);
    mirror.ready = true;
  }

  // 旧数据迁移只处理空库：先读多账号 JSON，再退回单账号恢复文件。
  private static async migrateLegacyFiles(session: TailnetTransactional, filesDir: string,
    mirror: TailnetMirror): Promise<void> {
    const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
    const source: string = await session.transact(async (sql: TailnetSql): Promise<string> => {
      const jsonState: string = await core.readMeta(sql, TAILNET_JSON_MIGRATION_ID);
      const legacyState: string = await core.readMeta(sql, TAILNET_LEGACY_MIGRATION_ID);
      const count: number = await core.countProfiles(sql);
      if (count > 0) {
        if (jsonState !== 'committed') { await core.writeMeta(sql, TAILNET_JSON_MIGRATION_ID, 'committed'); }
        if (legacyState !== 'committed') { await core.writeMeta(sql, TAILNET_LEGACY_MIGRATION_ID, 'committed'); }
        return '';
      }
      // 库为空但迁移标记已提交，说明账号表被外部清空或升级中断；
      // 旧文件已被改名，仍从 .migrated 回填，避免静默丢账号。
      const document: TailnetProfileDocument | undefined = TailnetProfileStore.readLegacyJson(filesDir);
      if (document !== undefined) {
        const rows: TailnetProfileRow[] = [];
        for (const profile of document.profiles) {
          rows.push(TailnetProfileStore.legacyRow(filesDir, profile));
        }
        await core.importProfiles(sql, rows, document.selectedProfileIds,
          TailnetProfileStore.toExitRow(document.exitSelection), Date.now());
        await core.writeMeta(sql, TAILNET_JSON_MIGRATION_ID, 'committed');
        await core.writeMeta(sql, TAILNET_LEGACY_MIGRATION_ID, 'committed');
        return 'json';
      }
      const recovery: TailnetProfileRecovery | undefined = TailnetProfileStore.readLegacyRecovery(filesDir);
      if (recovery !== undefined) {
        const profile: TailnetProfileRecord = {
          profileId: LEGACY_PROFILE_ID, displayName: LEGACY_PROFILE_NAME, recovery: recovery
        };
        await core.importProfiles(sql, [TailnetProfileStore.legacyRow(filesDir, profile)],
          recovery.desired ? [LEGACY_PROFILE_ID] : [],
          TailnetProfileStore.toExitRow(TailnetProfileStore.legacyExit(recovery)), Date.now());
        await core.writeMeta(sql, TAILNET_LEGACY_MIGRATION_ID, 'committed');
        return 'recovery';
      }
      await core.writeMeta(sql, TAILNET_JSON_MIGRATION_ID, 'committed');
      await core.writeMeta(sql, TAILNET_LEGACY_MIGRATION_ID, 'committed');
      return '';
    });
    if (source.length === 0) { return; }
    hilog.info(DOMAIN, TAG, 'TAILNET_PROFILE_DB MIGRATED|source=%{public}s', source);
    // 迁移成功后把旧文件改名保留审计；已改名的文件不再重复处理。
    TailnetProfileStore.renameLegacyFile(`${filesDir}/${PROFILE_FILE}`);
    TailnetProfileStore.renameLegacyFile(`${filesDir}/${LEGACY_RECOVERY_FILE}`);
  }

  // 旧版的授权标记与到期快照一次性回填；只补缺失行，不覆盖数据库现有值。
  private static async migrateStatusFiles(session: TailnetTransactional, filesDir: string,
    mirror: TailnetMirror): Promise<void> {
    const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
    const profiles: TailnetProfileRecord[] = mirror.document?.profiles ?? [];
    const result: string = await session.transact(async (sql: TailnetSql): Promise<string> => {
      if ((await core.readMeta(sql, TAILNET_STATUS_MIGRATION_ID)) === 'committed') { return ''; }
      let authenticated: number = 0;
      let statuses: number = 0;
      for (const profile of profiles) {
        const id: string = profile.profileId;
        const legacyAuth: boolean = TailnetProfileStore.fileExists(
          `${filesDir}/${PROFILE_AUTHENTICATED_PREFIX}${id}`) ||
          (id === LEGACY_PROFILE_ID && TailnetProfileStore.fileExists(`${filesDir}/${LEGACY_AUTHENTICATED_FILE}`));
        if (legacyAuth) {
          await core.setAuthenticated(sql, id, true, Date.now());
          authenticated++;
        }
        const raw: string | undefined = TailnetProfileStore.readLegacyStatus(filesDir, id);
        if (raw === undefined) { continue; }
        const projected: string | undefined = TailnetProfileStore.projectLegacyStatus(raw);
        if (projected === undefined) { continue; }
        const status: TailnetStatusView = JSON.parse(projected) as TailnetStatusView;
        const expiresAt: number = typeof status.keyExpiresAt === 'number' &&
          Number.isFinite(status.keyExpiresAt) && status.keyExpiresAt > 0 ? status.keyExpiresAt : 0;
        const updatedAt: number = typeof status.updatedAt === 'number' && status.updatedAt > 0 ?
          status.updatedAt : Date.now();
        // 旧状态文件能读到时也视为已授权，与历史行为一致。
        await core.saveStatus(sql, id, expiresAt, projected, updatedAt);
        await core.setAuthenticated(sql, id, true, Date.now());
        // 快照中的 account 是授权返回的真实账号 ID，用它校准迁移时猜出的身份。
        if (typeof status.account === 'string' && status.account.trim().length > 0) {
          await core.setAccountId(sql, id, status.account.trim(), Date.now());
        }
        statuses++;
      }
      await core.writeMeta(sql, TAILNET_STATUS_MIGRATION_ID, 'committed');
      return `authenticated=${authenticated}|statuses=${statuses}`;
    });
    if (result.length > 0) {
      hilog.info(DOMAIN, TAG, 'TAILNET_PROFILE_DB STATUS_MIGRATED|%{public}s', result);
    }
  }

  private static readLegacyStatus(filesDir: string, profileId: string): string | undefined {
    const candidates: string[] = [
      `${filesDir}/${PROFILE_STATUS_PREFIX}${profileId}.json`
    ];
    if (profileId === LEGACY_PROFILE_ID) {
      candidates.push(`${filesDir}/${PRODUCT_STATUS_FILE}`);
    }
    for (const path of candidates) {
      try {
        return fileIo.readTextSync(path);
      } catch (_) {
      }
    }
    return undefined;
  }

  // 旧快照只保留白名单字段：认证链接、状态正文与授权码不得进入数据库。
  private static projectLegacyStatus(raw: string): string | undefined {
    try {
      const value: TailnetStatusView = JSON.parse(raw) as TailnetStatusView;
      if (value === undefined || value === null || typeof value.dnsName !== 'string' ||
          typeof value.account !== 'string' || !Array.isArray(value.peers)) {
        return undefined;
      }
      const projected: TailnetStatusView = { dnsName: value.dnsName, account: value.account, peers: [] };
      for (const peer of value.peers) {
        if (peer === undefined || peer === null || typeof peer.name !== 'string' ||
            typeof peer.dnsName !== 'string' || typeof peer.ip !== 'string' ||
            typeof peer.online !== 'boolean' || typeof peer.exitNodeOption !== 'boolean') {
          return undefined;
        }
        const item: TailnetStatusPeerView = {
          name: peer.name, dnsName: peer.dnsName, ip: peer.ip, online: peer.online,
          exitNodeOption: peer.exitNodeOption
        };
        if (Array.isArray(peer.tags)) { item.tags = peer.tags.filter((tag: Object): boolean => typeof tag === 'string'); }
        if (typeof peer.accessIp === 'string' && /^[0-9a-fA-F:.]*$/.test(peer.accessIp)) { item.accessIp = peer.accessIp; }
        projected.peers.push(item);
      }
      if (typeof value.traceId === 'string') { projected.traceId = value.traceId; }
      if (typeof value.updatedAt === 'number' && value.updatedAt > 0) { projected.updatedAt = value.updatedAt; }
      if (typeof value.keyExpiresAt === 'number' && Number.isFinite(value.keyExpiresAt) &&
          value.keyExpiresAt > 0) { projected.keyExpiresAt = value.keyExpiresAt; }
      return JSON.stringify(projected);
    } catch (_) {
      return undefined;
    }
  }

  // 迁移时尽量保留旧授权标记与到期快照，避免升级后重新授权。
  private static legacyRow(filesDir: string, profile: TailnetProfileRecord): TailnetProfileRow {
    const row: TailnetProfileRow = new TailnetProfileRow();
    row.profileId = profile.profileId;
    row.displayName = profile.displayName;
    // 旧版把授权返回的账号 ID 直接作为显示名；形似邮箱时回填为身份，随后由状态迁移校准。
    row.accountId = profile.displayName.trim().includes('@') ? profile.displayName.trim() : '';
    row.recovery = JSON.stringify(TailnetProfileStore.projectRecovery(profile.recovery));
    row.authenticated = TailnetProfileStore.fileExists(
      `${filesDir}/${PROFILE_AUTHENTICATED_PREFIX}${profile.profileId}`) ||
      (profile.profileId === LEGACY_PROFILE_ID &&
        TailnetProfileStore.fileExists(`${filesDir}/${LEGACY_AUTHENTICATED_FILE}`));
    row.stopped = TailnetProfileStore.fileExists(`${filesDir}/tailnet-recovery.stopped`) ||
      TailnetProfileStore.fileExists(`${filesDir}/tailnet-profile-recovery-stopped-${profile.profileId}`);
    return row;
  }

  private static readLegacyJson(filesDir: string): TailnetProfileDocument | undefined {
    for (const path of [`${filesDir}/${PROFILE_FILE}`, `${filesDir}/${PROFILE_FILE}${MIGRATED_SUFFIX}`]) {
      try {
        const document: TailnetProfileDocument = JSON.parse(
          fileIo.readTextSync(path)) as TailnetProfileDocument;
        if (TailnetProfileStore.isValidLegacyDocument(document)) { return document; }
      } catch (_) {
      }
    }
    return undefined;
  }

  private static readLegacyRecovery(filesDir: string): TailnetProfileRecovery | undefined {
    for (const path of [`${filesDir}/${LEGACY_RECOVERY_FILE}`, `${filesDir}/${LEGACY_RECOVERY_FILE}${MIGRATED_SUFFIX}`]) {
      try {
        const config: TailnetProfileRecovery = JSON.parse(
          fileIo.readTextSync(path)) as TailnetProfileRecovery;
        if (TailnetProfileStore.isValidRecovery(config)) {
          return TailnetProfileStore.projectRecovery(config);
        }
      } catch (_) {
      }
    }
    return undefined;
  }

  private static renameLegacyFile(path: string): void {
    try {
      if (!fileIo.accessSync(path)) { return; }
      const target: string = `${path}${MIGRATED_SUFFIX}`;
      try {
        fileIo.unlinkSync(target);
      } catch (_) {
      }
      fileIo.renameSync(path, target);
    } catch (_) {
    }
  }

  private static toExitRow(exit: TailnetProfileExit | undefined): TailnetExitRow | undefined {
    if (exit === undefined) { return undefined; }
    const row: TailnetExitRow = new TailnetExitRow();
    row.profileId = exit.profileId;
    row.address = exit.address;
    row.updatedAt = exit.updatedAt;
    return row;
  }

  // 从数据库重建镜像；基线同步更新，供后续差异写入使用。
  private static async reload(session: TailnetTransactional, mirror: TailnetMirror): Promise<void> {
    const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
    const rows: TailnetProfileRow[] = await core.list(session);
    mirror.version = await core.documentVersion(session);
    const profiles: TailnetProfileRecord[] = [];
    mirror.baseline.clear();
    mirror.authenticated.clear();
    mirror.accountIds.clear();
    mirror.stopped.clear();
    mirror.statuses.clear();
    for (const row of rows) {
      const recovery: TailnetProfileRecovery = TailnetProfileStore.projectRecovery(recoveryFromJson(row.recovery));
      // 勾选列是连接意愿的唯一来源，投影时以它为准。
      recovery.desired = row.selected;
      const profile: TailnetProfileRecord = {
        profileId: row.profileId, displayName: row.displayName, recovery: recovery
      };
      profiles.push(profile);
      mirror.baseline.set(row.profileId, fingerprint(profile, row.selected));
      mirror.authenticated.set(row.profileId, row.authenticated);
      mirror.accountIds.set(row.profileId, row.accountId);
      mirror.stopped.set(row.profileId, row.stopped);
      const status: TailnetStatusRow | undefined = await core.readStatus(session, row.profileId);
      if (status !== undefined) { mirror.statuses.set(row.profileId, status); }
    }
    const selected: string[] = rows.filter((row: TailnetProfileRow): boolean => row.selected)
      .map((row: TailnetProfileRow): string => row.profileId);
    const exitRow: TailnetExitRow = await core.readExit(session);
    const exit: TailnetProfileExit | undefined = exitRow.profileId.length > 0 ?
      { profileId: exitRow.profileId, address: exitRow.address, updatedAt: exitRow.updatedAt } : undefined;
    // 文档时间取数据库版本号：单调递增且仅随账号/勾选/出口变化，供 Extension 判断差集。
    mirror.document = {
      schemaVersion: 1, profiles, selectedProfileIds: selected, exitSelection: exit,
      updatedAt: mirror.version
    };
    mirror.baselineExit = exitFingerprint(exit);
    // 数据库已按当前文档对齐，后续写入只需处理真实变更。
    mirror.pendingDeletes.clear();
  }

  // 每次跨进程刷新时推进临期/到期标记，节点密钥时间是唯一推导依据。
  private static async refreshAuthorizationExpiryStates(filesDir: string, mirror: TailnetMirror): Promise<void> {
    const pending: TailnetAuthorizationExpiryUpdate[] = [];
    mirror.statuses.forEach((row: TailnetStatusRow, profileId: string): void => {
      if (row.keyExpiresAt <= 0) { return; }
      let explicit: string = '';
      try {
        const snapshot: Record<string, Object> = JSON.parse(row.status) as Record<string, Object>;
        const value: Object | undefined = snapshot['authorizationState'];
        if (typeof value === 'string' && AUTHORIZATION_STATES.includes(value)) { explicit = value; }
      } catch (_) {}
      if (explicit === 'expired' || explicit === 'loginRequired') { return; }
      const current: string = TailnetProfileStore.loadAuthorizationStateFromRow(row);
      if (explicit !== current) {
        const update: TailnetAuthorizationExpiryUpdate = {
          profileId: profileId, state: current, keyExpiresAt: row.keyExpiresAt
        };
        pending.push(update);
      }
    });
    for (const item of pending) {
      await TailnetProfileStore.saveAuthorizationState(filesDir, item.profileId, item.state, item.keyExpiresAt);
    }
  }

  // 行级差异写入：只提交本次镜像变化，未变化的行保留其他进程刚写入的值。
  private static async persist(sql: TailnetSql, mirror: TailnetMirror): Promise<void> {
    const document: TailnetProfileDocument | undefined = mirror.document;
    if (document === undefined) { return; }
    const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
    const updatedAt: number = document.updatedAt;
    const currentIds: string[] = [];
    for (const profile of document.profiles) {
      currentIds.push(profile.profileId);
      const selected: boolean = document.selectedProfileIds.includes(profile.profileId);
      const serialized: string = fingerprint(profile, selected);
      if (mirror.baseline.get(profile.profileId) === serialized) { continue; }
      const row: TailnetProfileRow = new TailnetProfileRow();
      row.profileId = profile.profileId;
      row.displayName = profile.displayName;
      // 已记录的账号 ID 随行保留；身份写入由 setAccountId 单独提交。
      row.accountId = mirror.accountIds.get(profile.profileId) ?? '';
      row.recovery = JSON.stringify(TailnetProfileStore.projectRecovery(profile.recovery));
      row.selected = selected;
      row.authenticated = mirror.authenticated.get(profile.profileId) === true;
      row.stopped = mirror.stopped.get(profile.profileId) === true;
      await core.saveProfile(sql, row, updatedAt);
      mirror.baseline.set(profile.profileId, serialized);
    }
    // 只删除本轮明确标记的账号；基线差异不作为删除依据，避免初始化竞态误删。
    const removed: string[] = [];
    mirror.pendingDeletes.forEach((id: string): void => {
      if (!currentIds.includes(id)) { removed.push(id); }
    });
    if (removed.length > 0) {
      await core.removeMany(sql, removed, updatedAt);
      for (const id of removed) {
        mirror.baseline.delete(id);
        mirror.pendingDeletes.delete(id);
      }
    }
    const exitSerialized: string = exitFingerprint(document.exitSelection);
    if (exitSerialized !== mirror.baselineExit) {
      const row: TailnetExitRow = new TailnetExitRow();
      row.profileId = document.exitSelection?.profileId ?? '';
      row.address = document.exitSelection?.address ?? '';
      row.updatedAt = document.exitSelection?.updatedAt ?? updatedAt;
      await core.setExit(sql, row);
      mirror.baselineExit = exitSerialized;
    }
  }

  private static async writeAuthenticated(sql: TailnetSql, profileId: string, authenticated: boolean): Promise<void> {
    const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
    await core.setAuthenticated(sql, profileId, authenticated, Date.now());
  }

  private static async writeAccountId(sql: TailnetSql, profileId: string, accountId: string): Promise<void> {
    const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
    await core.setAccountId(sql, profileId, accountId, Date.now());
  }

  private static async clearAuthenticationRow(sql: TailnetSql, profileId: string): Promise<void> {
    const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
    await core.setAuthenticated(sql, profileId, false, Date.now());
    await core.clearStatus(sql, profileId);
  }

  private static async writeStatus(sql: TailnetSql, profileId: string, row: TailnetStatusRow): Promise<void> {
    const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
    await core.saveStatus(sql, profileId, row.keyExpiresAt, row.status, row.updatedAt);
  }

  private static async writeStopped(sql: TailnetSql, profileId: string, stopped: boolean): Promise<void> {
    const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
    await core.setStopped(sql, profileId, stopped, Date.now());
  }

  // 串行提交队列：单进程内按调用顺序落库，失败只记录不阻断界面。
  private static enqueue(filesDir: string, work: (sql: TailnetSql) => Promise<void>,
    bumpDocumentVersion: boolean = true): void {
    const mirror: TailnetMirror = mirrorFor(filesDir);
    const context: common.Context | undefined = mirror.context;
    if (context === undefined) {
      // 仅内存模式：没有数据库可写，主机测试直接视为成功。
      return;
    }
    mirror.pending = mirror.pending.then(async (): Promise<void> => {
      // 先等迁移完成，避免首轮界面写入早于旧数据导入而覆盖账号集合。
      await TailnetProfileStore.initialize(filesDir);
      const session: TailnetTransactional = await openTailnetSession(context, TAILNET_DATABASE_NAME);
      const core: TailnetProfileRepositoryCore = new TailnetProfileRepositoryCore();
      const updatedAt: number = mirror.document?.updatedAt ?? Date.now();
      await session.transact(async (sql: TailnetSql): Promise<void> => {
        await work(sql);
        if (bumpDocumentVersion) {
          mirror.version = await core.bumpDocumentVersion(sql, updatedAt);
        }
      });
    }).catch((error: Error): void => {
      mirror.lastError = error instanceof Error ? error.message : 'unknown-error';
      hilog.error(DOMAIN, TAG, 'TAILNET_PROFILE_DB WRITE_FAILED|detail=%{public}s', mirror.lastError);
    });
  }

  // 账号行尚未就绪时拒绝写操作，避免用空投影覆盖刚迁移的账号。
  private static requireReady(filesDir: string): void {
    const mirror: TailnetMirror = mirrorFor(filesDir);
    if (mirror.context !== undefined && !mirror.ready) {
      throw new Error('账号数据正在加载，请稍后重试');
    }
  }

  private static mirror(filesDir: string): TailnetMirror {
    return mirrorFor(filesDir);
  }

  private static requireProfile(filesDir: string, profileId: string): boolean {
    return mirrorFor(filesDir).document?.profiles.some((profile: TailnetProfileRecord): boolean =>
      profile.profileId === profileId) ?? false;
  }

  // 授权暂存目录：重新授权先在隔离目录完成，失败不影响原身份。
  static clearStaging(stagingDir: string): void {
    // 只删账号子目录；父目录由系统文件权限保护，保留空目录不影响数据。
    TailnetProfileStore.removeTree(stagingDir);
  }

  // 确保暂存父目录存在；节点库需要自己创建目录，否则启动会失败。
  static ensureStagingParent(path: string): void {
    if (TailnetProfileStore.pathExists(path)) { return; }
    const separator: number = path.lastIndexOf('/');
    if (separator > 0) { TailnetProfileStore.ensureStagingParent(path.substring(0, separator)); }
    fileIo.mkdirSync(path);
  }

  // 用已验证的暂存目录替换正式节点目录；旧目录先备份，失败时回滚。
  static replaceStateDirectory(stagingDir: string, stateDir: string): void {
    // 首次添加账号时正式目录的父级尚不存在，rename 不会自动创建父目录。
    const separator: number = stateDir.lastIndexOf('/');
    if (separator > 0) { TailnetProfileStore.ensureStagingParent(stateDir.substring(0, separator)); }
    const backup: string = `${stateDir}.previous`;
    TailnetProfileStore.removeTree(backup);
    let moved: boolean = false;
    try {
      if (TailnetProfileStore.pathExists(stateDir)) {
        fileIo.renameSync(stateDir, backup);
        moved = true;
      }
      fileIo.renameSync(stagingDir, stateDir);
      TailnetProfileStore.removeTree(backup);
    } catch (error) {
      if (moved) {
        TailnetProfileStore.removeTree(stateDir);
        try { fileIo.renameSync(backup, stateDir); } catch (_) {}
      }
      const detail: string = error instanceof Error ? error.message : 'unknown-error';
      throw new Error(`无法应用新的授权状态：${detail}`);
    }
  }

  private static pathExists(path: string): boolean {
    try { return fileIo.accessSync(path); } catch (_) { return false; }
  }

  private static removeTree(path: string): void {
    try {
      const stat: fileIo.Stat = fileIo.statSync(path);
      if (!stat.isDirectory()) {
        fileIo.unlinkSync(path);
        return;
      }
      const names: string[] = fileIo.listFileSync(path);
      for (const name of names) {
        TailnetProfileStore.removeTree(`${path}/${name}`);
      }
      fileIo.rmdirSync(path);
    } catch (_) {
    }
  }

  static removeProfileArtifacts(filesDir: string, profileId: string): void {
    TailnetProfileStore.removeFile(`${filesDir}/${PROFILE_STATUS_PREFIX}${profileId}.json`);
    TailnetProfileStore.removeFile(`${filesDir}/${PROFILE_AUTHENTICATED_PREFIX}${profileId}`);
    TailnetProfileStore.removeFile(`${filesDir}/tailnet-profile-recovery-stopped-${profileId}`);
    if (profileId === LEGACY_PROFILE_ID) {
      TailnetProfileStore.removeFile(`${filesDir}/${PRODUCT_STATUS_FILE}`);
      TailnetProfileStore.removeFile(`${filesDir}/${LEGACY_AUTHENTICATED_FILE}`);
      TailnetProfileStore.removeFile(`${filesDir}/tailnet-recovery.stopped`);
    }
  }

  private static hasOnlyKeys(value: Object, allowed: string[]): boolean {
    return Object.keys(value).every((key: string): boolean => allowed.includes(key));
  }

  private static fileExists(path: string): boolean {
    try { return fileIo.accessSync(path); } catch (_) { return false; }
  }

  private static removeFile(path: string): void {
    try {
      fileIo.unlinkSync(path);
    } catch (_) {
    }
  }
}
