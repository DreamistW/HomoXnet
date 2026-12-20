import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const MAX_BYTES = 64 * 1024 * 1024;
const REDACTED = '[REDUCTED]';

export class OperationLog {
  private static filesDir: string = '';
  private static logFileName: string = '';

  static initialize(filesDir: string): void {
    OperationLog.filesDir = filesDir;
    try {
      const names: string[] = fileIo.listFileSync(filesDir)
        .filter((name: string): boolean => /^HomoXnet-\d{4}-\d{2}-\d{2}-\d{2}-\d{2}-\d{2}\.log$/.test(name))
        .sort();
      OperationLog.logFileName = names.length > 0 ? names[names.length - 1] : OperationLog.nameFor(new Date());
    } catch (_) {
      OperationLog.logFileName = OperationLog.nameFor(new Date());
    }
    OperationLog.info('Application started');
  }

  static path(): string {
    return `${OperationLog.filesDir}/${OperationLog.logFileName}`;
  }

  static async exportSnapshot(cacheDir: string): Promise<string> {
    const source: string = OperationLog.path();
    const size: number = fileIo.statSync(source).size;
    if (size === 0 || size > MAX_BYTES) {
      throw new Error('Log file is empty or exceeds the size limit');
    }
    const name: string = OperationLog.nameFor(new Date());
    const snapshot: string = `${cacheDir}/${name}`;
    await fileIo.copyFile(source, snapshot);
    if (fileIo.statSync(snapshot).size !== size) {
      throw new Error('Exported log snapshot is incomplete');
    }
    return snapshot;
  }

  static info(message: string): void {
    OperationLog.write('INFO', message);
  }

  static warn(message: string): void {
    OperationLog.write('WARN', message);
  }

  static error(message: string, original: Object): void {
    let detail: string = '';
    try {
      detail = original instanceof Error ? original.message : JSON.stringify(original);
    } catch (_) {
      detail = 'Original error could not be read';
    }
    OperationLog.write('ERROR', `${message} | original_error=${detail}`);
  }

  private static redact(value: string): string {
    // 源码路径及行号是排障关键，先寄存再回填，避免被域名/IPv6/长度类规则误脱敏。
    const paths: string[] = [];
    const staged: string = value.replace(
      /[A-Za-z0-9_.-]*entry\/src\/main\/[A-Za-z0-9_./-]*\.(?:ets|ts|cpp|go|json5)(?::\d+(?::\d+)?)?/g,
      (match: string): string => {
        paths.push(match);
        return `\u0001${paths.length - 1}\u0001`;
      });
    const redacted: string = staged
      .replace(/[\r\n\t]+/g, ' ')
      .replace(/\b[a-z][a-z0-9+.-]*:\/\/[^\s"'<>|]+/gi, REDACTED)
      .replace(/\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b/gi, REDACTED)
      .replace(/\b(?:[a-z0-9-]+\.)+[a-z]{2,}\b/gi, REDACTED)
      .replace(/\b(?:\d{1,3}\.){3}\d{1,3}(?:\/\d{1,2})?\b/g, REDACTED)
      .replace(/(?:[0-9a-f]{0,4}:){2,}[0-9a-f:.%]+(?:\/\d{1,3})?/gi, REDACTED)
      .replace(/\b(?:privatekey|presharedkey|publickey|authkey|password|token|secret)\s*[=:]\s*[^\s|,;]+/gi,
        REDACTED)
      .replace(/\b[A-Za-z0-9+/_-]{32,}={0,2}\b/g, REDACTED);
    return redacted.replace(/\u0001(\d+)\u0001/g, (token: string, index: string): string =>
      paths[Number(index)] ?? token).substring(0, 2048);
  }

  private static write(level: string, message: string): void {
    if (OperationLog.filesDir.length === 0) { return; }
    const now: Date = new Date();
    const date: string = `${now.getFullYear()}-${OperationLog.two(now.getMonth() + 1)}-${OperationLog.two(now.getDate())}`;
    const time: string = `${OperationLog.two(now.getHours())}:${OperationLog.two(now.getMinutes())}:` +
      OperationLog.two(now.getSeconds());
    const safeMessage: string = OperationLog.redact(message);
    const line: string = `[${date} ${time}] ${level} ${safeMessage}\n`;
    const bytes: Uint8Array = new util.TextEncoder().encodeInto(line);
    const path: string = OperationLog.path();
    let file: fileIo.File | undefined = undefined;
    try {
      let size: number = 0;
      try { size = fileIo.statSync(path).size; } catch (_) {}
      const mode: number = fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE |
        (size + bytes.length > MAX_BYTES ? fileIo.OpenMode.TRUNC : fileIo.OpenMode.APPEND);
      file = fileIo.openSync(path, mode);
      const written: number = fileIo.writeSync(file.fd, line);
      if (written !== bytes.length) {
        throw new Error('short operation log write');
      }
    } catch (_) {
      hilog.warn(0, 'OperationLog', 'Operation log write failed');
    } finally {
      if (file !== undefined) {
        try { fileIo.closeSync(file); } catch (_) {}
      }
    }
  }

  private static two(value: number): string {
    return value < 10 ? `0${value}` : `${value}`;
  }

  private static nameFor(now: Date): string {
    return `HomoXnet-${now.getFullYear()}-${OperationLog.two(now.getMonth() + 1)}-` +
      `${OperationLog.two(now.getDate())}-${OperationLog.two(now.getHours())}-` +
      `${OperationLog.two(now.getMinutes())}-${OperationLog.two(now.getSeconds())}.log`;
  }
}
