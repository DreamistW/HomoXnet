import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';

// 请求只在发布它的 VPN 进程代次内有效；文件内容与请求元数据分开存放。
export interface TaildropRequest {
  id: string;
  epoch: string;
  profileId: string;
  operation: 'targets' | 'send';
  target: string;
  name: string;
  expiresAt: number;
}

// 取消与传输结果独立，UI 只在收到传输终态后确认取消完成。
export interface TaildropResponse {
  outcome: 'success' | 'failure' | 'cancelled';
  value: string;
}

const FILE_MISSING = 13900002;
const FILE_EXISTS = 13900015;
const EPOCH_FRESH_MS = 8000;
const ID_PATTERN: RegExp = /^[a-f0-9-]{36}$/;
// 崩溃遗留最多保留一天；不触碰收件箱目录或在途命令。
const ORPHAN_MAX_AGE_SECONDS = 86400;

// 沿用产品的应用私有文件命令桥，独立请求不覆盖其他账号操作。
export class TaildropMailbox {
  private readonly directory: string;
  private readonly stagingDirectory: string;

  constructor(filesDir: string, cacheDir: string) {
    this.directory = `${filesDir}/taildrop-commands`;
    this.stagingDirectory = `${cacheDir}/taildrop-outgoing`;
  }

  static nextId(): string { return util.generateRandomUUID(false); }

  // 检查目录实际类型，避免在异常条目上继续创建或发布命令。
  private ensureDirectory(path: string): void {
    try { fileIo.mkdirSync(path); } catch (error) {
      if (error.code !== FILE_EXISTS) { throw new Error(`Taildrop mkdir (${error.code}): ${error.message}`); }
    }
    if (!fileIo.lstatSync(path).isDirectory()) { throw new Error('Invalid Taildrop working directory'); }
  }

  // 唯一临时文件与同目录 rename 确保另一进程只读取完整 JSON。
  private write(path: string, value: string): void {
    const temp: string = `${path}.${TaildropMailbox.nextId()}.tmp`;
    try {
      const bytes: Uint8Array = new util.TextEncoder().encodeInto(value);
      const file: fileIo.File = fileIo.openSync(temp, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
      try {
        if (fileIo.writeSync(file.fd, bytes.buffer) !== bytes.byteLength) {
          throw new Error('Incomplete Taildrop command write');
        }
      } finally { fileIo.closeSync(file); }
      fileIo.renameSync(temp, path);
    } finally { this.remove(temp); }
  }

  private read(path: string): string | undefined {
    try { return fileIo.readTextSync(path); } catch (error) {
      if (error.code !== FILE_MISSING) { throw new Error(`Taildrop read (${error.code}): ${error.message}`); }
      return undefined;
    }
  }

  private remove(path: string): boolean {
    try {
      fileIo.unlinkSync(path);
      return true;
    } catch (error) {
      if (error.code !== FILE_MISSING) { throw new Error(`Taildrop unlink (${error.code}): ${error.message}`); }
      return false;
    }
  }

  // 当前实例指针仅在启动时发布；旧实例的心跳或退出不能覆盖新实例。
  publish(epoch: string): void {
    this.ensureDirectory(this.directory);
    this.pulse(epoch);
    this.write(`${this.directory}/ready`, epoch);
  }

  // 心跳在 VPN 命令循环内更新，长传输不使用固定完成超时。
  pulse(epoch: string): void {
    this.write(`${this.directory}/${epoch}.heartbeat`, `${Date.now()}`);
  }

  currentEpoch(): string {
    const epoch: string = this.selectedEpoch();
    if (epoch.length === 0) { return ''; }
    const time: number = Number(this.read(`${this.directory}/${epoch}.heartbeat`));
    return Math.abs(Date.now() - time) < EPOCH_FRESH_MS ? epoch : '';
  }

  selectedEpoch(): string {
    const epoch: string | undefined = this.read(`${this.directory}/ready`);
    return epoch !== undefined && ID_PATTERN.test(epoch) ? epoch : '';
  }

  // 撤销命令桥，不让页面继续向已停止的 VPN 进程投递。
  unpublish(epoch: string): void {
    this.remove(`${this.directory}/${epoch}.heartbeat`);
  }

  stagePath(id: string, create: boolean = false): string {
    if (create) { this.ensureDirectory(this.stagingDirectory); }
    return `${this.stagingDirectory}/${id}.payload`;
  }

  submit(request: TaildropRequest): void {
    this.write(`${this.directory}/${request.id}.request`, JSON.stringify(request));
  }

  // 取消标记可以先于 VPN 进程读到发送命令，也可以在传输期间到达。
  cancel(id: string): void { this.write(`${this.directory}/${id}.cancel`, '1'); }

  isCancelled(id: string): boolean { return this.read(`${this.directory}/${id}.cancel`) !== undefined; }

  // 按文件名和载荷双重检查随机请求 ID，路径不接受文件名或账号作为输入。
  pending(): TaildropRequest[] {
    const requests: TaildropRequest[] = [];
    for (const name of fileIo.listFileSync(this.directory)) {
      if (!name.endsWith('.request')) { continue; }
      const id: string = name.substring(0, name.length - '.request'.length);
      if (!ID_PATTERN.test(id)) { continue; }
      const text: string | undefined = this.read(`${this.directory}/${name}`);
      if (text === undefined) { continue; }
      try {
        const request: TaildropRequest = JSON.parse(text) as TaildropRequest;
        if (request.id !== id || !ID_PATTERN.test(request.epoch) || typeof request.profileId !== 'string' ||
          request.profileId.length === 0 || !Number.isFinite(request.expiresAt) ||
          (request.operation !== 'targets' && request.operation !== 'send') ||
          (request.operation === 'send' && (typeof request.target !== 'string' || !request.target ||
            typeof request.name !== 'string' || !request.name))) { continue; }
        requests.push(request);
      } catch (_) { continue; }
    }
    return requests;
  }

  // rename 与 UI 撤回的 unlink 竞争同一个源文件；只有一方可以成功。
  claim(id: string): boolean {
    try {
      fileIo.renameSync(`${this.directory}/${id}.request`, `${this.directory}/${id}.claimed`);
      return true;
    } catch (error) {
      if (error.code !== FILE_MISSING) { throw new Error(`Taildrop claim (${error.code}): ${error.message}`); }
      return false;
    }
  }

  withdraw(id: string): boolean { return this.remove(`${this.directory}/${id}.request`); }

  // 先记核心已结束，结果写入失败只重试回执，不再次传输。
  markSettled(id: string): void {
    fileIo.renameSync(`${this.directory}/${id}.claimed`, `${this.directory}/${id}.settled`);
  }

  settled(id: string): boolean { return this.read(`${this.directory}/${id}.settled`) !== undefined; }

  finish(id: string, response: TaildropResponse): void {
    this.write(`${this.directory}/${id}.result`, JSON.stringify(response));
  }

  response(id: string): TaildropResponse | undefined {
    const text: string | undefined = this.read(`${this.directory}/${id}.result`);
    return text === undefined ? undefined : JSON.parse(text) as TaildropResponse;
  }

  // 取消、超时、正常完成均释放本次请求的文件；已打开的 fd 独立存活。
  clean(id: string): void {
    this.remove(`${this.directory}/${id}.request`);
    this.remove(`${this.directory}/${id}.cancel`);
    this.remove(`${this.directory}/${id}.claimed`);
    this.remove(`${this.directory}/${id}.settled`);
    this.remove(`${this.directory}/${id}.result`);
    this.remove(this.stagePath(id));
  }

  removePayload(id: string): void { this.remove(this.stagePath(id)); }

  // 精确匹配本桥所建的文件，不递归清理，也不删除可能仍有消费者的活动请求。
  prune(active: Set<string>): void {
    this.pruneDirectory(this.directory, active,
      /^([a-f0-9-]{36})\.(?:request|claimed|settled|result|cancel|heartbeat)(?:\.[a-f0-9-]{36}\.tmp)?$|^ready\.[a-f0-9-]{36}\.tmp$/);
    this.pruneDirectory(this.stagingDirectory, active, /^([a-f0-9-]{36})\.payload$/);
  }

  private pruneDirectory(directory: string, active: Set<string>, pattern: RegExp): void {
    let files: string[];
    try { files = fileIo.listFileSync(directory); } catch (error) {
      if (error.code === FILE_MISSING) { return; }
      throw new Error(`Taildrop list (${error.code}): ${error.message}`);
    }
    const cutoff: number = Date.now() / 1000 - ORPHAN_MAX_AGE_SECONDS;
    for (const name of files) {
      const match: RegExpExecArray | null = pattern.exec(name);
      if (match === null || active.has(match[1] ?? '')) { continue; }
      const path: string = `${directory}/${name}`;
      try {
        const stat: fileIo.Stat = fileIo.lstatSync(path);
        if (stat.isFile() && stat.mtime < cutoff) { this.remove(path); }
      } catch (error) {
        if (error.code !== FILE_MISSING) { throw new Error(`Taildrop prune (${error.code}): ${error.message}`); }
      }
    }
  }
}
