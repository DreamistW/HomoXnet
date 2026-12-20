import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppErrorReporter } from '../../services/AppErrorReporter';
import { TaildropMailbox, TaildropRequest, TaildropResponse } from '../../services/TaildropMailbox';

// 传输由当前 VPN 进程执行；profileId 保留到原生查找会话的边界。
export interface TaildropCommandPort {
  targets: (profileId: string) => Promise<string>;
  send: (profileId: string, transferId: string, target: string, name: string, fd: number, size: number) => Promise<void>;
  cancel: (profileId: string, transferId: string) => Promise<void>;
}

interface ActiveCommand {
  request: TaildropRequest;
  cancellationDispatched: boolean;
  response?: TaildropResponse;
  settledMarked: boolean;
  resultExpiresAt: number;
}

const HEARTBEAT_MS = 2000;
const PRUNE_INTERVAL_MS = 10 * 60 * 1000;
const RECEIPT_RETRY_LIMIT_MS = 30000;

// 复用 VPN 命令轮询，传输 Promise 不阻塞路由、节点探测或取消请求。
export class TaildropCommandPump {
  private readonly mailbox: TaildropMailbox;
  private readonly port: TaildropCommandPort;
  private readonly isActive: (profileId: string) => boolean;
  private readonly active: Map<string, ActiveCommand> = new Map<string, ActiveCommand>();
  private epoch: string = '';
  private nextHeartbeat: number = 0;
  private nextPrune: number = 0;
  private published: boolean = false;

  constructor(filesDir: string, cacheDir: string, port: TaildropCommandPort, isActive: (profileId: string) => boolean) {
    this.mailbox = new TaildropMailbox(filesDir, cacheDir);
    this.port = port;
    this.isActive = isActive;
  }

  // 新代次不消费老 VPN 实例的请求，即使使用同一套账号档案。
  start(): void {
    if (this.epoch.length > 0) { return; }
    this.epoch = TaildropMailbox.nextId();
    this.tick();
  }

  stop(): void {
    const epoch: string = this.epoch;
    if (epoch.length === 0) { return; }
    this.epoch = '';
    this.nextHeartbeat = 0;
    this.nextPrune = 0;
    this.published = false;
    for (const task of this.active.values()) {
      if (task.response === undefined) { this.dispatchCancel(task); }
    }
    this.active.clear();
    try { this.mailbox.unpublish(epoch); } catch (_) { this.logBridgeError(); }
  }

  tick(): void {
    try { this.process(); } catch (_) { this.logBridgeError(); }
  }

  // 先检查取消，再派发新任务；因此同一轮读到的取消可拦住尚未启动的发送。
  private process(): void {
    const epoch: string = this.epoch;
    if (epoch.length === 0) { return; }
    const now: number = Date.now();
    if (!this.published) {
      this.mailbox.publish(epoch);
      this.published = true;
      this.nextHeartbeat = now + HEARTBEAT_MS;
    }
    if (this.mailbox.selectedEpoch() !== epoch) { this.stop(); return; }
    if (now >= this.nextHeartbeat) {
      this.mailbox.pulse(epoch);
      this.nextHeartbeat = now + HEARTBEAT_MS;
    }
    for (const task of this.active.values()) {
      if (task.response !== undefined) {
        this.publishResult(task);
      } else if (this.mailbox.isCancelled(task.request.id) || !this.isActive(task.request.profileId)) {
        this.dispatchCancel(task);
      }
    }
    for (const request of this.mailbox.pending()) {
      if (request.epoch !== epoch || this.active.has(request.id) || !this.mailbox.claim(request.id)) { continue; }
      const task: ActiveCommand = {
        request: request, cancellationDispatched: false, settledMarked: false, resultExpiresAt: 0
      };
      this.active.set(request.id, task);
      void this.run(task).then((response: TaildropResponse): void => {
        if (this.epoch !== epoch) { return; }
        task.response = response;
        task.resultExpiresAt = Date.now() + RECEIPT_RETRY_LIMIT_MS;
        this.publishResult(task);
      });
    }
    if (now >= this.nextPrune) {
      this.nextPrune = now + PRUNE_INTERVAL_MS;
      this.mailbox.prune(new Set<string>(this.active.keys()));
    }
  }

  // 认领后不会重新执行同一命令；回执写入暂时失败时只重试落盘。
  private publishResult(task: ActiveCommand): void {
    const id: string = task.request.id;
    const response: TaildropResponse | undefined = task.response;
    if (response === undefined) { return; }
    try {
      if (!task.settledMarked) {
        this.mailbox.markSettled(id);
        task.settledMarked = true;
      }
      this.mailbox.finish(id, response);
      this.active.delete(id);
    } catch (_) {
      if (Date.now() >= task.resultExpiresAt) { this.active.delete(id); this.logBridgeError(); }
    }
  }

  private dispatchCancel(task: ActiveCommand): void {
    if (task.request.operation !== 'send' || task.cancellationDispatched) { return; }
    task.cancellationDispatched = true;
    void this.port.cancel(task.request.profileId, task.request.id).catch((): void => {
      task.cancellationDispatched = false;
      this.logBridgeError();
    });
  }

  // 只将产品脱敏后的原始异常传回界面，日志不记录文件名、账号或接收方。
  private async run(task: ActiveCommand): Promise<TaildropResponse> {
    const request: TaildropRequest = task.request;
    try {
      if (this.mailbox.isCancelled(request.id)) { return { outcome: 'cancelled', value: '' }; }
      if (Date.now() >= request.expiresAt) { throw new Error('Taildrop request timed out before starting'); }
      if (!this.isActive(request.profileId)) { throw new Error('目标账号当前未连接'); }
      if (request.operation === 'targets') {
        return { outcome: 'success', value: await this.port.targets(request.profileId) };
      }
      await this.sendFile(request);
      return { outcome: 'success', value: '' };
    } catch (error) {
      const detail: string = AppErrorReporter.safeDetail(error);
      return task.cancellationDispatched && error.code === 'ECANCELED'
        ? { outcome: 'cancelled', value: '' } : { outcome: 'failure', value: detail };
    }
  }

  // 取得独立 fd 后即可解除暂存路径，进程退出时内核释放尚在使用的文件。
  private async sendFile(request: TaildropRequest): Promise<void> {
    const path: string = this.mailbox.stagePath(request.id);
    if (!fileIo.lstatSync(path).isFile()) { throw new Error('Invalid staged Taildrop file'); }
    const source: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    try {
      const stat: fileIo.Stat = fileIo.statSync(source.fd);
      this.mailbox.removePayload(request.id);
      if (!stat.isFile()) { throw new Error('Invalid staged Taildrop file'); }
      await this.port.send(request.profileId, request.id, request.target, request.name, source.fd, stat.size);
    } finally { fileIo.closeSync(source); }
  }

  private logBridgeError(): void {
    hilog.warn(0x0000, 'TaildropCommand', 'Taildrop command bridge operation failed');
  }
}
