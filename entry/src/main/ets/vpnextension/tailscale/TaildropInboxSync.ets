import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import {
  TaildropInboxAlreadyImportedError, TaildropInboxClearedError, TaildropInboxReceiptRef,
  TaildropInboxReceiveTicket, TaildropInboxStore
} from '../../services/TaildropInboxStore';
import { TaildropIncoming } from './TaildropReceiver';
import { taildropPeers } from '../../models/TaildropPeers';

interface NativeInboxFile {
  id: string;
  name: string;
  storedName: string;
  size: number;
  origin: string;
  originId?: string;
  originKnown: boolean;
  receivedAt?: number;
}

interface TaildropInboxPayload {
  kind: string;
  files?: NativeInboxFile[];
}

// 核心保留原件，收件箱完成文件与历史持久化之后才调用 acknowledge。
export interface TaildropInboxCore {
  targets: (profileId: string) => Promise<string>;
  list: (profileId: string) => Promise<string>;
  copy: (profileId: string, item: TaildropIncoming, fd: number) => Promise<void>;
  acknowledge: (profileId: string, item: TaildropIncoming) => Promise<void>;
}

// 把核心的收件队列逐项提交到应用专用缓存，不把展示名称当作文件身份或路径。
export class TaildropInboxSync {
  private readonly store: TaildropInboxStore;
  private readonly core: TaildropInboxCore;
  private nextCleanup: number = 0;

  constructor(context: common.Context, core: TaildropInboxCore) {
    this.store = new TaildropInboxStore(context);
    this.core = core;
  }

  async list(profileId: string): Promise<TaildropIncoming[]> {
    const payload: TaildropInboxPayload = JSON.parse(await this.core.list(profileId)) as TaildropInboxPayload;
    const files: NativeInboxFile[] = payload.files ?? [];
    if (payload.kind !== 'inbox' || files.some((file: NativeInboxFile): boolean =>
      typeof file.id !== 'string' || file.id.length === 0 || typeof file.name !== 'string' || file.name.length === 0 ||
      typeof file.storedName !== 'string' || file.storedName.length === 0 ||
      !Number.isSafeInteger(file.size) || file.size < 0)) {
      throw new Error('Invalid Taildrop inbox listing');
    }
    // 仅有待收文件时按账号查一次稳定 ID；历史记录继续读取入库时的快照。
    const names = new Map<string, string>();
    if (files.some((file: NativeInboxFile): boolean => file.originKnown && !!file.originId)) {
      try {
        for (const peer of taildropPeers(await this.core.targets(profileId))) {
          if (peer.id && peer.name) { names.set(peer.id, peer.name); }
        }
      } catch {
        // 节点快照不可用时仍按核心记录的来源收件。
      }
    }
    return files.map((file: NativeInboxFile): TaildropIncoming => {
      const origin = typeof file.origin === 'string' ? file.origin : '';
      return { id: file.id, name: file.name, storedName: file.storedName, size: file.size,
        sender: file.originKnown ? (names.get(file.originId ?? '') ?? origin) : '',
        receivedAt: file.receivedAt !== undefined && file.receivedAt > 0 ? file.receivedAt : Date.now() };
    });
  }

  // ack 后进程可能在清理 RDB 回执前退出；用成功读取的同账号完整列表补偿。
  async reconcile(profileId: string, waiting: TaildropIncoming[]): Promise<void> {
    const ids: string[] = waiting.map((item: TaildropIncoming): string => item.id);
    await this.store.prunePendingReceipts(profileId, ids);
    const receipts: TaildropInboxReceiptRef[] = await this.store.pendingReceipts(profileId);
    const live: Set<string> = new Set<string>(ids);
    for (const receipt of receipts) {
      if (!live.has(receipt.incomingId)) { await this.store.forgetReceipt(profileId, receipt.incomingId); }
    }
    if (Date.now() >= this.nextCleanup) {
      this.nextCleanup = Date.now() + 60000;
      await this.store.drainCleanup();
    }
  }

  // 仅首次成功入库返回 true；重复或已清除的收件仍由调用方确认核心副本。
  async importFile(profileId: string, item: TaildropIncoming): Promise<boolean> {
    const ticket: TaildropInboxReceiveTicket | undefined = await this.store.beginReceive(item.sender,
      profileId, item.name, item.id, item.receivedAt);
    if (ticket === undefined) { return false; }
    try {
      const file: fileIo.File = this.store.createReceiveFile(ticket);
      try {
        await this.core.copy(profileId, item, file.fd);
        if (fileIo.statSync(file.fd).size !== item.size) { throw new Error('Taildrop inbox file size mismatch'); }
        await fileIo.fsync(file.fd);
      } finally { fileIo.closeSync(file); }
      await this.store.completeReceive(ticket);
      return true;
    } catch (error) {
      this.store.abortReceive(ticket);
      if (!(error instanceof TaildropInboxClearedError) && !(error instanceof TaildropInboxAlreadyImportedError)) {
        throw error as Error;
      }
      // 清除或重复提交均已得到持久终态，核心队列中的副本也应确认删除。
      return false;
    }
  }

  async acknowledge(profileId: string, item: TaildropIncoming): Promise<void> {
    try {
      await this.core.acknowledge(profileId, item);
    } catch (error) {
      if (error.code !== 'ENOENT') { throw error as Error; }
      // 清除可能发生在导出完成前。用同一收件 ID 重建核心校验副本，不再入库。
      const discard: fileIo.File = this.store.createDiscardFile();
      try {
        await this.core.copy(profileId, item, discard.fd);
        if (fileIo.statSync(discard.fd).size !== item.size) { throw new Error('Taildrop inbox file size mismatch'); }
      } finally { fileIo.closeSync(discard); }
      await this.core.acknowledge(profileId, item);
    }
    await this.store.forgetReceipt(profileId, item.id);
  }
}
