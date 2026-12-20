import { application, common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';

// Taildrop 收件箱的持久历史与收件缓存约定：UI 与 VPN Extension 各自进程打开同一
// 加密 RDB（经 entry 模块上下文定位），文件本体只存放在应用缓存目录，元数据跨进程共享。
export const TAILDROP_INBOX_DATABASE_NAME: string = 'homoxnet.taildrop.v1.db';
export const TAILDROP_INBOX_SCHEMA_VERSION: number = 1;
// 缓存子目录名固定，Extension 写入与 UI 读取不得各自拼接路径。
const CACHE_LEAF: string = 'taildrop-inbox';
const FILE_MISSING: number = 13900002;
const FILE_EXISTS: number = 13900015;
const MAX_DISPLAY_NAME: number = 160;
// 与另一进程事务冲突时的有限重试；超过后把错误交回调用方处理。
const WRITE_ATTEMPTS: number = 3;
// 暂存片段在删除/清除后需超过该宽限期才会真正 unlink，避免误删仍被写入的 .part。
const PART_CLEANUP_GRACE_MS: number = 60 * 1000;
// 仅 UUID.part 是暂存文件；正式文件也可能使用 .part 扩展名。
const PART_NAME_PATTERN: RegExp = /^[a-f0-9-]{36}\.part$/;

// 一条已落盘的收件记录。receivedAt 优先取原生上报的接收时间，
// recordedAt 固定为本机入库时间；cached 只在读取时按缓存文件实际存在与否计算。
export class TaildropInboxEntry {
  id: string = '';
  name: string = '';
  size: number = 0;
  receivedAt: number = 0;
  recordedAt: number = 0;
  source: string = '';
  profileId: string = '';
  cacheName: string = '';
  cached: boolean = false;
}

// 接收票据把「原生收件箱里的原始文件名」和「入库后的展示名」分开：
// 原生按原始文件名取件，展示名可因重名加序号。
export class TaildropInboxReceiveTicket {
  id: string = '';
  // 稳定去重键：同一 incomingId 只允许导入一次，重试复用同一 entry id。
  incomingId: string = '';
  profileId: string = '';
  generation: number = 0;
  sourceName: string = '';
  displayName: string = '';
  cacheName: string = '';
  partPath: string = '';
  finalPath: string = '';
  source: string = '';
  nativeReceivedAt: number = 0;
}

// 清除发生后，之前开始写入的接收必须放弃并删除缓存，避免条目在清除后复活。
// Extension 收到后应直接 ack 原生收件，不再重试导入。
export class TaildropInboxClearedError extends Error {
  constructor() { super('Taildrop inbox was cleared'); }
}

// 该 (profileId, incomingId) 已入库：仅表示重复导入，Extension 应立即 ack 原生收件。
export class TaildropInboxAlreadyImportedError extends Error {
  constructor() { super('Taildrop inbox receipt was already imported'); }
}

// 待 ack 的收件引用：Extension 用它删除原生收件箱条目，成功后调用 forgetReceipt。
// committed 表示已入库但本机未 ack，deleted 表示记录已被删除或清除。
export class TaildropInboxReceiptRef {
  incomingId: string = '';
  status: string = '';
  nativeReceivedAt: number = 0;
}

// 事务内只需要执行与查询；平台实现见 InboxSession/InboxTransaction。
interface InboxSql {
  execute(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ValueType>;
  query(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ResultSet>;
}

class InboxTransaction implements InboxSql {
  private transaction: relationalStore.Transaction;

  constructor(transaction: relationalStore.Transaction) {
    this.transaction = transaction;
  }

  async execute(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ValueType> {
    return this.transaction.execute(sql, args);
  }

  async query(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ResultSet> {
    return this.transaction.querySql(sql, args);
  }
}

// 单个进程内共享同一库句柄；UI 与 Extension 是两个进程，各自打开但写同一份数据。
class InboxSession implements InboxSql {
  private store: relationalStore.RdbStore;

  constructor(store: relationalStore.RdbStore) {
    this.store = store;
  }

  async execute(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ValueType> {
    return this.store.execute(sql, args);
  }

  async query(sql: string, args: Array<relationalStore.ValueType>): Promise<relationalStore.ResultSet> {
    return this.store.querySql(sql, args);
  }

  // 删除、清空与接收入库都以同一事务提交，跨进程写由 SQLite 串行化。
  async transact<T>(work: (sql: InboxSql) => Promise<T>): Promise<T> {
    const transaction: relationalStore.Transaction = await this.store.createTransaction();
    try {
      const result: T = await work(new InboxTransaction(transaction));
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

// receipt 状态：pending 正在接收，committed 已入库，deleted 为等待 ack 的 tombstone。
class InboxReceiptRow {
  entryId: string = '';
  displayName: string = '';
  cacheName: string = '';
  status: string = '';
  nativeReceivedAt: number = 0;
  createdAt: number = 0;
}

const sharedSessions: Map<string, Promise<InboxSession>> = new Map<string, Promise<InboxSession>>();

// 复合主键 (profile_id, incoming_id) 是「该账号的这一份原生收件」的唯一去重键。
const SCHEMA_STATEMENTS: string[] = [
  'CREATE TABLE IF NOT EXISTS taildrop_inbox (' +
    'id TEXT PRIMARY KEY NOT NULL, file_name TEXT NOT NULL, byte_size INTEGER NOT NULL, ' +
    'received_at INTEGER NOT NULL, recorded_at INTEGER NOT NULL, source TEXT NOT NULL, ' +
    'profile_id TEXT NOT NULL, cache_name TEXT NOT NULL)',
  'CREATE TABLE IF NOT EXISTS taildrop_inbox_state (' +
    'id INTEGER PRIMARY KEY CHECK(id = 1), generation INTEGER NOT NULL)',
  'CREATE TABLE IF NOT EXISTS taildrop_receipt (' +
    'profile_id TEXT NOT NULL, incoming_id TEXT NOT NULL, entry_id TEXT NOT NULL, ' +
    'display_name TEXT NOT NULL, cache_name TEXT NOT NULL, status TEXT NOT NULL, ' +
    'native_received_at INTEGER NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, ' +
    'PRIMARY KEY (profile_id, incoming_id))',
  // 待删缓存的持久凭据：删除/清除后文件未能立即 unlink 时保留，供后续重试，避免孤立文件。
  'CREATE TABLE IF NOT EXISTS taildrop_cleanup (' +
    'cache_name TEXT PRIMARY KEY NOT NULL, entry_id TEXT NOT NULL, created_at INTEGER NOT NULL)',
  'INSERT OR IGNORE INTO taildrop_inbox_state (id, generation) VALUES (1, 0)'
];

// 清洗为单段文件名：拒绝路径分隔与控制字符，空名回落固定值；
// 超长时只截断名称主体并保留扩展名，避免系统按类型打开/另存时丢失类型。
function sanitizeFileName(value: string): string {
  const cleaned: string = value.replace(/[\\/\u0000-\u001f]/g, '_').trim();
  if (cleaned.length === 0 || cleaned === '.' || cleaned === '..') { return 'taildrop'; }
  if (cleaned.length <= MAX_DISPLAY_NAME) { return cleaned; }
  const extension: string = safeExtension(cleaned);
  // 扩展名过长（超过 16 字符）视为名称主体的一部分，只按总长截断。
  if (extension.length === 0 || extension.length > 16) {
    return cleaned.substring(0, MAX_DISPLAY_NAME);
  }
  const body: string = cleaned.substring(0, cleaned.length - extension.length);
  const keep: number = MAX_DISPLAY_NAME - extension.length;
  return `${body.substring(0, keep)}${extension}`;
}

// 缓存文件名保留原扩展名（仅字母数字），便于系统应用按类型打开。
function safeExtension(name: string): string {
  const dot: number = name.lastIndexOf('.');
  if (dot <= 0 || dot === name.length - 1) { return ''; }
  const extension: string = name.substring(dot + 1).toLowerCase();
  return /^[a-z0-9]{1,10}$/.test(extension) ? `.${extension}` : '';
}

// 重名不覆盖：同名记录追加「 (n)」，扩展名保持在末尾。
function numberedName(requested: string, index: number): string {
  const dot: number = requested.lastIndexOf('.');
  const base: string = dot > 0 ? requested.substring(0, dot) : requested;
  const extension: string = dot > 0 ? requested.substring(dot) : '';
  return `${base} (${index})${extension}`;
}

function delay(milliseconds: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout(resolve, milliseconds);
  });
}

// 待删缓存登记：与删除/清除同事务提交，保证文件删除失败后仍有持久凭据可重试。
async function registerCleanup(sql: InboxSql, cacheName: string, entryId: string): Promise<void> {
  if (cacheName.length === 0) { return; }
  await sql.execute('INSERT OR REPLACE INTO taildrop_cleanup (cache_name, entry_id, created_at) ' +
    'VALUES (?, ?, ?)', [cacheName, entryId, Date.now()]);
}

async function readGeneration(sql: InboxSql): Promise<number> {
  const rows: relationalStore.ResultSet = await sql.query(
    'SELECT generation FROM taildrop_inbox_state WHERE id = 1', []);
  try {
    return rows.goToFirstRow() ? rows.getLong(0) as number : 0;
  } finally {
    rows.close();
  }
}

async function readReceipt(sql: InboxSql, profileId: string, incomingId: string): Promise<InboxReceiptRow | undefined> {
  const rows: relationalStore.ResultSet = await sql.query(
    'SELECT entry_id, display_name, cache_name, status, native_received_at, created_at ' +
      'FROM taildrop_receipt WHERE profile_id = ? AND incoming_id = ?', [profileId, incomingId]);
  try {
    if (!rows.goToFirstRow()) { return undefined; }
    const receipt: InboxReceiptRow = new InboxReceiptRow();
    receipt.entryId = rows.getString(0);
    receipt.displayName = rows.getString(1);
    receipt.cacheName = rows.getString(2);
    receipt.status = rows.getString(3);
    receipt.nativeReceivedAt = rows.getLong(4) as number;
    receipt.createdAt = rows.getLong(5) as number;
    return receipt;
  } finally {
    rows.close();
  }
}

async function readCacheNames(sql: InboxSql, id: string): Promise<string[]> {
  const rows: relationalStore.ResultSet = id.length > 0 ?
    await sql.query('SELECT cache_name FROM taildrop_inbox WHERE id = ?', [id]) :
    await sql.query('SELECT cache_name FROM taildrop_inbox', []);
  const names: string[] = [];
  try {
    while (rows.goToNextRow()) { names.push(rows.getString(0)); }
  } finally {
    rows.close();
  }
  return names;
}

// 占用的展示名在事务内查询，避免并发入库选中同一个名字。
async function uniqueDisplayName(sql: InboxSql, requested: string, ownId: string): Promise<string> {
  const rows: relationalStore.ResultSet = await sql.query('SELECT id, file_name FROM taildrop_inbox', []);
  const used: Set<string> = new Set<string>();
  try {
    while (rows.goToNextRow()) {
      if (rows.getString(0) === ownId) { continue; }
      used.add(rows.getString(1).toLowerCase());
    }
  } finally {
    rows.close();
  }
  let candidate: string = requested;
  let index: number = 0;
  while (used.has(candidate.toLowerCase()) && index < 10000) {
    index++;
    candidate = numberedName(requested, index);
  }
  return candidate;
}

// 早于 recorded_at 列的中间版本库补列，保留已入库的收件；列已存在时不做改动。
async function ensureRecordedAtColumn(sql: InboxSql): Promise<void> {
  const rows: relationalStore.ResultSet = await sql.query("SELECT name FROM pragma_table_info('taildrop_inbox')", []);
  let present: boolean = false;
  try {
    while (rows.goToNextRow()) {
      if (rows.getString(0) === 'recorded_at') { present = true; }
    }
  } finally {
    rows.close();
  }
  if (!present) {
    // 旧行没有独立入库时间，先用接收时间回填，避免 NOT NULL 约束失败。
    await sql.execute('ALTER TABLE taildrop_inbox ADD COLUMN recorded_at INTEGER NOT NULL DEFAULT 0', []);
    await sql.execute('UPDATE taildrop_inbox SET recorded_at = received_at WHERE recorded_at = 0', []);
  }
}

async function createSession(context: common.Context, databaseName: string): Promise<InboxSession> {
  const shared: common.Context = await application.createModuleContext(context.getApplicationContext(), 'entry');
  const config: relationalStore.StoreConfig = {
    name: databaseName,
    securityLevel: relationalStore.SecurityLevel.S3,
    encrypt: true,
    allowRebuild: false
  };
  const store: relationalStore.RdbStore = await relationalStore.getRdbStore(shared, config);
  const session: InboxSession = new InboxSession(store);
  // 语句全部幂等：即使 version 已升过，也补建缺失的表，避免旧中间版本库缺少 receipt 表。
  for (const statement of SCHEMA_STATEMENTS) { await session.execute(statement, []); }
  await ensureRecordedAtColumn(session);
  if (store.version < TAILDROP_INBOX_SCHEMA_VERSION) {
    store.version = TAILDROP_INBOX_SCHEMA_VERSION;
  }
  return session;
}

async function openSession(context: common.Context, databaseName: string): Promise<InboxSession> {
  const existing: Promise<InboxSession> | undefined = sharedSessions.get(databaseName);
  if (existing !== undefined) { return existing; }
  const opening: Promise<InboxSession> = createSession(context, databaseName);
  sharedSessions.set(databaseName, opening);
  try {
    return await opening;
  } catch (error) {
    // 打开失败不缓存半初始化句柄，下次调用重新建库。
    sharedSessions.delete(databaseName);
    throw error as Error;
  }
}

// 收件箱仓储：UI 侧只读列表、删除、清空；Extension 侧用票据完成流式落盘后的入库。
// 跨进程协作约束：
// 1. beginReceive 以 (profileId, incomingId) 原子登记 receipt，已入库或待 ack 时返回 undefined，
//    Extension 应据此直接 ack 原生收件，避免 ack 失败或进程重启后导入第二条；
// 2. completeReceive 在同一事务内校验代次、receipt 状态与重名后入库；
// 3. 单删/清除只把 receipt 标成 tombstone，等 forgetReceipt 在 ack 成功后才真正移除；
// 4. remove/clear 同事务登记待删缓存（taildrop_cleanup），由 drainCleanup 反复重试到成功，
//    文件删除失败不会丢失清理线索；暂存片段需无 pending 回执且过宽限期才会删除。
export class TaildropInboxStore {
  private readonly context: common.Context;
  private readonly databaseName: string;
  // 显式 cacheDir 只供隔离测试使用；产品路径在 prepare() 时通过应用级模块上下文解析，
  // 保证 UI 与 VPN Extension 两个进程落在同一缓存目录。
  private cacheDirectory: string = '';
  private prepared: boolean = false;

  constructor(context: common.Context, databaseName: string = TAILDROP_INBOX_DATABASE_NAME,
    cacheDir: string = '') {
    this.context = context;
    this.databaseName = databaseName;
    if (cacheDir.length > 0) {
      this.cacheDirectory = `${cacheDir}/${CACHE_LEAF}`;
      this.prepared = true;
    }
  }

  // 两个进程都用应用级模块上下文解析 cacheDir；不能依赖各自传入的 UIAbility/Extension 上下文差异。
  async prepare(): Promise<void> {
    if (this.prepared) { return; }
    const shared: common.Context =
      await application.createModuleContext(this.context.getApplicationContext(), 'entry');
    this.cacheDirectory = `${shared.cacheDir}/${CACHE_LEAF}`;
    this.prepared = true;
  }

  private async session(): Promise<InboxSession> {
    await this.prepare();
    return openSession(this.context, this.databaseName);
  }

  // 原生命中票据的暂存路径固定由 entry_id 派生，因此回执本身即持有可重试的清理凭据，
  // 不需要额外保存绝对路径；cache_name 同样写进 receipt 行。
  // 缓存目录与缓存文件绝对路径由仓储统一给出；调用方须先 prepare() 再读取。
  cacheRoot(): string {
    return this.cacheDirectory;
  }

  cachePath(cacheName: string): string {
    return `${this.cacheDirectory}/${cacheName}`;
  }

  // 目录已存在时继续校验类型；其他错误保留系统 code 与 message 后上抛。
  private ensureDirectory(): void {
    try {
      fileIo.mkdirSync(this.cacheDirectory);
    } catch (error) {
      if (error.code !== FILE_EXISTS) {
        throw new Error(`Taildrop inbox mkdir (${error.code}): ${error.message}`);
      }
    }
    if (!fileIo.lstatSync(this.cacheDirectory).isDirectory()) {
      throw new Error('Invalid Taildrop inbox cache directory');
    }
  }

  // 缺少缓存文件时保留元数据，由界面给出精确提示而不是删除记录。
  private isCached(cacheName: string): boolean {
    if (cacheName.length === 0) { return false; }
    try {
      return fileIo.statSync(this.cachePath(cacheName)).isFile();
    } catch (_) {
      return false;
    }
  }

  // 尽力删除缓存文件：返回是否已确认不存在；失败由调用方登记清理凭据，不在此静默丢失。
  private tryRemove(path: string): boolean {
    try {
      fileIo.unlinkSync(path);
      return true;
    } catch (error) {
      return error.code === FILE_MISSING;
    }
  }

  // 使用原生接收时间展示；缺失时退回本机入库时间，两条时间都保留入库记录。
  private displayReceivedAt(nativeReceivedAt: number, recordedAt: number): number {
    return nativeReceivedAt > 0 ? nativeReceivedAt : recordedAt;
  }

  // 离线可看：只读本地元数据，不触发任何网络或核心查询。
  async list(): Promise<TaildropInboxEntry[]> {
    const session: InboxSession = await this.session();
    const rows: relationalStore.ResultSet = await session.query(
      'SELECT id, file_name, byte_size, received_at, recorded_at, source, profile_id, cache_name ' +
        'FROM taildrop_inbox ORDER BY received_at DESC, recorded_at DESC, id DESC', []);
    const entries: TaildropInboxEntry[] = [];
    try {
      while (rows.goToNextRow()) {
        const entry: TaildropInboxEntry = new TaildropInboxEntry();
        entry.id = rows.getString(0);
        entry.name = rows.getString(1);
        entry.size = rows.getLong(2) as number;
        entry.receivedAt = rows.getLong(3) as number;
        entry.recordedAt = rows.getLong(4) as number;
        entry.source = rows.getString(5);
        entry.profileId = rows.getString(6);
        entry.cacheName = rows.getString(7);
        entry.cached = this.isCached(entry.cacheName);
        entries.push(entry);
      }
    } finally {
      rows.close();
    }
    return entries;
  }

  // 构造票据；pending 幂等重试复用首次登记的 entry id 与缓存名。
  private ticketFor(source: string, profileId: string, incomingId: string, sourceName: string,
    entryId: string, displayName: string, cacheName: string, nativeReceivedAt: number,
    generation: number): TaildropInboxReceiveTicket {
    const ticket: TaildropInboxReceiveTicket = new TaildropInboxReceiveTicket();
    ticket.id = entryId;
    ticket.incomingId = incomingId;
    ticket.profileId = profileId;
    ticket.generation = generation;
    ticket.sourceName = sourceName;
    ticket.displayName = displayName;
    ticket.cacheName = cacheName;
    ticket.partPath = `${this.cacheDirectory}/${entryId}.part`;
    ticket.finalPath = this.cachePath(cacheName);
    ticket.source = source;
    ticket.nativeReceivedAt = nativeReceivedAt;
    return ticket;
  }

  // Extension 侧：接收前原子登记 (profileId, incomingId)。
  // 已入库或已标 tombstone 时返回 undefined，调用方应立即 ack 该原生收件；
  // pending 残留（上一次接收中断）复用同一 entry id 重试，不会产生第二条。
  async beginReceive(source: string, profileId: string, sourceName: string, incomingId: string,
    receivedAt: number): Promise<TaildropInboxReceiveTicket | undefined> {
    if (profileId.length === 0 || incomingId.length === 0) {
      throw new Error('Taildrop inbox receipt identity is required');
    }
    const session: InboxSession = await this.session();
    const displayName: string = sanitizeFileName(sourceName);
    const nativeReceivedAt: number = Number.isFinite(receivedAt) && receivedAt > 0 ? receivedAt : 0;
    this.ensureDirectory();
    let attempt: number = 0;
    while (true) {
      try {
        return await session.transact(
          async (sql: InboxSql): Promise<TaildropInboxReceiveTicket | undefined> => {
            const existing: InboxReceiptRow | undefined = await readReceipt(sql, profileId, incomingId);
            const generation: number = await readGeneration(sql);
            if (existing !== undefined) {
              // committed 与 deleted 都表示该 incomingId 已经处理，交给调用方 ack。
              if (existing.status !== 'pending') { return undefined; }
              // 修复旧版本留下的 .part 冲突票据，后续重试仍沿用同一 entry ID。
              if (existing.cacheName === `${existing.entryId}.part`) {
                existing.cacheName = `file-${existing.cacheName}`;
                await sql.execute('UPDATE taildrop_receipt SET cache_name = ? WHERE profile_id = ? AND incoming_id = ?',
                  [existing.cacheName, profileId, incomingId]);
              }
              return this.ticketFor(source, profileId, incomingId, sourceName, existing.entryId,
                existing.displayName, existing.cacheName,
                existing.nativeReceivedAt > 0 ? existing.nativeReceivedAt : nativeReceivedAt, generation);
            }
            const entryId: string = util.generateRandomUUID(false);
            const cacheName: string = `file-${entryId}${safeExtension(displayName)}`;
            const now: number = Date.now();
            await sql.execute('INSERT INTO taildrop_receipt ' +
              '(profile_id, incoming_id, entry_id, display_name, cache_name, status, ' +
              'native_received_at, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
              [profileId, incomingId, entryId, displayName, cacheName, 'pending',
                nativeReceivedAt, now, now]);
            return this.ticketFor(source, profileId, incomingId, sourceName, entryId, displayName,
              cacheName, nativeReceivedAt, generation);
          });
      } catch (error) {
        if (attempt >= WRITE_ATTEMPTS - 1) { throw error as Error; }
        attempt++;
        await delay(20 * attempt);
      }
    }
  }

  // 写入中的文件使用独立 .part 路径，读者永远不会看到半截文件。
  createReceiveFile(ticket: TaildropInboxReceiveTicket): fileIo.File {
    this.ensureDirectory();
    return fileIo.openSync(ticket.partPath,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
  }

  // 重建已删除收件的核心校验副本时，只借用匿名 fd，不留下可见缓存文件。
  createDiscardFile(): fileIo.File {
    this.ensureDirectory();
    const path: string = `${this.cacheDirectory}/${util.generateRandomUUID(false)}.part`;
    const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
    try {
      fileIo.unlinkSync(path);
      return file;
    } catch (error) {
      fileIo.closeSync(file);
      throw error as Error;
    }
  }

  // 接收失败或取消时只释放暂存文件，保留 pending 登记：
  // 原生条目未 ack 时会再次进入 beginReceive，此时复用同一 entry id 重试，
  // 不会产生第二条；ack 成功后由 forgetReceipt 清理该登记。
  // 删除失败时异步登记清理凭据，避免进程退出后留下无法追踪的孤立片段。
  abortReceive(ticket: TaildropInboxReceiveTicket): void {
    if (this.tryRemove(ticket.partPath)) { return; }
    void this.registerPartCleanup(ticket);
  }

  private async registerPartCleanup(ticket: TaildropInboxReceiveTicket): Promise<void> {
    try {
      const session: InboxSession = await this.session();
      await registerCleanup(session, `${ticket.id}.part`, ticket.id);
    } catch (_) {
      // 登记失败时交给 pruneOrphanParts 的时效回收，不打断调用方收尾。
    }
  }

  // 原生写入完成后调用：先确认 receipt 仍为 pending，再原子改名并入库。
  // 与另一进程并发入库冲突时有限重试；已被清除或已入库不重试。
  async completeReceive(ticket: TaildropInboxReceiveTicket): Promise<TaildropInboxEntry> {
    const session: InboxSession = await this.session();
    // 先确认仍可入库：cacheName 由本票据唯一 entryId 派生，不会与他人文件重名。
    const state: InboxReceiptRow | undefined = await readReceipt(session, ticket.profileId, ticket.incomingId);
    if (state === undefined || state.status === 'deleted') {
      // 该条已被删除或清除：丢弃本票据的暂存与残留缓存，然后交回已清除错误去 ack。
      await this.discardReceiveFiles(session, ticket);
      throw new TaildropInboxClearedError();
    }
    if (state.status !== 'pending') {
      // 已入库：保留既有缓存与记录，只清理本票据残留的暂存文件。
      if (!this.tryRemove(ticket.partPath)) {
        await registerCleanup(session, `${ticket.id}.part`, ticket.id);
      }
      throw new TaildropInboxAlreadyImportedError();
    }
    if (this.isCached(`${ticket.id}.part`)) {
      // 只可能来自同一票据的上一次尝试；先清除残留目标再改名。
      // 此处不能登记 cacheName 的清理凭据：入库成功后该文件名属于正式记录。
      this.tryRemove(ticket.finalPath);
      fileIo.renameSync(ticket.partPath, ticket.finalPath);
    } else if (!this.isCached(ticket.cacheName)) {
      throw new Error('Invalid Taildrop inbox receive file');
    }
    const stat: fileIo.Stat = fileIo.statSync(ticket.finalPath);
    if (!stat.isFile()) { throw new Error('Invalid Taildrop inbox receive file'); }
    const size: number = stat.size;
    const recordedAt: number = Date.now();
    // keepFile 为真表示缓存文件已被既有记录占用，失败收尾时不得删除。
    let keepFile: boolean = false;
    let committed: boolean = false;
    try {
      let attempt: number = 0;
      while (true) {
        try {
          const entry: TaildropInboxEntry = await session.transact(
            async (sql: InboxSql): Promise<TaildropInboxEntry> => {
              const generation: number = await readGeneration(sql);
              if (generation !== ticket.generation) { throw new TaildropInboxClearedError(); }
              const receipt: InboxReceiptRow | undefined =
                await readReceipt(sql, ticket.profileId, ticket.incomingId);
              // 登记已不存在或被标 tombstone 说明期间发生过清除或删除。
              if (receipt === undefined || receipt.status === 'deleted') {
                throw new TaildropInboxClearedError();
              }
              // 已入库说明是重复导入（如 ack 失败后重启再进入），保留既有记录与缓存。
              if (receipt.status !== 'pending') { throw new TaildropInboxAlreadyImportedError(); }
              const name: string = await uniqueDisplayName(sql, receipt.displayName, receipt.entryId);
              const receivedAt: number =
                this.displayReceivedAt(receipt.nativeReceivedAt, recordedAt);
              await sql.execute('INSERT OR REPLACE INTO taildrop_inbox ' +
                '(id, file_name, byte_size, received_at, recorded_at, source, profile_id, cache_name) ' +
                'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
                [receipt.entryId, name, size, receivedAt, recordedAt, ticket.source,
                  ticket.profileId, receipt.cacheName]);
              await sql.execute('UPDATE taildrop_receipt SET display_name = ?, status = ?, updated_at = ? ' +
                'WHERE profile_id = ? AND incoming_id = ?',
                [name, 'committed', recordedAt, ticket.profileId, ticket.incomingId]);
              // 提交成功后该缓存文件属于正式记录：清除早前失败尝试遗留的同名清理凭据，
              // 否则后续 drainCleanup 会误删这条已入库记录的缓存。
              await sql.execute('DELETE FROM taildrop_cleanup WHERE cache_name = ?', [receipt.cacheName]);
              await sql.execute('DELETE FROM taildrop_cleanup WHERE cache_name = ?', [`${ticket.id}.part`]);
              const created: TaildropInboxEntry = new TaildropInboxEntry();
              created.id = receipt.entryId;
              created.name = name;
              created.size = size;
              created.receivedAt = receivedAt;
              created.recordedAt = recordedAt;
              created.source = ticket.source;
              created.profileId = ticket.profileId;
              created.cacheName = receipt.cacheName;
              created.cached = true;
              return created;
            });
          committed = true;
          return entry;
        } catch (error) {
          // 已入库时缓存文件属于既有记录，收尾不得删除。
          if (error instanceof TaildropInboxAlreadyImportedError) { keepFile = true; }
          if (error instanceof TaildropInboxClearedError || error instanceof TaildropInboxAlreadyImportedError ||
            attempt >= WRITE_ATTEMPTS - 1) {
            throw error as Error;
          }
          attempt++;
          // 让出事件循环，等待另一进程的事务提交后再重试命名与写入。
          await delay(20 * attempt);
        }
      }
    } finally {
      // 入库被清除或失败时丢弃刚改名的缓存，不允许只留孤立文件或复活记录；
      // 删除失败则登记清理凭据，保证持久可重试而不是静默遗留。
      if (!committed && !keepFile) {
        if (!this.tryRemove(ticket.finalPath)) {
          try { await registerCleanup(session, ticket.cacheName, ticket.id); } catch (_) { }
        }
      }
    }
  }

  // 作废某个票据的全部文件：暂存与最终缓存都需要删除，失败时登记清理凭据。
  private async discardReceiveFiles(session: InboxSession, ticket: TaildropInboxReceiveTicket): Promise<void> {
    if (!this.tryRemove(ticket.partPath)) {
      await registerCleanup(session, `${ticket.id}.part`, ticket.id);
    }
    if (!this.tryRemove(ticket.finalPath)) {
      await registerCleanup(session, ticket.cacheName, ticket.id);
    }
  }

  // 原生 ack 成功后调用：移除该 incomingId 的登记（含 tombstone），此后不再去重。
  // 调用方必须先确认原生收件已删除，否则重新导入会再生成一条记录。
  async forgetReceipt(profileId: string, incomingId: string): Promise<void> {
    const session: InboxSession = await this.session();
    await session.execute('DELETE FROM taildrop_receipt WHERE profile_id = ? AND incoming_id = ?',
      [profileId, incomingId]);
  }

  // 回收已彻底放弃的 pending 登记：调用方只传入原生收件箱当前仍存在的 incomingId，
  // 其余 pending 说明该原生条目已不存在，删除后不影响去重（committed/deleted 不动）。
  // 放弃登记时同时保留其 .part 的清理凭据，避免进程中断留下的片段无人回收。
  async prunePendingReceipts(profileId: string, liveIncomingIds: string[]): Promise<void> {
    const session: InboxSession = await this.session();
    const rows: relationalStore.ResultSet = await session.query(
      "SELECT incoming_id, entry_id, cache_name FROM taildrop_receipt WHERE profile_id = ? AND status = 'pending'",
      [profileId]);
    const abandoned: string[][] = [];
    try {
      while (rows.goToNextRow()) {
        const incomingId: string = rows.getString(0);
        if (!liveIncomingIds.includes(incomingId)) {
          abandoned.push([incomingId, rows.getString(1), rows.getString(2)]);
        }
      }
    } finally {
      rows.close();
    }
    for (const item of abandoned) {
      await session.transact(async (sql: InboxSql): Promise<void> => {
        await registerCleanup(sql, `${item[1]}.part`, item[1]);
        await registerCleanup(sql, item[2], item[1]);
        await sql.execute('DELETE FROM taildrop_receipt ' +
          "WHERE profile_id = ? AND incoming_id = ? AND status = 'pending'", [profileId, item[0]]);
      });
    }
  }

  // 列出仍待 ack 的收件：Extension 每轮原生收件箱读取后，用于补做 ack 与清理 tombstone。
  async pendingReceipts(profileId: string): Promise<TaildropInboxReceiptRef[]> {
    const session: InboxSession = await this.session();
    const rows: relationalStore.ResultSet = await session.query(
      "SELECT incoming_id, status, native_received_at FROM taildrop_receipt " +
        "WHERE profile_id = ? AND status IN ('committed', 'deleted')", [profileId]);
    const refs: TaildropInboxReceiptRef[] = [];
    try {
      while (rows.goToNextRow()) {
        const ref: TaildropInboxReceiptRef = new TaildropInboxReceiptRef();
        ref.incomingId = rows.getString(0);
        ref.status = rows.getString(1);
        ref.nativeReceivedAt = rows.getLong(2) as number;
        refs.push(ref);
      }
    } finally {
      rows.close();
    }
    return refs;
  }

  // tombstone 的寿命由 ack 决定；超过保留期仍未 forgetReceipt 的记录按时间回收，
  // 避免去重表无限增长（此时原生条目早已 ack 或随原生收件箱丢失，重导入风险可忽略）。
  // 仍留有未完成缓存清理凭据的 tombstone 不回收，避免同时丢失文件与删除线索。
  async pruneTombstones(maxAgeMs: number): Promise<void> {
    const cutoff: number = Date.now() - Math.max(0, maxAgeMs);
    const session: InboxSession = await this.session();
    await session.execute("DELETE FROM taildrop_receipt WHERE status = 'deleted' AND updated_at < ? " +
      'AND entry_id NOT IN (SELECT entry_id FROM taildrop_cleanup)', [cutoff]);
  }

  // 登记某条记录的暂存片段：接收中途退出留下的 .part 也必须能在删除或清除后回收。
  private async queueStaleParts(sql: InboxSql, entryId: string): Promise<void> {
    if (entryId.length === 0) { return; }
    await this.queueCleanup(sql, [`${entryId}.part`], entryId);
  }

  // 待删缓存登记与事务同提交：删除/清除后即使 unlink 失败也保留凭据，可稍后重试。
  private async queueCleanup(sql: InboxSql, cacheNames: string[], entryId: string): Promise<void> {
    const now: number = Date.now();
    for (const cacheName of cacheNames) {
      if (cacheName.length === 0) { continue; }
      await sql.execute('INSERT OR REPLACE INTO taildrop_cleanup (cache_name, entry_id, created_at) ' +
        'VALUES (?, ?, ?)', [cacheName, entryId, now]);
    }
  }

  // 重试删除登记过的缓存文件；只有确认文件已不存在（或删除成功）才移除凭据。
  // 仍被占用或权限不足的条目保留，等下一次调用继续重试，避免孤立缓存失去凭据。
  // .part 片段要求：登记超过宽限期，且其 receipt 不再是 pending，
  // 避免误删另一进程正在写入/正在重试的暂存文件。
  async drainCleanup(): Promise<number> {
    const session: InboxSession = await this.session();
    const rows: relationalStore.ResultSet = await session.query(
      'SELECT cache_name, entry_id, created_at FROM taildrop_cleanup', []);
    const names: string[] = [];
    const entryIds: Map<string, string> = new Map<string, string>();
    const createdAt: Map<string, number> = new Map<string, number>();
    try {
      while (rows.goToNextRow()) {
        const name: string = rows.getString(0);
        names.push(name);
        entryIds.set(name, rows.getString(1));
        createdAt.set(name, rows.getLong(2) as number);
      }
    } finally {
      rows.close();
    }
    const now: number = Date.now();
    let removed: number = 0;
    for (const cacheName of names) {
      const entryId: string = entryIds.get(cacheName) ?? '';
      // pending 表示接收仍在进行或等待重试，此时同名文件（含 .part）会被重用，不得删除。
      if (await this.isPendingEntry(session, entryId)) { continue; }
      // .part 片段额外要求登记超过宽限期，避免误删刚被另一进程创建的暂存文件。
      if (PART_NAME_PATTERN.test(cacheName) && now - (createdAt.get(cacheName) ?? now) < PART_CLEANUP_GRACE_MS) {
        continue;
      }
      // 删除失败或仍被占用时保留凭据，交给下次清理。
      if (!this.tryRemove(this.cachePath(cacheName))) { continue; }
      await session.execute('DELETE FROM taildrop_cleanup WHERE cache_name = ?', [cacheName]);
      removed++;
    }
    return removed;
  }

  // pending 表示接收仍在进行或等待重试，此时其暂存与最终文件都不得被清理流程删除。
  private async isPendingEntry(sql: InboxSql, entryId: string): Promise<boolean> {
    if (entryId.length === 0) { return false; }
    const rows: relationalStore.ResultSet = await sql.query(
      "SELECT status FROM taildrop_receipt WHERE entry_id = ?", [entryId]);
    try {
      return rows.goToFirstRow() && rows.getString(0) === 'pending';
    } finally {
      rows.close();
    }
  }

  // 清理无人认领的暂存片段：接收进程中途退出时留下 .part，只有没有 pending 回执
  // 且超过宽限期的文件才会清除，保证不会误删正在写入的数据。
  async pruneOrphanParts(maxAgeMs: number): Promise<void> {
    const session: InboxSession = await this.session();
    const rows: relationalStore.ResultSet = await session.query(
      "SELECT entry_id FROM taildrop_receipt WHERE status = 'pending'", []);
    const live: Set<string> = new Set<string>();
    try {
      while (rows.goToNextRow()) { live.add(`${rows.getString(0)}.part`); }
    } finally {
      rows.close();
    }
    let files: string[] = [];
    try { files = fileIo.listFileSync(this.cacheDirectory); } catch (_) { return; }
    const cutoff: number = Date.now() - Math.max(0, maxAgeMs);
    for (const name of files) {
      if (!PART_NAME_PATTERN.test(name) || live.has(name)) { continue; }
      const path: string = this.cachePath(name);
      try {
        if (fileIo.statSync(path).mtime * 1000 >= cutoff) { continue; }
      } catch (_) {
        continue;
      }
      this.tryRemove(path);
    }
  }

  // 删除先提交数据库并登记待删缓存（含接收中断遗留的 .part），再尝试立即删除；
  // 任一文件删除失败都保留清理凭据，由 drainCleanup 重试，记录不会回到列表。
  async remove(id: string): Promise<void> {
    const session: InboxSession = await this.session();
    await session.transact(async (sql: InboxSql): Promise<void> => {
      const names: string[] = await readCacheNames(sql, id);
      await this.queueCleanup(sql, names, id);
      await this.queueStaleParts(sql, id);
      await sql.execute("UPDATE taildrop_receipt SET status = 'deleted', updated_at = ? WHERE entry_id = ?",
        [Date.now(), id]);
      await sql.execute('DELETE FROM taildrop_inbox WHERE id = ?', [id]);
    });
    await this.drainCleanup();
  }

  // 清空提升代次并保留全部 tombstone：正在写入的接收在 completeReceive 时被拒绝，
  // Extension 收到已清除错误后 ack 原生收件，再调用 forgetReceipt 清理登记。
  async clear(): Promise<void> {
    const session: InboxSession = await this.session();
    await session.transact(async (sql: InboxSql): Promise<void> => {
      const names: string[] = await readCacheNames(sql, '');
      await this.queueCleanup(sql, names, '');
      // 接收中的票据可能已改名到最终缓存，.part 与最终文件都要登记，进程退出后仍可回收。
      const rows: relationalStore.ResultSet = await sql.query(
        "SELECT entry_id, cache_name FROM taildrop_receipt WHERE status IN ('pending', 'committed')", []);
      const receipts: string[][] = [];
      try {
        while (rows.goToNextRow()) { receipts.push([rows.getString(0), rows.getString(1)]); }
      } finally {
        rows.close();
      }
      for (const receipt of receipts) {
        await this.queueStaleParts(sql, receipt[0]);
        await this.queueCleanup(sql, [receipt[1]], receipt[0]);
      }
      await sql.execute('UPDATE taildrop_receipt SET status = ?, updated_at = ? ' +
        "WHERE status IN ('pending', 'committed')", ['deleted', Date.now()]);
      await sql.execute('UPDATE taildrop_inbox_state SET generation = generation + 1 WHERE id = 1', []);
      await sql.execute('DELETE FROM taildrop_inbox', []);
    });
    await this.drainCleanup();
  }
}
