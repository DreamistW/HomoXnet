import { OperationLog } from './OperationLog';
import { ConnectionErrorSnapshot } from '../models/ConnectionErrorSnapshot';

// 错误只保存已脱敏的展示快照，不持有异常对象或配置中的凭据。
export interface AppErrorNotice {
  id: number;
  title: string;
  message: string;
  detail: string;
  showStack: boolean;
}

interface ExceptionFields {
  name?: string;
  message?: string;
  code?: number | string;
  stack?: string;
}

export type AppErrorHost = (notice: AppErrorNotice) => void;

// 统一接收可恢复的操作错误；同一错误只排一次，窗口重建后继续展示未确认项。
export class AppErrorReporter {
  private static nextId: number = 0;
  private static pending: AppErrorNotice[] = [];
  private static host: AppErrorHost | undefined = undefined;
  private static presenting: boolean = false;
  private static readonly MAX_DETAIL_LENGTH: number = 16384;

  // 保留错误码、消息和调用栈的原义，只遮蔽认证链接、密钥及口令。
  static safeDetail(original: Object): string {
    let value: string = '';
    try {
      if (typeof original === 'string') {
        value = original;
      } else if (original !== null && original !== undefined) {
        const fields: ExceptionFields = original as ExceptionFields;
        const parts: string[] = [];
        if (typeof fields.name === 'string' && fields.name.length > 0) { parts.push(fields.name); }
        if (typeof fields.code === 'number' || typeof fields.code === 'string') { parts.push(`code=${fields.code}`); }
        if (typeof fields.message === 'string' && fields.message.length > 0) { parts.push(fields.message); }
        if (typeof fields.stack === 'string' && fields.stack.length > 0) { parts.push(fields.stack); }
        value = parts.length > 0 ? parts.join('\n') : JSON.stringify(original);
      }
    } catch (_) {
      value = '';
    }
    return AppErrorReporter.redact(value || 'No exception details were provided');
  }

  private static redact(value: string): string {
    return value
      .replace(/-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----[\s\S]*?-----END (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/g,
        '[REDACTED]')
      .replace(/https?:\/\/(?:login|controlplane)\.tailscale\.com\/[^\s"'<>]+/gi, '<redacted-auth-url>')
      .replace(/\btskey-[a-z0-9_-]+/gi, '[REDACTED]')
      .replace(/\b(?:private[ _-]?key|preshared[ _-]?key|auth[ _-]?key|password|token|secret)\b["']?\s*[=:]\s*["']?[^\s"',;}]+/gi,
        '[REDACTED]')
      .replace(/\bBearer\s+[^\s"',;}]+/gi, 'Bearer [REDACTED]')
      .replace(/\b(?:auth(?:orization)?[ _-]?(?:url|link))\b["']?\s*[=:]\s*["']?[^\s"',;}]+/gi,
        '<redacted-auth-url>')
      .replace(/(https?:\/\/)[^\s/@]+:[^\s/@]+@/gi, '$1[REDACTED]@')
      .replace(/[A-Za-z0-9+/]{43}=/g, '[REDACTED]')
      .substring(0, AppErrorReporter.MAX_DETAIL_LENGTH);
  }

  // 将底层常见网络原因映射为可读摘要；无法识别时保留原异常供排查。
  static connectionMessage(protocol: string, detail: string): string {
    // native 状态类失败与网络无关，避免误导用户排查网络或服务端。
    if (/native 会话启动失败/.test(detail)) {
      if (/已在运行|EBUSY/.test(detail)) { return `连接 ${protocol} 失败，核心会话仍在运行，请先断开连接后重试`; }
      return `连接 ${protocol} 失败，隧道配置未通过核心校验或会话启动失败，请检查隧道配置后重试`;
    }
    // 隧道级配置错误（如域名 endpoint 解析失败转 configError）与网络无关。
    if (/tunnel configuration failed/i.test(detail)) {
      return `连接 ${protocol} 失败，隧道配置未通过校验，请查看各行错误提示`;
    }
    if (/refused|ECONNREFUSED/i.test(detail)) { return `连接 ${protocol} 失败，服务端拒绝连接`; }
    if (/timeout|timed out|超时/i.test(detail)) { return `连接 ${protocol} 超时，请检查网络和服务端状态`; }
    if (detail.includes('无法解析自定义 DNS 域名')) { return '无法解析自定义 DNS 域名'; }
    if (/resolve|no such host|DNS/i.test(detail)) { return `连接 ${protocol} 失败，无法解析服务端地址`; }
    return `连接 ${protocol} 失败，请检查网络或服务端设置后重试`;
  }

  // 同一来源只负责一次上报；日志记录与弹框共享脱敏边界。
  static report(message: string, original: Object, title: string = '操作失败', showStack: boolean = true): void {
    const detail: string = AppErrorReporter.safeDetail(original);
    const safeMessage: string = AppErrorReporter.redact(message);
    OperationLog.error(safeMessage, new Error(detail));
    // 预期校验提示不把异常快照交给界面；完整脱敏详情仍保留在日志中。
    AppErrorReporter.show(safeMessage, showStack ? detail : '', title, showStack);
  }

  static reportConnection(state: ConnectionErrorSnapshot, message: string, original: Object,
    title: string = '连接失败', showStack: boolean = true): void {
    AppErrorReporter.snapshot(state, message, original, title, showStack);
    AppErrorReporter.report(state.connectionError, state.connectionErrorDetail, title, showStack);
  }

  // 只写快照不上报：隧道行错误展示使用，弹窗经 reopen 查看详情。
  static snapshot(state: ConnectionErrorSnapshot, message: string, original: Object,
    title: string = '连接失败', showStack: boolean = true): void {
    state.connectionError = AppErrorReporter.redact(message);
    state.connectionErrorDetail = AppErrorReporter.safeDetail(original);
    state.connectionErrorTitle = title;
    state.connectionErrorShowStack = showStack;
  }

  // 重新查看只展示既有快照，不重复记录异常，也不触发协议操作。
  static reopen(state: ConnectionErrorSnapshot): void {
    if (state.connectionError.length === 0) { return; }
    AppErrorReporter.show(state.connectionError, state.connectionErrorDetail || state.connectionError,
      state.connectionErrorTitle || '连接失败', state.connectionErrorShowStack !== false);
  }

  private static show(safeMessage: string, detail: string, title: string, showStack: boolean = true): void {
    const visibleDetail: string = showStack ? detail : '';
    if (AppErrorReporter.pending.some((item: AppErrorNotice): boolean =>
      item.message === safeMessage && item.detail === visibleDetail && item.showStack === showStack)) { return; }
    AppErrorReporter.pending.push({ id: ++AppErrorReporter.nextId, title: title, message: safeMessage, detail: visibleDetail, showStack: showStack });
    AppErrorReporter.presentNext();
  }

  // 宿主按回调身份注册与释放，旧窗口不能解除新窗口或确认其错误。
  static attach(host: AppErrorHost): void {
    if (AppErrorReporter.host === host) { return; }
    AppErrorReporter.host = host;
    AppErrorReporter.presenting = false;
    AppErrorReporter.presentNext();
  }

  static detach(host: AppErrorHost): void {
    if (AppErrorReporter.host !== host) { return; }
    AppErrorReporter.host = undefined;
    AppErrorReporter.presenting = false;
  }

  // 仅在弹框真正消失后前进，避免关闭动画与下一个弹框重叠。
  static dismiss(id: number, host: AppErrorHost): void {
    if (AppErrorReporter.host !== host || AppErrorReporter.pending[0]?.id !== id) { return; }
    AppErrorReporter.pending.shift();
    AppErrorReporter.presenting = false;
    AppErrorReporter.presentNext();
  }

  private static presentNext(): void {
    const host: AppErrorHost | undefined = AppErrorReporter.host;
    if (host === undefined || AppErrorReporter.presenting || AppErrorReporter.pending.length === 0) { return; }
    AppErrorReporter.presenting = true;
    try {
      host(AppErrorReporter.pending[0]);
    } catch (_) {
      // 无可用窗口时保留快照，后续宿主重新挂载再展示，禁止递归报告 UI 错误。
      AppErrorReporter.detach(host);
      OperationLog.warn('Error dialog host unavailable');
    }
  }
}
