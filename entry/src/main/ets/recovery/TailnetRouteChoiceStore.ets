import { fileIo } from '@kit.CoreFileKit';
import { TailnetRouteChoice } from '../models/TailnetSessionState';
import { TailnetProfileStore } from './TailnetProfileStore';

// UI 单写、Extension 只读；候选集合是决策身份的一部分。
export class TailnetRouteChoiceStore {
  static load(filesDir: string): TailnetRouteChoice[] {
    try {
      const choices: TailnetRouteChoice[] = JSON.parse(fileIo.readTextSync(
        `${filesDir}/tailnet-route-choices.json`)) as TailnetRouteChoice[];
      if (!Array.isArray(choices)) { return []; }
      const prefixes: Set<string> = new Set<string>();
      for (const choice of choices) {
        if (typeof choice.prefix !== 'string' || !/^[0-9a-fA-F:.]+\/[0-9]{1,3}$/.test(choice.prefix) ||
          prefixes.has(choice.prefix) || !Array.isArray(choice.candidates) || choice.candidates.length < 2 ||
          !choice.candidates.every((id: string): boolean => TailnetProfileStore.isValidProfileId(id)) ||
          typeof choice.owner !== 'string' || (choice.owner !== '' && !choice.candidates.includes(choice.owner))) {
          return [];
        }
        prefixes.add(choice.prefix);
      }
      return choices;
    } catch (_) { return []; }
  }

  // 保存完整候选指纹，运行中新增同前缀账号后旧选择不会自动沿用。
  static save(filesDir: string, choice: TailnetRouteChoice): void {
    const choices: TailnetRouteChoice[] = TailnetRouteChoiceStore.load(filesDir)
      .filter((item: TailnetRouteChoice): boolean => item.prefix !== choice.prefix);
    choices.push({ prefix: choice.prefix, candidates: choice.candidates.slice().sort(), owner: choice.owner });
    const path: string = `${filesDir}/tailnet-route-choices.json`;
    const temporary: string = `${path}.tmp`;
    const file: fileIo.File = fileIo.openSync(temporary,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    try { fileIo.writeSync(file.fd, JSON.stringify(choices)); fileIo.fsyncSync(file.fd); }
    finally { fileIo.closeSync(file); }
    fileIo.renameSync(temporary, path);
  }

  // 仅编码仍然匹配当前候选集合的决策，未决冲突保持暂停等待弹窗。
  static encode(filesDir: string, conflicts: TailnetRouteChoice[]): string {
    const saved: TailnetRouteChoice[] = TailnetRouteChoiceStore.load(filesDir);
    const encoded: string[] = [];
    for (const conflict of conflicts) {
      const choice: TailnetRouteChoice | undefined = saved.find((item: TailnetRouteChoice): boolean =>
        item.prefix === conflict.prefix && item.candidates.slice().sort().join(',') ===
        conflict.candidates.slice().sort().join(','));
      if (choice !== undefined) { encoded.push(`${choice.prefix}|${choice.owner}`); }
    }
    return encoded.join(',');
  }
}
