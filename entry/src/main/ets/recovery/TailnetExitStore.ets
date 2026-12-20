import { TailnetProfileStore } from './TailnetProfileStore';

// 唯一出口与账号勾选共享原子文档；临时不可用不会覆盖用户意图。
export interface TailnetExitSelection {
  profileId: string;
  address: string;
  updatedAt: number;
}

export class TailnetExitStore {
  static load(filesDir: string): TailnetExitSelection {
    return TailnetProfileStore.loadDocument(filesDir)?.exitSelection ??
      { profileId: '', address: '', updatedAt: 0 };
  }

  static save(filesDir: string, profileId: string, address: string): void {
    TailnetProfileStore.setExit(filesDir, { profileId, address, updatedAt: Date.now() });
  }
}
