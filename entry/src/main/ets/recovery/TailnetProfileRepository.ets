import { application, common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';

// Tailnet 账号数据与 WireGuard 配置共用同一加密 RDB 契约：账号、勾选集合、
// 出口引用和到期状态都写入系统加密库，普通文件不再承载账号档案。
export const TAILNET_DATABASE_NAME: string = 'homoxnet.tailnet.v1.db';
export const TAILNET_SCHEMA_VERSION: number = 1;
// 固定迁移标识：旧版单账号恢复文件只导入一次，重试不会产生重复账号。
export const TAILNET_LEGACY_MIGRATION_ID: string = 'tailnet-legacy-v1-to-rdb-v1';
// 多账号 JSON 档案的兼容导入标识；导入后旧文件仅作审计，不再被读取。
export const TAILNET_JSON_MIGRATION_ID: string = 'tailnet-profiles-json-v1-to-rdb-v1';
// 旧文件中的授权状态与到期快照一次性回填，避免升级后账号显示未授权。
export const TAILNET_STATUS_MIGRATION_ID: string = 'tailnet-status-files-v1-to-rdb-v1';
const DOCUMENT_VERSION_KEY: string = 'document.updatedAt';
const EXIT_PROFILE_KEY: string = 'exit.profileId';
const EXIT_ADDRESS_KEY: string = 'exit.address';
const EXIT_UPDATED_AT_KEY: string = 'exit.updatedAt';

// 查询结果是平台 ResultSet 的最小投影，主机测试用真实 SQLite 实现同一契约。
export interface TailnetQuery {
  rowCount: number;
  goToFirstRow(): boolean;
  next(): boolean;
  getString(columnIndex: number): string;
  getLong(columnIndex: number): number;
  close(): void;
}

export interface TailnetSql {
  execute(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ValueType>;
  query(sql: string, args: Array<relationalStore.ValueType>): Promise<TailnetQuery>;
}

// 事务包装由平台适配器提供；仓储核心只依赖该契约，便于主机断言。
export interface TailnetTransactional extends TailnetSql {
  transact<T>(work: (sql: TailnetSql) => Promise<T>): Promise<T>;
}

export interface TailnetClosable {
  close(): Promise<void>;
}

// 一行账号记录；recovery 保存经过白名单投影的恢复配置 JSON。
// authenticated/stopped 由授权与断开意图直接写入同一行，避免多文件半更新。
// account_id 是授权返回的真实 Tailscale 账号 ID：重新授权必须与它比对，
// 显示名可被用户修改且不可作为身份依据。
export class TailnetProfileRow {
  profileId: string = '';
  displayName: string = '';
  accountId: string = '';
  createdOrder: number = 0;
  selected: boolean = false;
  authenticated: boolean = false;
  stopped: boolean = false;
  recovery: string = '';
  updatedAt: number = 0;
}

export class TailnetExitRow {
  profileId: string = '';
  address: string = '';
  updatedAt: number = 0;
}

// 到期时间单独成列，便于按账号读写和测试注入；完整状态仍按白名单投影。
export class TailnetStatusRow {
  keyExpiresAt: number = 0;
  status: string = '';
  updatedAt: number = 0;
}

// 仓储核心：无平台依赖，主机测试注入同一份 SQL 契约。
export class TailnetProfileRepositoryCore {
  async ensureSchema(sql: TailnetSql): Promise<void> {
    await sql.execute('CREATE TABLE IF NOT EXISTS profile (' +
      'profile_id TEXT PRIMARY KEY NOT NULL, display_name TEXT NOT NULL, account_id TEXT NOT NULL, ' +
      'created_order INTEGER NOT NULL UNIQUE, selected INTEGER NOT NULL, authenticated INTEGER NOT NULL, ' +
      'stopped INTEGER NOT NULL, recovery TEXT NOT NULL, updated_at INTEGER NOT NULL)', []);
    await sql.execute('CREATE TABLE IF NOT EXISTS profile_status (' +
      'profile_id TEXT PRIMARY KEY NOT NULL, key_expires_at INTEGER NOT NULL, status TEXT NOT NULL, ' +
      'updated_at INTEGER NOT NULL)', []);
    await sql.execute('CREATE TABLE IF NOT EXISTS setting (' +
      'key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)', []);
    await sql.execute('CREATE TABLE IF NOT EXISTS meta (' +
      'key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)', []);
    await this.ensureAccountColumn(sql);
  }

  // 早期同一 schemaVersion 的库没有 account_id；补列而不是重建，保留账号数据。
  private async ensureAccountColumn(sql: TailnetSql): Promise<void> {
    const rows: TailnetQuery = await sql.query("SELECT name FROM pragma_table_info('profile')", []);
    let present: boolean = false;
    try {
      while (rows.next()) {
        if (rows.getString(0) === 'account_id') { present = true; }
      }
    } finally {
      rows.close();
    }
    if (!present) {
      await sql.execute("ALTER TABLE profile ADD COLUMN account_id TEXT NOT NULL DEFAULT ''", []);
    }
  }

  async list(sql: TailnetSql): Promise<TailnetProfileRow[]> {
    const rows: TailnetQuery = await sql.query('SELECT profile_id, display_name, account_id, created_order, ' +
      'selected, authenticated, stopped, recovery, updated_at FROM profile ORDER BY created_order', []);
    const profiles: TailnetProfileRow[] = [];
    try {
      while (rows.next()) {
        profiles.push(this.readProfileRow(rows));
      }
    } finally {
      rows.close();
    }
    return profiles;
  }

  async countProfiles(sql: TailnetSql): Promise<number> {
    const rows: TailnetQuery = await sql.query('SELECT COUNT(*) FROM profile', []);
    try {
      return rows.next() ? rows.getLong(0) as number : 0;
    } finally {
      rows.close();
    }
  }

  async selectedIds(sql: TailnetSql): Promise<string[]> {
    const rows: TailnetQuery = await sql.query(
      'SELECT profile_id FROM profile WHERE selected = 1 ORDER BY created_order', []);
    const ids: string[] = [];
    try {
      while (rows.next()) {
        ids.push(rows.getString(0));
      }
    } finally {
      rows.close();
    }
    return ids;
  }

  async readSetting(sql: TailnetSql, key: string): Promise<string> {
    const rows: TailnetQuery = await sql.query('SELECT value FROM setting WHERE key = ?', [key]);
    try {
      return rows.next() ? rows.getString(0) : '';
    } finally {
      rows.close();
    }
  }

  async writeSetting(sql: TailnetSql, key: string, value: string): Promise<void> {
    await sql.execute('INSERT OR REPLACE INTO setting(key, value) VALUES(?, ?)', [key, value]);
  }

  async documentVersion(sql: TailnetSql): Promise<number> {
    const value: string = await this.readSetting(sql, DOCUMENT_VERSION_KEY);
    const parsed: number = value.length > 0 ? Number.parseInt(value) : 0;
    return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : 0;
  }

  // 文档版本只增不减：跨进程轮询据此判断账号集合或勾选是否变化。
  async bumpDocumentVersion(sql: TailnetSql, updatedAt: number): Promise<number> {
    const current: number = await this.documentVersion(sql);
    const next: number = Math.max(updatedAt, current + 1);
    await this.writeSetting(sql, DOCUMENT_VERSION_KEY, `${next}`);
    return next;
  }

  async readExit(sql: TailnetSql): Promise<TailnetExitRow> {
    const exit: TailnetExitRow = new TailnetExitRow();
    exit.profileId = await this.readSetting(sql, EXIT_PROFILE_KEY);
    exit.address = await this.readSetting(sql, EXIT_ADDRESS_KEY);
    const updatedAt: number = Number.parseInt(await this.readSetting(sql, EXIT_UPDATED_AT_KEY));
    exit.updatedAt = Number.isSafeInteger(updatedAt) && updatedAt > 0 ? updatedAt : 0;
    return exit;
  }

  // 出口必须指向仍存在的账号；空账号表示关闭出口。
  async setExit(sql: TailnetSql, exit: TailnetExitRow): Promise<void> {
    if (exit.profileId.length > 0) {
      const found: TailnetProfileRow | undefined = await this.get(sql, exit.profileId);
      if (found === undefined) {
        throw new Error('Invalid exit profile');
      }
    }
    await this.writeSetting(sql, EXIT_PROFILE_KEY, exit.profileId);
    await this.writeSetting(sql, EXIT_ADDRESS_KEY, exit.address);
    await this.writeSetting(sql, EXIT_UPDATED_AT_KEY, `${exit.updatedAt}`);
    await this.bumpDocumentVersion(sql, exit.updatedAt);
  }

  async get(sql: TailnetSql, profileId: string): Promise<TailnetProfileRow | undefined> {
    const rows: TailnetQuery = await sql.query('SELECT profile_id, display_name, account_id, created_order, ' +
      'selected, authenticated, stopped, recovery, updated_at FROM profile WHERE profile_id = ?', [profileId]);
    try {
      return rows.next() ? this.readProfileRow(rows) : undefined;
    } finally {
      rows.close();
    }
  }

  // 新增保留插入顺序，更新不改变创建顺序；两者都只影响目标账号行。
  async saveProfile(sql: TailnetSql, profile: TailnetProfileRow, updatedAt: number): Promise<void> {
    const existing: TailnetProfileRow | undefined = await this.get(sql, profile.profileId);
    if (existing === undefined) {
      const order: number = await this.nextCreatedOrder(sql);
      await sql.execute('INSERT INTO profile(profile_id, display_name, account_id, created_order, selected, ' +
        'authenticated, stopped, recovery, updated_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [profile.profileId, profile.displayName, profile.accountId, order, profile.selected ? 1 : 0,
          profile.authenticated ? 1 : 0, profile.stopped ? 1 : 0, profile.recovery, updatedAt]);
    } else {
      // 授权/断开标记由专用入口维护，普通保存不覆盖其他进程刚写入的值。
      // account_id 只在有值时更新，空值不会抹掉已记录的身份。
      if (profile.accountId.length > 0) {
        await sql.execute('UPDATE profile SET display_name = ?, account_id = ?, selected = ?, recovery = ?, ' +
          'updated_at = ? WHERE profile_id = ?',
          [profile.displayName, profile.accountId, profile.selected ? 1 : 0, profile.recovery, updatedAt,
            profile.profileId]);
      } else {
        await sql.execute('UPDATE profile SET display_name = ?, selected = ?, recovery = ?, updated_at = ? ' +
          'WHERE profile_id = ?',
          [profile.displayName, profile.selected ? 1 : 0, profile.recovery, updatedAt, profile.profileId]);
      }
    }
    await this.bumpDocumentVersion(sql, updatedAt);
  }

  // 授权与断开意图只更新目标行，不重写恢复配置或其他账号。
  async setAuthenticated(sql: TailnetSql, profileId: string, authenticated: boolean,
    updatedAt: number): Promise<void> {
    await sql.execute('UPDATE profile SET authenticated = ?, updated_at = ? WHERE profile_id = ?',
      [authenticated ? 1 : 0, updatedAt, profileId]);
  }

  // 账号 ID 独立成列：显示名可编辑，身份比对只能依据授权返回的 ID。
  async setAccountId(sql: TailnetSql, profileId: string, accountId: string,
    updatedAt: number): Promise<void> {
    await sql.execute('UPDATE profile SET account_id = ?, updated_at = ? WHERE profile_id = ?',
      [accountId, updatedAt, profileId]);
  }

  async setStopped(sql: TailnetSql, profileId: string, stopped: boolean, updatedAt: number): Promise<void> {
    await sql.execute('UPDATE profile SET stopped = ?, updated_at = ? WHERE profile_id = ?',
      [stopped ? 1 : 0, updatedAt, profileId]);
  }

  async clearStatus(sql: TailnetSql, profileId: string): Promise<void> {
    await sql.execute('DELETE FROM profile_status WHERE profile_id = ?', [profileId]);
  }

  // 勾选集合整体提交：先清空再逐条置位，避免部分更新留下多选状态。
  async setSelection(sql: TailnetSql, ids: string[], desiredRecovery: Map<string, string>,
    updatedAt: number): Promise<void> {
    for (const id of ids) {
      if (await this.get(sql, id) === undefined) {
        throw new Error('Selection contains an unknown profile');
      }
      if ((desiredRecovery.get(id) ?? '').length === 0) {
        throw new Error('Missing projected recovery');
      }
    }
    await sql.execute('UPDATE profile SET selected = 0', []);
    for (const id of ids) {
      await sql.execute('UPDATE profile SET selected = 1, recovery = ?, updated_at = ? WHERE profile_id = ?',
        [desiredRecovery.get(id) ?? '', updatedAt, id]);
    }
    await this.bumpDocumentVersion(sql, updatedAt);
  }

  // 删除账号同时清理到期状态；出口与勾选引用不会留下悬空记录。
  async removeMany(sql: TailnetSql, ids: string[], updatedAt: number): Promise<void> {
    for (const id of ids) {
      await sql.execute('DELETE FROM profile WHERE profile_id = ?', [id]);
      await sql.execute('DELETE FROM profile_status WHERE profile_id = ?', [id]);
    }
    const exit: TailnetExitRow = await this.readExit(sql);
    if (ids.includes(exit.profileId)) {
      await this.writeSetting(sql, EXIT_PROFILE_KEY, '');
      await this.writeSetting(sql, EXIT_ADDRESS_KEY, '');
      await this.writeSetting(sql, EXIT_UPDATED_AT_KEY, `${updatedAt}`);
    }
    await this.bumpDocumentVersion(sql, updatedAt);
  }

  async saveStatus(sql: TailnetSql, profileId: string, keyExpiresAt: number, status: string,
    updatedAt: number): Promise<void> {
    // 状态快照可能来自另一进程的旧镜像；缺少授权状态时保留数据库中的明确标记。
    const existing: TailnetStatusRow | undefined = await this.readStatus(sql, profileId);
    const preserved: string = this.mergeAuthorizationState(status, existing?.status ?? '');
    const expiry: number = keyExpiresAt > 0 ? keyExpiresAt : existing?.keyExpiresAt ?? 0;
    await sql.execute('INSERT OR REPLACE INTO profile_status(profile_id, key_expires_at, status, updated_at) ' +
      'VALUES(?, ?, ?, ?)', [profileId, expiry, preserved, updatedAt]);
  }

  // 显式授权状态只由注册表在确认登录结果后写入，普通产品快照不能代替它。
  async saveAuthorizationState(sql: TailnetSql, profileId: string, state: string,
    updatedAt: number, keyExpiresAt?: number): Promise<void> {
    const existing: TailnetStatusRow | undefined = await this.readStatus(sql, profileId);
    const priorState: string = this.authorizationState(existing?.status ?? '');
    const effectiveState: string = priorState === 'expired' && state !== 'valid' ? 'expired' :
      priorState === 'loginRequired' && state !== 'expired' && state !== 'valid' ? 'loginRequired' : state;
    const status: string = this.mergeAuthorizationState(existing?.status ?? '', '', effectiveState);
    const expiry: number = keyExpiresAt !== undefined ? keyExpiresAt : existing?.keyExpiresAt ?? 0;
    await sql.execute('INSERT OR REPLACE INTO profile_status(profile_id, key_expires_at, status, updated_at) ' +
      'VALUES(?, ?, ?, ?)', [profileId, expiry, status, updatedAt]);
  }

  // 仅接受有限状态白名单；无法解析的历史快照原样保留其他数据。
  private mergeAuthorizationState(nextStatus: string, existingStatus: string, explicit?: string): string {
    const allowed: string[] = ['valid', 'expiring', 'expired', 'loginRequired', 'unknown'];
    let next: Record<string, Object> = {};
    let existing: Record<string, Object> = {};
    try { next = JSON.parse(nextStatus) as Record<string, Object>; } catch (_) {}
    try { existing = JSON.parse(existingStatus) as Record<string, Object>; } catch (_) {}
    const existingState: Object | undefined = existing['authorizationState'];
    const stickyInvalid: boolean = existingState === 'expired' || existingState === 'loginRequired';
    const nextState: Object | undefined = stickyInvalid ? existingState :
      explicit ?? next['authorizationState'] ?? existingState;
    if (typeof nextState === 'string' && allowed.includes(nextState)) {
      next['authorizationState'] = nextState;
      return JSON.stringify(next);
    }
    if (typeof existing['authorizationState'] === 'string' &&
        allowed.includes(existing['authorizationState'] as string)) {
      next['authorizationState'] = existing['authorizationState'];
    }
    return JSON.stringify(next);
  }

  private authorizationState(status: string): string {
    try {
      const snapshot: Record<string, Object> = JSON.parse(status) as Record<string, Object>;
      const state: Object | undefined = snapshot['authorizationState'];
      return typeof state === 'string' ? state : '';
    } catch (_) {
      return '';
    }
  }

  async readStatus(sql: TailnetSql, profileId: string): Promise<TailnetStatusRow | undefined> {
    const rows: TailnetQuery = await sql.query(
      'SELECT key_expires_at, status, updated_at FROM profile_status WHERE profile_id = ?', [profileId]);
    try {
      if (!rows.next()) {
        return undefined;
      }
      const row: TailnetStatusRow = new TailnetStatusRow();
      row.keyExpiresAt = rows.getLong(0) as number;
      row.status = rows.getString(1);
      row.updatedAt = rows.getLong(2) as number;
      return row;
    } finally {
      rows.close();
    }
  }

  async readMeta(sql: TailnetSql, key: string): Promise<string> {
    const rows: TailnetQuery = await sql.query('SELECT value FROM meta WHERE key = ?', [key]);
    try {
      return rows.next() ? rows.getString(0) : '';
    } finally {
      rows.close();
    }
  }

  // 探针专用：受控的原始写入，只由 debug 探针调用。
  async executeRaw(sql: TailnetSql, statement: string,
    args: Array<relationalStore.ValueType>): Promise<void> {
    await sql.execute(statement, args);
  }

  async writeMeta(sql: TailnetSql, key: string, value: string): Promise<void> {
    await sql.execute('INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)', [key, value]);
  }

  // 批量导入只在空库执行；同一事务内写入账号、勾选、出口与版本号。
  async importProfiles(sql: TailnetSql, profiles: TailnetProfileRow[], selectedIds: string[],
    exit: TailnetExitRow | undefined, updatedAt: number): Promise<void> {
    let order: number = 0;
    for (const profile of profiles) {
      order++;
      await sql.execute('INSERT INTO profile(profile_id, display_name, account_id, created_order, selected, ' +
        'authenticated, stopped, recovery, updated_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [profile.profileId, profile.displayName, profile.accountId, order,
          selectedIds.includes(profile.profileId) ? 1 : 0,
          profile.authenticated ? 1 : 0, profile.stopped ? 1 : 0, profile.recovery, updatedAt]);
    }
    if (exit !== undefined && exit.profileId.length > 0 && selectedIds.includes(exit.profileId)) {
      await this.writeSetting(sql, EXIT_PROFILE_KEY, exit.profileId);
      await this.writeSetting(sql, EXIT_ADDRESS_KEY, exit.address);
      await this.writeSetting(sql, EXIT_UPDATED_AT_KEY, `${exit.updatedAt > 0 ? exit.updatedAt : updatedAt}`);
    }
    await this.bumpDocumentVersion(sql, updatedAt);
  }

  private async nextCreatedOrder(sql: TailnetSql): Promise<number> {
    const rows: TailnetQuery = await sql.query('SELECT COALESCE(MAX(created_order), 0) + 1 FROM profile', []);
    try {
      return rows.next() ? rows.getLong(0) as number : 1;
    } finally {
      rows.close();
    }
  }

  private readProfileRow(rows: TailnetQuery): TailnetProfileRow {
    const profile: TailnetProfileRow = new TailnetProfileRow();
    profile.profileId = rows.getString(0);
    profile.displayName = rows.getString(1);
    profile.accountId = rows.getString(2);
    profile.createdOrder = rows.getLong(3) as number;
    profile.selected = rows.getLong(4) === 1;
    profile.authenticated = rows.getLong(5) === 1;
    profile.stopped = rows.getLong(6) === 1;
    profile.recovery = rows.getString(7);
    profile.updatedAt = rows.getLong(8) as number;
    return profile;
  }
}

// 平台 ResultSet 到契约的适配；列顺序由查询语句固定。
class RdbQuery implements TailnetQuery {
  private rows: relationalStore.ResultSet;

  constructor(rows: relationalStore.ResultSet) {
    this.rows = rows;
  }

  get rowCount(): number {
    return this.rows.rowCount;
  }

  goToFirstRow(): boolean {
    return this.rows.goToFirstRow();
  }

  next(): boolean {
    return this.rows.goToNextRow();
  }

  getString(columnIndex: number): string {
    return this.rows.getString(columnIndex);
  }

  getLong(columnIndex: number): number {
    return this.rows.getLong(columnIndex);
  }

  close(): void {
    this.rows.close();
  }
}

class SqlOnly implements TailnetSql {
  private transaction: relationalStore.Transaction;

  constructor(transaction: relationalStore.Transaction) {
    this.transaction = transaction;
  }

  async execute(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ValueType> {
    return this.transaction.execute(sql, args);
  }

  async query(sql: string, args: Array<relationalStore.ValueType>): Promise<TailnetQuery> {
    return new RdbQuery(await this.transaction.querySql(sql, args));
  }
}

// 单进程共享句柄，避免同库重复打开；UI 与 Extension 各自进程独立打开。
class RdbSession implements TailnetTransactional {
  private store: relationalStore.RdbStore;

  constructor(store: relationalStore.RdbStore) {
    this.store = store;
  }

  async execute(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ValueType> {
    return this.store.execute(sql, args);
  }

  async query(sql: string, args: Array<relationalStore.ValueType>): Promise<TailnetQuery> {
    return new RdbQuery(await this.store.querySql(sql, args));
  }

  async transact<T>(work: (sql: TailnetSql) => Promise<T>): Promise<T> {
    const transaction: relationalStore.Transaction = await this.store.createTransaction();
    const session: TailnetSql = new SqlOnly(transaction);
    try {
      const result: T = await work(session);
      await transaction.commit();
      return result;
    } catch (error) {
      await transaction.rollback().catch((): void => {
      });
      throw error as Error;
    }
  }

  async close(): Promise<void> {
    await this.store.close();
  }
}

const sessions: Map<string, TailnetTransactional> = new Map();
const openings: Map<string, Promise<TailnetTransactional>> = new Map();

// 同一进程内按「数据目录 + 库名」共享句柄；UI 与 Extension 各自进程独立打开。
// 目录参与键值让主机测试与 debug 隔离库互不串用。
function sessionKey(context: common.Context, databaseName: string): string {
  return `${context.filesDir}:${databaseName}`;
}

export async function openTailnetSession(context: common.Context,
  databaseName: string = TAILNET_DATABASE_NAME): Promise<TailnetTransactional> {
  const key: string = sessionKey(context, databaseName);
  const existing: TailnetTransactional | undefined = sessions.get(key);
  if (existing !== undefined) {
    return existing;
  }
  const pending: Promise<TailnetTransactional> | undefined = openings.get(key);
  const opening: Promise<TailnetTransactional> = pending !== undefined ? pending : createSession(context, databaseName);
  openings.set(key, opening);
  const session: TailnetTransactional = await opening;
  sessions.set(key, session);
  openings.delete(key);
  return session;
}

async function createSession(context: common.Context, databaseName: string): Promise<TailnetTransactional> {
  const shared: common.Context = await application.createModuleContext(context.getApplicationContext(), 'entry');
  const config: relationalStore.StoreConfig = {
    name: databaseName,
    securityLevel: relationalStore.SecurityLevel.S3,
    encrypt: true,
    allowRebuild: false
  };
  const store: relationalStore.RdbStore = await relationalStore.getRdbStore(shared, config);
  const session: RdbSession = new RdbSession(store);
  if (store.version > TAILNET_SCHEMA_VERSION) {
    throw new Error('Tailnet 数据库版本高于当前应用，已保留原数据');
  }
  // 建表与补列始终执行：CREATE IF NOT EXISTS 与列检测都是幂等的，
  // 这样升级后新增列不会因为库版本未变而缺失。
  await new TailnetProfileRepositoryCore().ensureSchema(session);
  if (store.version < TAILNET_SCHEMA_VERSION) {
    store.version = TAILNET_SCHEMA_VERSION;
  }
  return session;
}

// 探针专用：释放并删除严格绑定的隔离库，不触碰产品库。
export async function closeTailnetSession(databaseName: string = TAILNET_DATABASE_NAME): Promise<void> {
  const session: TailnetTransactional | undefined = sessions.get(databaseName);
  sessions.delete(databaseName);
  openings.delete(databaseName);
  if (session !== undefined) {
    const closeable: TailnetClosable = session as Object as TailnetClosable;
    await closeable.close();
  }
}

export async function deleteTailnetSession(context: common.Context,
  databaseName: string = TAILNET_DATABASE_NAME): Promise<void> {
  const shared: common.Context = await application.createModuleContext(context.getApplicationContext(), 'entry');
  const config: relationalStore.StoreConfig = {
    name: databaseName,
    securityLevel: relationalStore.SecurityLevel.S3,
    encrypt: true,
    allowRebuild: false
  };
  await relationalStore.deleteRdbStore(shared, config);
}
