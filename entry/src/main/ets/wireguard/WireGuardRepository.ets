import { application, common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { WireGuardConfig, WireGuardConfigError, WireGuardDuplicateNameError, parseWireGuardConfig, serializeWireGuardConfig,
  validateWireGuardConfig } from './WireGuardConfig';

// G1 多配置仓库：单加密 RDB，UI 与 VPN Extension 各自打开同库，密钥由系统管理。
// 记录只存序列化配置，私钥不写入 preferences、文件或日志。
export const WIREGUARD_DATABASE_NAME: string = 'homoxnet.wireguard.v2.db';
export const WIREGUARD_SCHEMA_VERSION: number = 1;
export const WIREGUARD_DEFAULT_METRIC: number = 100;
export const WIREGUARD_LEGACY_ALIAS: string = 'homoxnet.wireguard.config.v1';
// 固定迁移标识：同一库只会成功导入一次旧 Asset 配置。
export const WIREGUARD_MIGRATION_ID: string = 'asset-v1-to-rdb-v1';
const MIGRATION_COMMITTED: string = 'committed';
const MIGRATION_CLEANED: string = 'cleaned';
const SETTING_DEFAULT_DNS: string = 'defaultDnsTunnelId';

// 查询结果是平台 ResultSet 的最小投影，主机测试用真实 SQLite 实现同一契约。
export interface WireGuardQuery {
  rowCount: number;
  goToFirstRow(): boolean;
  next(): boolean;
  getString(columnIndex: number): string;
  getLong(columnIndex: number): number;
  close(): void;
}

export interface WireGuardSql {
  execute(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ValueType>;
  query(sql: string, args: Array<relationalStore.ValueType>): Promise<WireGuardQuery>;
}

// 事务包装由平台适配器提供；核心仓储只依赖这一契约，便于主机断言。
export interface WireGuardTransactional extends WireGuardSql {
  transact<T>(work: (sql: WireGuardSql) => Promise<T>): Promise<T>;
}

export class WireGuardTunnel {
  id: string = '';
  name: string = '';
  metric: number = WIREGUARD_DEFAULT_METRIC;
  selected: boolean = true;
  createdAt: number = 0;
  createdOrder: number = 0;
  updatedAt: number = 0;
  revision: number = 1;
  config: WireGuardConfig = new WireGuardConfig();

  clearSecrets(): void {
    this.config.clearSecrets();
  }
}

export class WireGuardSelection {
  selectedIds: string[] = [];
  defaultDnsTunnelId: string = '';
}

export class WireGuardMigrationResult {
  imported: boolean = false;
  alreadyMigrated: boolean = false;
  legacyFound: boolean = false;
  tunnelId: string = '';
}

// 记录损坏时明确失败，绝不静默删除用户配置。
function decodeConfig(text: string): WireGuardConfig {
  try {
    return parseWireGuardConfig(text);
  } catch (error) {
    throw new WireGuardConfigError('配置记录无法解析，已保留原始数据，请检查后重试');
  }
}

function normalizeName(name: string, config: WireGuardConfig): string {
  const trimmed: string = name.trim();
  if (trimmed.length > 0) {
    return trimmed.substring(0, 64);
  }
  const endpoint: string = config.endpoint;
  const separator: number = endpoint.lastIndexOf(':');
  const host: string = separator > 0 ? endpoint.substring(0, separator).replace('[', '').replace(']', '') :
    endpoint;
  return (host.length > 0 ? host : 'WireGuard').substring(0, 64);
}

function validMetric(metric: number): number {
  if (!Number.isSafeInteger(metric) || metric < 0 || metric > 65535) {
    throw new WireGuardConfigError('metric 必须是 0 到 65535 之间的整数');
  }
  return metric;
}

// 仓储核心：无平台依赖，主机测试注入同一份 SQL 契约。
export class WireGuardRepositoryCore {
  private tick: number = 0;

  // 编辑与创建都在同一毫秒时仍要能区分先后；40 位时钟字段之外再加本地序号。
  private timestamp(now: number): number {
    this.tick = this.tick >= 4095 ? 0 : this.tick + 1;
    return now * 4096 + this.tick;
  }

  async ensureSchema(sql: WireGuardSql): Promise<void> {
    await sql.execute('CREATE TABLE IF NOT EXISTS tunnel (' +
      'id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, metric INTEGER NOT NULL, selected INTEGER NOT NULL, ' +
      'created_at INTEGER NOT NULL, created_order INTEGER NOT NULL UNIQUE, updated_at INTEGER NOT NULL, ' +
      'revision INTEGER NOT NULL, config TEXT NOT NULL)', []);
    await sql.execute('CREATE TABLE IF NOT EXISTS setting (' +
      'key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)', []);
    await sql.execute('CREATE TABLE IF NOT EXISTS meta (' +
      'key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)', []);
  }

  async list(sql: WireGuardSql): Promise<WireGuardTunnel[]> {
    const rows: WireGuardQuery = await sql.query(
      'SELECT id, name, metric, selected, created_at, created_order, updated_at, revision, config ' +
      'FROM tunnel ORDER BY created_order', []);
    const tunnels: WireGuardTunnel[] = [];
    try {
      while (rows.next()) {
        tunnels.push(this.readRow(rows));
      }
    } finally {
      rows.close();
    }
    return tunnels;
  }

  async listSelected(sql: WireGuardSql): Promise<WireGuardTunnel[]> {
    const all: WireGuardTunnel[] = await this.list(sql);
    const selected: WireGuardTunnel[] = [];
    for (let index: number = 0; index < all.length; index++) {
      if (all[index].selected) {
        selected.push(all[index]);
      }
    }
    return selected;
  }

  async get(sql: WireGuardSql, id: string): Promise<WireGuardTunnel | undefined> {
    const rows: WireGuardQuery = await sql.query(
      'SELECT id, name, metric, selected, created_at, created_order, updated_at, revision, config ' +
      'FROM tunnel WHERE id = ?', [id]);
    let found: WireGuardTunnel | undefined = undefined;
    try {
      found = rows.next() ? this.readRow(rows) : undefined;
    } finally {
      rows.close();
    }
    return found;
  }

  // 选择集合允许全不选（单条与多条一致）；由调用方阻止 0 选择时发起连接。
  async setSelection(sql: WireGuardSql, ids: string[]): Promise<void> {
    const all: WireGuardTunnel[] = await this.list(sql);
    for (let index: number = 0; index < ids.length; index++) {
      let found: boolean = false;
      for (let other: number = 0; other < all.length; other++) {
        if (all[other].id === ids[index]) {
          found = true;
        }
      }
      if (!found) {
        throw new WireGuardConfigError('选择集合包含不存在的隧道');
      }
    }
    const enforced: string[] = ids;
    await sql.execute('UPDATE tunnel SET selected = 0', []);
    for (let index: number = 0; index < enforced.length; index++) {
      await sql.execute('UPDATE tunnel SET selected = 1 WHERE id = ?', [enforced[index]]);
    }
    const defaultDns: string = await this.defaultDnsTunnelId(sql);
    if (defaultDns.length > 0 && !enforced.includes(defaultDns)) {
      await this.setDefaultDns(sql, '');
    }
  }

  async selectedIds(sql: WireGuardSql): Promise<string[]> {
    const rows: WireGuardQuery = await sql.query(
      'SELECT id FROM tunnel WHERE selected = 1 ORDER BY created_order', []);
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

  async defaultDnsTunnelId(sql: WireGuardSql): Promise<string> {
    const rows: WireGuardQuery = await sql.query('SELECT value FROM setting WHERE key = ?', [SETTING_DEFAULT_DNS]);
    let value: string = '';
    try {
      value = rows.next() ? rows.getString(0) : '';
    } finally {
      rows.close();
    }
    return value;
  }

  // 默认 DNS 隧道必须存在且在本次已选集合内；空字符串表示使用系统网络 DNS。
  async setDefaultDns(sql: WireGuardSql, id: string): Promise<void> {
    if (id.length === 0) {
      await sql.execute('DELETE FROM setting WHERE key = ?', [SETTING_DEFAULT_DNS]);
      return;
    }
    const tunnel: WireGuardTunnel | undefined = await this.get(sql, id);
    if (tunnel === undefined) {
      throw new WireGuardConfigError('默认 DNS 隧道不存在');
    }
    if (!tunnel.selected) {
      throw new WireGuardConfigError('默认 DNS 隧道必须属于本次已选集合');
    }
    await sql.execute('INSERT OR REPLACE INTO setting(key, value) VALUES(?, ?)', [SETTING_DEFAULT_DNS, id]);
  }

  // 在写入事务内检查实际落库的名称，编辑时排除当前隧道。
  private async requireUniqueName(sql: WireGuardSql, name: string, tunnelId: string): Promise<void> {
    const rows: WireGuardQuery = await sql.query(
      'SELECT id FROM tunnel WHERE name = ? AND id <> ? LIMIT 1', [name, tunnelId]);
    try {
      if (rows.next()) {
        throw new WireGuardDuplicateNameError();
      }
    } finally {
      rows.close();
    }
  }

  // 创建返回新记录；createdOrder 单调递增，编辑不改变创建顺序。
  async create(sql: WireGuardSql, config: WireGuardConfig, name: string, metric: number,
    selected: boolean, now: number): Promise<WireGuardTunnel> {
    validateWireGuardConfig(config);
    const tunnel: WireGuardTunnel = new WireGuardTunnel();
    tunnel.id = util.generateRandomUUID(false);
    tunnel.name = normalizeName(name, config);
    await this.requireUniqueName(sql, tunnel.name, tunnel.id);
    tunnel.metric = validMetric(metric);
    tunnel.selected = selected;
    tunnel.createdAt = now;
    tunnel.createdOrder = await this.nextCreatedOrder(sql);
    tunnel.updatedAt = this.timestamp(now);
    tunnel.revision = 1;
    tunnel.config = config;
    await sql.execute('INSERT INTO tunnel(id, name, metric, selected, created_at, created_order, updated_at, ' +
      'revision, config) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [tunnel.id, tunnel.name, tunnel.metric, selected ? 1 : 0, tunnel.createdAt, tunnel.createdOrder,
        tunnel.updatedAt, tunnel.revision, serializeWireGuardConfig(config)]);
    const created: WireGuardTunnel | undefined = await this.get(sql, tunnel.id);
    if (created === undefined || created.revision !== 1 || created.createdOrder !== tunnel.createdOrder) {
      throw new WireGuardConfigError('隧道写入校验失败，请重试');
    }
    return created;
  }

  // 乐观并发：revision 不匹配即拒绝，避免两个编辑器互相覆盖。
  async update(sql: WireGuardSql, id: string, expectedRevision: number, config: WireGuardConfig,
    name: string, metric: number, now: number): Promise<WireGuardTunnel> {
    validateWireGuardConfig(config);
    const current: WireGuardTunnel | undefined = await this.get(sql, id);
    if (current === undefined) {
      throw new WireGuardConfigError('隧道不存在，可能已被删除');
    }
    if (current.revision !== expectedRevision) {
      throw new WireGuardConfigError('配置已被其他窗口修改，请重新打开编辑器');
    }
    const normalizedName: string = normalizeName(name, config);
    await this.requireUniqueName(sql, normalizedName, id);
    await sql.execute('UPDATE tunnel SET name = ?, metric = ?, config = ?, updated_at = ?, revision = revision + 1 ' +
      'WHERE id = ? AND revision = ?',
      [normalizedName, validMetric(metric), serializeWireGuardConfig(config), this.timestamp(now),
        id, expectedRevision]);
    const updated: WireGuardTunnel | undefined = await this.get(sql, id);
    // 创建顺序与创建时间在编辑后必须保持稳定。
    if (updated === undefined || updated.revision !== expectedRevision + 1 ||
        updated.createdOrder !== current.createdOrder || updated.createdAt !== current.createdAt) {
      throw new WireGuardConfigError('隧道更新校验失败，请重试');
    }
    return updated;
  }

  // 删除同时清理默认 DNS 指向，避免留下悬空引用。
  async remove(sql: WireGuardSql, id: string): Promise<void> {
    const current: WireGuardTunnel | undefined = await this.get(sql, id);
    if (current === undefined) {
      throw new WireGuardConfigError('隧道不存在，可能已被删除');
    }
    await sql.execute('DELETE FROM tunnel WHERE id = ?', [id]);
    if (await this.defaultDnsTunnelId(sql) === id) {
      await sql.execute('DELETE FROM setting WHERE key = ?', [SETTING_DEFAULT_DNS]);
    }
  }

  // 批量删除：逐条校验后整体执行，任一失败抛错由事务回滚；默认 DNS
  // 指向被删除隧道时一并清理。
  async removeMany(sql: WireGuardSql, ids: string[]): Promise<void> {
    for (let index: number = 0; index < ids.length; index++) {
      const current: WireGuardTunnel | undefined = await this.get(sql, ids[index]);
      if (current === undefined) {
        throw new WireGuardConfigError('隧道不存在，可能已被删除');
      }
    }
    for (let index: number = 0; index < ids.length; index++) {
      await sql.execute('DELETE FROM tunnel WHERE id = ?', [ids[index]]);
    }
    const defaultDns: string = await this.defaultDnsTunnelId(sql);
    if (defaultDns.length > 0 && ids.includes(defaultDns)) {
      await sql.execute('DELETE FROM setting WHERE key = ?', [SETTING_DEFAULT_DNS]);
    }
  }

  // 兼容单配置调用方：仅有一条时就地更新，否则新建。
  async upsertSingle(sql: WireGuardSql, config: WireGuardConfig, name: string, metric: number,
    now: number): Promise<WireGuardTunnel> {
    const all: WireGuardTunnel[] = await this.list(sql);
    if (all.length > 1) {
      throw new WireGuardConfigError('存在多条隧道，请使用多配置编辑器');
    }
    if (all.length === 1) {
      return this.update(sql, all[0].id, all[0].revision, config, name.length > 0 ? name : all[0].name,
        metric, now);
    }
    return this.create(sql, config, name, metric, true, now);
  }
  // 迁移记录读取；探针与产品迁移共用同一标识。
  async migrationState(sql: WireGuardSql): Promise<string> {    const rows: WireGuardQuery = await sql.query('SELECT value FROM meta WHERE key = ?', [WIREGUARD_MIGRATION_ID]);
    let value: string = '';
    try {
      value = rows.next() ? rows.getString(0) : '';
    } finally {
      rows.close();
    }
    return value;
  }

  // 事务内导入旧配置：固定迁移标识 + 唯一插入，重试不会产生重复记录。
  async applyLegacyImport(sql: WireGuardSql, configText: string, now: number): Promise<WireGuardMigrationResult> {
    const result: WireGuardMigrationResult = new WireGuardMigrationResult();
    const state: string = await this.migrationState(sql);
    if (state === MIGRATION_COMMITTED || state === MIGRATION_CLEANED) {
      result.alreadyMigrated = true;
      return result;
    }
    const config: WireGuardConfig = decodeConfig(configText);
    // 迁移只处理空库，避免覆盖用户后来手工添加的隧道。
    if ((await this.list(sql)).length > 0) {
      await sql.execute('INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)',
        [WIREGUARD_MIGRATION_ID, MIGRATION_COMMITTED]);
      result.alreadyMigrated = true;
      return result;
    }
    const tunnel: WireGuardTunnel = await this.create(sql, config, '旧配置', WIREGUARD_DEFAULT_METRIC, true, now);
    await sql.execute('INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)', [WIREGUARD_MIGRATION_ID, MIGRATION_COMMITTED]);
    result.imported = true;
    result.legacyFound = true;
    result.tunnelId = tunnel.id;
    return result;
  }

  // 补清理阶段可重入：已提交后再次调用只返回已迁移标记。
  async markLegacyCleaned(sql: WireGuardSql): Promise<void> {
    await sql.execute('INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)', [WIREGUARD_MIGRATION_ID, MIGRATION_CLEANED]);
  }

  // 仓储一致性检查：只返回计数与一致性结论，不含任何配置内容。
  async audit(sql: WireGuardSql): Promise<string> {
    const all: WireGuardTunnel[] = await this.list(sql);
    const ids = new Set<string>();
    const orders = new Set<string>();
    let selected: number = 0;
    let invalid: number = 0;
    for (let index: number = 0; index < all.length; index++) {
      ids.add(all[index].id);
      orders.add(all[index].createdOrder.toString());
      if (all[index].selected) {
        selected++;
      }
      if (all[index].id.length !== 36 || all[index].createdOrder <= 0 || all[index].revision <= 0) {
        invalid++;
      }
    }
    const defaultDns: string = await this.defaultDnsTunnelId(sql);
    const migrated: string = await this.migrationState(sql);
    return `tunnels=${all.length}|unique_ids=${ids.size}|unique_orders=${orders.size}|selected=${selected}` +
      `|invalid=${invalid}|defaultDns=${defaultDns.length > 0 ? 'set' : 'none'}|migration=` +
      `${migrated.length > 0 ? migrated : 'none'}`;
  }

  private readRow(rows: WireGuardQuery): WireGuardTunnel {
    const tunnel: WireGuardTunnel = new WireGuardTunnel();
    tunnel.id = rows.getString(0);
    tunnel.name = rows.getString(1);
    tunnel.metric = rows.getLong(2) as number;
    tunnel.selected = rows.getLong(3) === 1;
    tunnel.createdAt = rows.getLong(4) as number;
    tunnel.createdOrder = rows.getLong(5) as number;
    tunnel.updatedAt = rows.getLong(6) as number;
    tunnel.revision = rows.getLong(7) as number;
    tunnel.config = decodeConfig(rows.getString(8));
    return tunnel;
  }

  private async nextCreatedOrder(sql: WireGuardSql): Promise<number> {
    const rows: WireGuardQuery = await sql.query('SELECT COALESCE(MAX(created_order), 0) + 1 FROM tunnel', []);
    let order: number = 1;
    try {
      order = rows.next() ? rows.getLong(0) as number : 1;
    } finally {
      rows.close();
    }
    return order;
  }
}

// 平台 ResultSet 到契约的适配；列顺序由查询语句固定。
class RdbQuery implements WireGuardQuery {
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

// 单进程内共享句柄，避免同库重复打开；UI 与 Extension 各自进程独立打开。
class RdbSession implements WireGuardTransactional {
  private store: relationalStore.RdbStore;

  constructor(store: relationalStore.RdbStore) {
    this.store = store;
  }

  async execute(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ValueType> {
    return this.store.execute(sql, args);
  }

  async query(sql: string, args: Array<relationalStore.ValueType>): Promise<WireGuardQuery> {
    return new RdbQuery(await this.store.querySql(sql, args));
  }

  async transact<T>(work: (sql: WireGuardSql) => Promise<T>): Promise<T> {
    const transaction: relationalStore.Transaction = await this.store.createTransaction();
    const session: SqlOnly = new SqlOnly(transaction);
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

// 事务内部只需要 execute/query，不含嵌套事务。
class SqlOnly implements WireGuardSql {
  private transaction: relationalStore.Transaction;

  constructor(transaction: relationalStore.Transaction) {
    this.transaction = transaction;
  }

  async execute(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ValueType> {
    return this.transaction.execute(sql, args);
  }

  async query(sql: string, args: Array<relationalStore.ValueType>): Promise<WireGuardQuery> {
    return new RdbQuery(await this.transaction.querySql(sql, args));
  }
}

let sharedSessions: Map<string, WireGuardTransactional> = new Map();
let sharedOpenings: Map<string, Promise<WireGuardTransactional>> = new Map();

// UI 与 Extension 统一使用 entry 模块 Context 定位同库；禁止各自猜测路径。
// 同一数据库的并发打开请求共用会话。
async function openSession(context: common.Context, databaseName: string): Promise<WireGuardTransactional> {
  const existing: WireGuardTransactional | undefined = sharedSessions.get(databaseName);
  if (existing !== undefined) {
    return existing;
  }
  const pending: Promise<WireGuardTransactional> | undefined = sharedOpenings.get(databaseName);
  const opening: Promise<WireGuardTransactional> = pending !== undefined ? pending :
    createSession(context, databaseName);
  sharedOpenings.set(databaseName, opening);
  const session: WireGuardTransactional = await opening;
  sharedSessions.set(databaseName, session);
  sharedOpenings.delete(databaseName);
  return session;
}

async function createSession(context: common.Context, databaseName: string): Promise<WireGuardTransactional> {
  const shared: common.Context = await application.createModuleContext(context.getApplicationContext(), 'entry');
  const config: relationalStore.StoreConfig = {
    name: databaseName,
    securityLevel: relationalStore.SecurityLevel.S3,
    encrypt: true,
    allowRebuild: false
  };
  const store: relationalStore.RdbStore = await relationalStore.getRdbStore(shared, config);
  const session: RdbSession = new RdbSession(store);
  if (store.version < WIREGUARD_SCHEMA_VERSION) {
    await new WireGuardRepositoryCore().ensureSchema(session);
    store.version = WIREGUARD_SCHEMA_VERSION;
  }
  return session;
}

export class WireGuardRepository {
  private context: common.Context;
  private databaseName: string;
  private core: WireGuardRepositoryCore = new WireGuardRepositoryCore();

  constructor(context: common.Context, databaseName: string = WIREGUARD_DATABASE_NAME) {
    this.context = context;
    this.databaseName = databaseName;
  }

  private async session(): Promise<WireGuardTransactional> {
    return openSession(this.context, this.databaseName);
  }

  async list(): Promise<WireGuardTunnel[]> {
    return this.core.list(await this.session());
  }

  async listSelected(): Promise<WireGuardTunnel[]> {
    return this.core.listSelected(await this.session());
  }

  async selection(): Promise<WireGuardSelection> {
    const session: WireGuardTransactional = await this.session();
    const selection: WireGuardSelection = new WireGuardSelection();
    selection.selectedIds = await this.core.selectedIds(session);
    selection.defaultDnsTunnelId = await this.core.defaultDnsTunnelId(session);
    return selection;
  }

  async create(config: WireGuardConfig, name: string = '', metric: number = WIREGUARD_DEFAULT_METRIC,
    selected: boolean = true): Promise<WireGuardTunnel> {
    const session: WireGuardTransactional = await this.session();
    return session.transact((sql: WireGuardSql): Promise<WireGuardTunnel> =>
    this.core.create(sql, config, name, metric, selected, Date.now()));
  }

  async update(id: string, expectedRevision: number, config: WireGuardConfig, name: string,
    metric: number): Promise<WireGuardTunnel> {
    const session: WireGuardTransactional = await this.session();
    return session.transact((sql: WireGuardSql): Promise<WireGuardTunnel> =>
    this.core.update(sql, id, expectedRevision, config, name, metric, Date.now()));
  }

  async remove(id: string): Promise<void> {
    const session: WireGuardTransactional = await this.session();
    await session.transact((sql: WireGuardSql): Promise<void> => this.core.remove(sql, id));
  }

  async removeMany(ids: string[]): Promise<void> {
    const session: WireGuardTransactional = await this.session();
    await session.transact((sql: WireGuardSql): Promise<void> => this.core.removeMany(sql, ids));
  }

  async setSelection(ids: string[]): Promise<void> {
    const session: WireGuardTransactional = await this.session();
    await session.transact((sql: WireGuardSql): Promise<void> => this.core.setSelection(sql, ids));
  }

  async setDefaultDns(id: string): Promise<void> {
    const session: WireGuardTransactional = await this.session();
    await session.transact((sql: WireGuardSql): Promise<void> => this.core.setDefaultDns(sql, id));
  }

  async upsertSingle(config: WireGuardConfig, name: string = ''): Promise<WireGuardTunnel> {
    const session: WireGuardTransactional = await this.session();
    return session.transact((sql: WireGuardSql): Promise<WireGuardTunnel> =>
    this.core.upsertSingle(sql, config, name, WIREGUARD_DEFAULT_METRIC, Date.now()));
  }

  async audit(): Promise<string> {
    return this.core.audit(await this.session());
  }

  async migrationState(): Promise<string> {
    return this.core.migrationState(await this.session());
  }

  // 迁移在单事务内完成；提交后再读校验，校验失败仍抛错并保留旧记录。
  async migrateLegacy(legacyText: string): Promise<WireGuardMigrationResult> {
    const session: WireGuardTransactional = await this.session();
    const result: WireGuardMigrationResult = await session.transact((sql: WireGuardSql): Promise<WireGuardMigrationResult> =>
    this.core.applyLegacyImport(sql, legacyText, Date.now()));
    if (result.imported) {
      const rows: WireGuardTunnel[] = await this.core.list(session);
      let verified: boolean = false;
      for (let index: number = 0; index < rows.length; index++) {
        if (rows[index].id === result.tunnelId && rows[index].selected) {
          verified = true;
        }
      }
      if (!verified) {
        throw new WireGuardConfigError('迁移写入校验失败，旧配置仍保留');
      }
    }
    return result;
  }

  async markLegacyCleaned(): Promise<void> {
    const session: WireGuardTransactional = await this.session();
    await session.transact((sql: WireGuardSql): Promise<void> => this.core.markLegacyCleaned(sql));
  }
}
