import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { TaildropMailbox, TaildropRequest, TaildropResponse } from './TaildropMailbox';

import { TaildropPeer, taildropPeers } from '../models/TaildropPeers';

export type TaildropTarget = TaildropPeer;

// 可立即发送的节点优先，离线节点不再按接收能力细分。
function targetRank(peer: TaildropPeer): number {
  if (!peer.online) { return 2; }
  return peer.canReceive ? 0 : 1;
}

interface ActiveTaildropSend {
  id: string;
  profileId: string;
  published: boolean;
  stop: boolean;
  settled: Promise<TaildropCancelOutcome>;
}

export type TaildropCancelOutcome = 'cancelled' | 'completed' | 'notFound';

const PENDING_LIMIT_MS = 15000;
const RESPONSE_POLL_MS = 200;
// 暂存时每写一块便检查取消，避免取消等待整个大文件复制完成。
const STAGING_CHUNK_BYTES = 1024 * 1024;

// 调用方可用类型区分用户主动取消与传输失败，无需显示异常对话框。
export class TaildropCancelledError extends Error {
  constructor() { super('Taildrop transfer cancelled'); }
}

// 应用侧桥接：Picker URI 只在调用方进程打开，Extension 只使用受控缓存文件。
export class TaildropClient {
  private readonly mailbox: TaildropMailbox;
  private readonly active: Map<string, ActiveTaildropSend> = new Map<string, ActiveTaildropSend>();

  constructor(context: common.UIAbilityContext) {
    this.mailbox = new TaildropMailbox(context.filesDir, context.cacheDir);
  }

  // 查询只发往当前账号；核心返回节点状态与 Taildrop 接收能力。
  async listTargets(profileId: string): Promise<TaildropTarget[]> {
    const request: TaildropRequest = this.createRequest(TaildropMailbox.nextId(), profileId, 'targets', '', '');
    try {
      this.mailbox.submit(request);
      const response: string = await this.waitForResult(request);
      // 同一分组保留核心顺序。
      return taildropPeers(response).sort((a: TaildropPeer, b: TaildropPeer): number =>
        targetRank(a) - targetRank(b));
    } finally { this.mailbox.clean(request.id); }
  }

  // 单次发送保留本地任务身份，取消等待原 Promise 的终态而不是命令成功写入。
  send(profileId: string, target: string, transferId: string, name: string, uri: string): Promise<void> {
    if (this.active.has(transferId)) { return Promise.reject(new Error('Taildrop transfer already active')); }
    const task: ActiveTaildropSend = {
      id: TaildropMailbox.nextId(), profileId: profileId, published: false, stop: false,
      settled: Promise.resolve<TaildropCancelOutcome>('notFound')
    };
    this.active.set(transferId, task);
    const sending: Promise<void> = this.sendFile(task, target, name, uri).finally((): void => {
      this.active.delete(transferId);
    });
    task.settled = sending.then((): TaildropCancelOutcome => 'completed', (error: Error): TaildropCancelOutcome => {
      if (!(error instanceof TaildropCancelledError)) { throw error; }
      return 'cancelled';
    });
    // 只有主动取消才等待该 Promise；原发送调用仍独立收到错误。
    void task.settled.catch((): void => {});
    return sending;
  }

  // 发布前取消由暂存流程处理；发布后取消由 VPN Extension 通知核心。
  async cancel(profileId: string, transferId: string): Promise<TaildropCancelOutcome> {
    const task: ActiveTaildropSend | undefined = this.active.get(transferId);
    if (task === undefined || task.profileId !== profileId) { return 'notFound'; }
    if (task.published) { this.mailbox.cancel(task.id); }
    task.stop = true;
    return await task.settled;
  }

  private async sendFile(task: ActiveTaildropSend, target: string, name: string, uri: string): Promise<void> {
    const epoch: string = this.requireEpoch();
    try {
      await this.stage(task, uri);
      if (task.stop) { throw new TaildropCancelledError(); }
      const request: TaildropRequest = this.createRequest(task.id, task.profileId, 'send', target, name);
      if (epoch !== request.epoch) { throw new Error('Taildrop VPN session changed'); }
      this.mailbox.submit(request);
      task.published = true;
      await this.waitForResult(request);
    } finally { this.mailbox.clean(task.id); }
  }

  private requireEpoch(): string {
    const epoch: string = this.mailbox.currentEpoch();
    if (epoch.length === 0) { throw new Error('Taildrop VPN session is unavailable'); }
    return epoch;
  }

  private createRequest(id: string, profileId: string, operation: 'targets' | 'send', target: string,
    name: string): TaildropRequest {
    return { id: id, epoch: this.requireEpoch(), profileId: profileId, operation: operation,
      target: target, name: name, expiresAt: Date.now() + PENDING_LIMIT_MS };
  }

  // 复制通过 fd 异步执行，避免把大文件读入应用进程内存。
  private async stage(task: ActiveTaildropSend, uri: string): Promise<void> {
    const source: fileIo.File = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
    try {
      const stat: fileIo.Stat = fileIo.statSync(source.fd);
      if (!stat.isFile()) { throw new Error('Taildrop source is not a regular file'); }
      const path: string = this.mailbox.stagePath(task.id, true);
      const destination: fileIo.File = await fileIo.open(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
      try { await this.copy(task, source.fd, destination.fd); } finally { await fileIo.close(destination); }
    } finally { await fileIo.close(source); }
  }

  // read/write 使用 fd 的当前偏移；短写也必须补齐该块后再读取下一块。
  private async copy(task: ActiveTaildropSend, source: number, destination: number): Promise<void> {
    const buffer: ArrayBuffer = new ArrayBuffer(STAGING_CHUNK_BYTES);
    while (!task.stop) {
      const count: number = await fileIo.read(source, buffer);
      if (count === 0) { return; }
      const bytes: ArrayBuffer = count === buffer.byteLength ? buffer : buffer.slice(0, count);
      let written: number = 0;
      while (written < count && !task.stop) {
        const size: number = await fileIo.write(destination, written === 0 ? bytes : bytes.slice(written));
        if (size <= 0) { throw new Error('Taildrop staging write did not make progress'); }
        written += size;
      }
    }
  }

  // 开始与完成分别确认；活跃传输耐受大文件，Extension 重启时及时退出。
  private async waitForResult(request: TaildropRequest): Promise<string> {
    let receiptDeadline: number = 0;
    while (true) {
      const response: TaildropResponse | undefined = this.mailbox.response(request.id);
      if (response !== undefined) {
        if (response.outcome === 'cancelled') { throw new TaildropCancelledError(); }
        if (response.outcome !== 'success') { throw new Error(response.value); }
        return response.value;
      }
      if (this.mailbox.currentEpoch() !== request.epoch) { throw new Error('Taildrop VPN session ended'); }
      const now: number = Date.now();
      if (now >= request.expiresAt && this.mailbox.withdraw(request.id)) {
        throw new Error('Taildrop request timed out before starting');
      }
      if (receiptDeadline === 0 && this.mailbox.settled(request.id)) { receiptDeadline = now + PENDING_LIMIT_MS; }
      if (receiptDeadline > 0 && now >= receiptDeadline) {
        throw new Error('Taildrop transfer ended, but the result could not be read');
      }
      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, RESPONSE_POLL_MS); });
    }
  }
}
