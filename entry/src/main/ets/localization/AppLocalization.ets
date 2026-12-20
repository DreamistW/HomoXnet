import { common } from '@kit.AbilityKit';
import { i18n, resourceManager } from '@kit.LocalizationKit';
import { MESSAGE_CATALOG, MessageDefinition } from './MessageCatalog';

export class LanguageMode {
  static readonly SYSTEM: string = 'system';
  static readonly CHINESE: string = 'zh-CN';
  static readonly ENGLISH: string = 'en-US';
}

// A locale-specific resource manager avoids asynchronous configuration changes
// leaving an existing Select's value and option list in different languages.
export class AppLocalization {
  private static context: common.Context | undefined = undefined;
  private static mode: string = LanguageMode.SYSTEM;
  private static managers: Map<string, resourceManager.ResourceManager> = new Map();
  private static keys: Map<string, string> = new Map(
    MESSAGE_CATALOG.map((item: MessageDefinition): [string, string] => [item.source, item.key]));

  static validMode(mode: string): boolean {
    return mode === LanguageMode.SYSTEM || mode === LanguageMode.CHINESE || mode === LanguageMode.ENGLISH;
  }

  static resolveLocale(mode: string, systemLanguage: string): string {
    if (mode === LanguageMode.ENGLISH || mode === LanguageMode.CHINESE) { return mode; }
    return systemLanguage.toLowerCase().startsWith('en') ? LanguageMode.ENGLISH : LanguageMode.CHINESE;
  }

  static attach(context: common.Context, mode: string): void {
    AppLocalization.context = context;
    AppLocalization.managers.clear();
    AppLocalization.setMode(mode);
  }

  static setMode(mode: string): void {
    if (!AppLocalization.validMode(mode)) { return; }
    AppLocalization.mode = mode;
    AppLocalization.refreshSystemLanguage();
  }

  static refreshSystemLanguage(): void {
    const locale: string = AppLocalization.resolveLocale(AppLocalization.mode, i18n.System.getSystemLanguage());
    if (AppStorage.get<string>('appLocale') !== locale) { AppStorage.setOrCreate('appLocale', locale); }
  }

  private static manager(locale: string): resourceManager.ResourceManager | undefined {
    let manager = AppLocalization.managers.get(locale);
    if (manager === undefined && AppLocalization.context !== undefined) {
      const config = AppLocalization.context.resourceManager.getConfigurationSync();
      config.locale = locale;
      manager = AppLocalization.context.resourceManager.getOverrideResourceManager(config);
      AppLocalization.managers.set(locale, manager);
    }
    return manager;
  }

  // 少数同形中文需要不同英文（“关闭”按钮为 Close，出口节点的关闭为 Off），
  // 这类调用点用显式词条名取值，中文仍直接使用源文案。
  static keyText(key: string, source: string,
    locale: string = AppStorage.get<string>('appLocale') ?? LanguageMode.CHINESE): string {
    if (locale !== LanguageMode.ENGLISH) { return source; }
    try {
      return AppLocalization.manager(locale)?.getStringByNameSync(key) ?? source;
    } catch (_) {
      return source;
    }
  }

  static text(message: string, locale: string = AppStorage.get<string>('appLocale') ?? LanguageMode.CHINESE): string {
    if (locale !== LanguageMode.ENGLISH || !/[\u4e00-\u9fff]/.test(message)) { return message; }
    const direct: string | undefined = AppLocalization.translateMessage(message, locale);
    if (direct !== undefined) { return direct; }
    // 多账号失败摘要由运行态按行拼接，逐行与逐段翻译后再还原分隔符。
    if (message.includes('\n') || message.includes('；')) {
      const parts: string[] = message.split(/(\n|；)/);
      for (let index: number = 0; index < parts.length; index += 2) {
        parts[index] = AppLocalization.translateSegment(parts[index], locale);
      }
      return parts.join('');
    }
    return AppLocalization.translateSegment(message, locale);
  }

  // 形如「账号：原因」的拼接行只翻译原因部分，账号主键保持原样。
  private static translateSegment(segment: string, locale: string): string {
    const direct: string | undefined = AppLocalization.translateMessage(segment, locale);
    if (direct !== undefined) { return direct; }
    const separator: number = segment.lastIndexOf('：');
    if (separator < 0) { return segment; }
    const reason: string | undefined = AppLocalization.translateMessage(segment.substring(separator + 1), locale);
    return reason === undefined ? segment : `${segment.substring(0, separator + 1)}${reason}`;
  }

  private static translateMessage(message: string, locale: string): string | undefined {
    const key: string | undefined = AppLocalization.keys.get(message);
    try {
      if (key !== undefined) { return AppLocalization.manager(locale)?.getStringByNameSync(key) ?? message; }
      // State is stored as a source message, so cached Ping/error/diagnostic
      // results can be translated again immediately without reconnecting.
      const diagnostic = /^(Tailscale|WireGuard) · (.+)$/.exec(message);
      if (diagnostic !== null) {
        return `${diagnostic[1]} · ${AppLocalization.text(diagnostic[2], locale)}`;
      }
      for (const item of MESSAGE_CATALOG) {
        if (!item.source.includes('%s')) { continue; }
        const pattern: string = item.source.split('%s')
          .map((part: string): string => part.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('([\\s\\S]+?)');
        const match = new RegExp(`^${pattern}$`).exec(message);
        if (match === null) { continue; }
        const args: string[] = match.slice(1).map((value: string): string => AppLocalization.text(value, locale));
        return AppLocalization.manager(locale)?.getStringByNameSync(item.key, ...args) ?? message;
      }
    } catch (_) {
      // Resource failure must not break connection controls or expose secrets.
    }
    return undefined;
  }
}
