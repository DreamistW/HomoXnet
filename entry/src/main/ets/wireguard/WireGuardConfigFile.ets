import { AppLocalization } from '../localization/AppLocalization';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { unifiedDataChannel, uniformDataStruct, uniformTypeDescriptor } from '@kit.ArkData';
import { fileIo, picker } from '@kit.CoreFileKit';
import { WireGuardConfig, WireGuardConfigError, parseWireGuardConfig } from './WireGuardConfig';

// 文件管理器可提供 File 对象或 FileUri 记录，两个导入入口共用此校验。
export function getDroppedWireGuardFile(event: DragEvent | undefined): string {
  try {
    const records: unifiedDataChannel.UnifiedRecord[] = event?.getData()?.getRecords() ?? [];
    if (records.length !== 1) { return ''; }
    const record = records[0];
    const uri: string = record.getType() === uniformTypeDescriptor.UniformDataType.FILE_URI ?
      (record.getValue() as uniformDataStruct.FileUri).oriUri : (record as unifiedDataChannel.File).uri;
    if (typeof uri !== 'string' || !uri.startsWith('file://') ||
      !decodeURIComponent(uri.split(/[?#]/)[0]).toLowerCase().endsWith('.conf')) { return ''; }
    return uri;
  } catch (_) {
    return '';
  }
}

export async function selectWireGuardConfig(context: common.UIAbilityContext): Promise<WireGuardConfig | undefined> {
  const options = new picker.DocumentSelectOptions();
  options.maxSelectNumber = 1;
  options.selectMode = picker.DocumentSelectMode.FILE;
  options.fileSuffixFilters = ['WireGuard (*.conf)|.conf', AppLocalization.text('所有文件 (*.*)|.*')];
  const uris: string[] = await new picker.DocumentViewPicker(context).select(options);
  return uris.length === 0 ? undefined : readWireGuardConfigFile(uris[0]);
}

export function readWireGuardConfigFile(uri: string): WireGuardConfig {
  let file: fileIo.File | undefined;
  let buffer: Uint8Array | undefined;
  try {
    file = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
    const size: number = fileIo.statSync(file.fd).size;
    if (size < 1 || size > 65536) {
      throw new WireGuardConfigError('配置文件必须在 1 到 65536 字节之间');
    }
    buffer = new Uint8Array(size);
    let offset: number = 0;
    while (offset < size) {
      const chunk = new ArrayBuffer(size - offset);
      try {
        const count: number = fileIo.readSync(file.fd, chunk);
        if (count <= 0) {
          throw new Error('incomplete read');
        }
        buffer.set(new Uint8Array(chunk, 0, count), offset);
        offset += count;
      } finally {
        new Uint8Array(chunk).fill(0);
      }
    }
    let content: string;
    try {
      content = util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(buffer);
    } catch (_) {
      // 编码不受支持属于输入校验，不应展示运行堆栈。
      throw new WireGuardConfigError('读取配置文件失败，请选择有效的 UTF-8 配置文件');
    }
    return parseWireGuardConfig(content);
  } catch (error) {
    if (error instanceof WireGuardConfigError) {
      throw error;
    }
    // 文件访问和读取异常保留原始身份，不能冒充配置校验提示。
    throw error as Error;
  } finally {
    buffer?.fill(0);
    if (file !== undefined) {
      try {
        fileIo.closeSync(file.fd);
      } catch (_) {
      }
    }
  }
}
