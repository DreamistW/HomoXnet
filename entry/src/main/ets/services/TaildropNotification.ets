import { common, wantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

export const TAILDROP_INBOX_ACTION = 'com.dreamist.homoxnet_oh.action.OPEN_TAILDROP_INBOX';
// 首启授权写入共享偏好后，通知已加载的设置页重读开关状态。
export const TAILDROP_NOTIFICATION_PREFERENCE_CHANGED = 'homoxnet-taildrop-notification-preference-changed';
// 收件箱只有一个通知入口；连续到件更新同一条通知。
const INBOX_NOTIFICATION_ID = 4278;
const PREFERENCE_FILE = 'taildrop-notifications';

// UI 写入通知偏好，VPN Extension 每次发布前从应用沙箱读取最新值。
export class TaildropNotification {
  static enabled(filesDir: string): boolean {
    try { return fileIo.readTextSync(`${filesDir}/${PREFERENCE_FILE}`) === '1'; }
    catch (_) { return false; }
  }

  // 同目录原子替换，避免 VPN 进程读到未完成写入或首选项进程缓存。
  static setEnabled(filesDir: string, enabled: boolean): void {
    const path: string = `${filesDir}/${PREFERENCE_FILE}`;
    const temporary: string = `${path}.tmp`;
    const file: fileIo.File = fileIo.openSync(temporary,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    try {
      if (fileIo.writeSync(file.fd, enabled ? '1' : '0') !== 1) {
        throw new Error('Incomplete Taildrop notification preference write');
      }
      fileIo.fsyncSync(file.fd);
    } finally { fileIo.closeSync(file); }
    fileIo.renameSync(temporary, path);
  }

  // 应用开关还需受系统授权约束；系统通知关闭时不会实际接收通知。
  static isSystemEnabled(): Promise<boolean> {
    return notificationManager.isNotificationEnabled();
  }

  // API 23 在通知被禁用时直接返回 1600004，不弹授权框；改开系统通知设置页。
  static async confirmSystemPermission(context: common.UIAbilityContext): Promise<boolean> {
    if (await TaildropNotification.isSystemEnabled()) { return true; }
    try {
      await new Promise<void>((resolve, reject): void => {
        notificationManager.requestEnableNotification(context, (error: BusinessError): void => {
          if (error) { reject(error); } else { resolve(); }
        });
      });
    } catch (error) {
      if ((error as BusinessError).code !== 1600004) {
        throw new Error(`Notification authorization failed: ${(error as BusinessError).code}`);
      }
      await notificationManager.openNotificationSettings(context);
    }
    return TaildropNotification.isSystemEnabled();
  }

  // 提交新收件后尽力通知，失败不影响核心确认，也不会重放历史文件。
  static async publish(context: common.Context): Promise<void> {
    if (!TaildropNotification.enabled(context.filesDir)) { return; }
    try {
      if (!await notificationManager.isNotificationEnabled()) { return; }
      const agent = await wantAgent.getWantAgent({
        wants: [{ bundleName: context.applicationInfo.name, moduleName: 'entry', abilityName: 'EntryAbility',
          action: TAILDROP_INBOX_ACTION }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: INBOX_NOTIFICATION_ID,
        wantAgentFlags: [wantAgent.WantAgentFlags.CONSTANT_FLAG]
      });
      const title: string = context.resourceManager.getStringByNameSync('taildrop_notification_title');
      const text: string = context.resourceManager.getStringByNameSync('taildrop_notification_body');
      if (!TaildropNotification.enabled(context.filesDir)) { return; }
      await notificationManager.publish({
        id: INBOX_NOTIFICATION_ID,
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION,
        content: { notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: { title, text } },
        wantAgent: agent,
        distributedOption: { isDistributed: false }
      });
    } catch (error) {
      hilog.warn(0, 'TaildropNotification', 'Could not publish Taildrop inbox notification: %{public}d',
        (error as BusinessError).code ?? -1);
    }
  }
}
