import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { unifiedDataChannel, uniformDataStruct, uniformTypeDescriptor } from '@kit.ArkData';

const FILE_EXISTS = 13900015;
const MAX_NAME_LENGTH = 200;

// 导入后的本地副本：显示名与缓存路径分开，缓存文件名使用随机 UUID。
export class TaildropSourceFile {
  name: string = '';
  path: string = '';
  size: number = 0;
}

// Picker、拖拽与剪贴板来源统一复制到应用缓存，发送时不再依赖临时授权或系统 URI。
export class TaildropFileSource {
  private readonly context: common.UIAbilityContext;
  private readonly directory: string;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
    this.directory = `${context.cacheDir}/taildrop-incoming`;
  }

  // 目录只在首次使用时创建；已存在目录直接复用。
  private ensureDirectory(): void {
    try {
      fileIo.mkdirSync(this.directory);
    } catch (error) {
      if (error.code !== FILE_EXISTS) { throw error as Error; }
    }
  }

  // 缓存文件名不使用用户可见名称，避免重名覆盖与路径穿越。
  private uniquePath(extension: string): string {
    return `${this.directory}/${util.generateRandomUUID(false)}${extension}`;
  }

  // 只删除本类自己创建的副本路径；调用方传入的原始 URI 不会进入此函数。
  private static removeCopy(path: string): void {
    try { fileIo.unlinkSync(path); } catch (_) { /* 副本可能已被消费或尚未创建 */ }
  }

  // 拖拽批量导入：只处理调用方已按剩余额度裁剪的 URI，中途失败清理已复制副本。
  async importUris(uris: string[]): Promise<TaildropSourceFile[]> {
    const files: TaildropSourceFile[] = [];
    try {
      for (const uri of uris) {
        const encoded: string = uri.split(/[?#]/)[0].split('/').pop() ?? '';
        let name: string = encoded;
        try { name = decodeURIComponent(encoded); } catch (_) { name = encoded; }
        files.push(await this.importUri(uri, name));
      }
      return files;
    } catch (error) {
      TaildropFileSource.cleanup(files);
      throw error as Error;
    }
  }

  private static cleanup(files: TaildropSourceFile[]): void {
    files.forEach((file: TaildropSourceFile): void => TaildropFileSource.removeCopy(file.path));
  }

  private static extensionOf(name: string): string {
    const dot: number = name.lastIndexOf('.');
    return dot > 0 ? name.substring(dot) : '';
  }

  // 单段文件名清理：去掉目录分隔、控制字符与保留符号，保留扩展名顺序。
  static sanitize(name: string): string {
    let decoded: string = name;
    try { decoded = decodeURIComponent(name); } catch (_) { decoded = name; }
    const segment: string = decoded.split(/[\\/]/).pop() ?? '';
    let clean: string = segment.replace(/[\u0000-\u001f<>:"|?*]/g, '_').replace(/^\.+/, '').trim();
    if (clean.length === 0) { clean = util.generateRandomUUID(false); }
    if (clean.length > MAX_NAME_LENGTH) {
      const extension: string = TaildropFileSource.extensionOf(clean);
      const keep: number = Math.max(1, MAX_NAME_LENGTH - extension.length);
      clean = `${clean.substring(0, keep)}${extension}`;
    }
    return clean;
  }

  private static nameFromUri(uri: string): string {
    const clean: string = uri.split(/[?#]/)[0];
    const segments: string[] = clean.split('/');
    const last: string = segments.length > 0 ? segments[segments.length - 1] : '';
    return TaildropFileSource.sanitize(last);
  }

  // 图库临时 URI 无扩展名时统一按图片处理，保证接收端能识别类型。
  private static photoName(uri: string): string {
    const name: string = TaildropFileSource.nameFromUri(uri);
    return TaildropFileSource.extensionOf(name).length > 0 ? name : `${name}.jpg`;
  }

  // 复制失败保留原始异常，并清掉本次已创建的半成品副本，不触碰原始 URI。
  async importUri(uri: string, name: string): Promise<TaildropSourceFile> {
    this.ensureDirectory();
    const safeName: string = TaildropFileSource.sanitize(name);
    const path: string = this.uniquePath(TaildropFileSource.extensionOf(safeName));
    const source: fileIo.File = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
    try {
      const stat: fileIo.Stat = fileIo.statSync(source.fd);
      if (!stat.isFile()) { throw new Error('Taildrop source is not a regular file'); }
      const destination: fileIo.File = await fileIo.open(path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        await fileIo.copyFile(source.fd, destination.fd);
      } finally {
        await fileIo.close(destination);
      }
      const result: TaildropSourceFile = new TaildropSourceFile();
      result.name = safeName;
      result.path = path;
      result.size = stat.size;
      return result;
    } catch (error) {
      TaildropFileSource.removeCopy(path);
      throw error as Error;
    } finally {
      await fileIo.close(source);
    }
  }

  // 图片只从图库选取；maxSelectNumber 与剩余额度一致，已选数量再截断一次。
  async pickImages(limit: number): Promise<TaildropSourceFile[]> {
    const options = new photoAccessHelper.PhotoSelectOptions();
    options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
    options.maxSelectNumber = Math.max(1, limit);
    const result = await new photoAccessHelper.PhotoViewPicker().select(options);
    const files: TaildropSourceFile[] = [];
    try {
      for (const uri of result.photoUris.slice(0, Math.max(0, limit))) {
        files.push(await this.importUri(uri, TaildropFileSource.photoName(uri)));
      }
      return files;
    } catch (error) {
      // 中途失败时不留下任何已复制但未交付的副本。
      TaildropFileSource.cleanup(files);
      throw error as Error;
    }
  }

  // 文件选择不限后缀，真正限制由接收端与核心决定。
  async pickFiles(limit: number): Promise<TaildropSourceFile[]> {
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = Math.max(1, limit);
    options.selectMode = picker.DocumentSelectMode.FILE;
    const uris: string[] = await new picker.DocumentViewPicker(this.context).select(options);
    const files: TaildropSourceFile[] = [];
    try {
      for (const uri of uris.slice(0, Math.max(0, limit))) {
        files.push(await this.importUri(uri, TaildropFileSource.nameFromUri(uri)));
      }
      return files;
    } catch (error) {
      TaildropFileSource.cleanup(files);
      throw error as Error;
    }
  }

  // 同步写必须一次写满；短写视为失败，避免静默生成截断副本。
  private static writeAll(fd: number, buffer: ArrayBuffer): void {
    const written: number = fileIo.writeSync(fd, buffer);
    if (written !== buffer.byteLength) {
      throw new Error('Taildrop staging write did not complete');
    }
  }

  private async writeText(path: string, value: string): Promise<number> {
    const encoder: util.TextEncoder = new util.TextEncoder();
    const encoded: Uint8Array = encoder.encodeInto(value);
    // 复制到独立 ArrayBuffer，避免把带偏移的视图直接交给同步写接口。
    const buffer: ArrayBuffer = new ArrayBuffer(encoded.length);
    new Uint8Array(buffer).set(encoded);
    const file: fileIo.File = await fileIo.open(path,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    try {
      TaildropFileSource.writeAll(file.fd, buffer);
    } finally {
      await fileIo.close(file);
    }
    return buffer.byteLength;
  }

  // 安全粘贴由系统组件授予读取权限；文本写 txt，图片转 png，空剪贴板返回 undefined。
  async importClipboard(textName: string, imageName: string): Promise<TaildropSourceFile | undefined> {
    const data: pasteboard.PasteData = await pasteboard.getSystemPasteboard().getData();
    const types: string[] = data.getMimeTypes();
    this.ensureDirectory();
    if (types.indexOf(pasteboard.MIMETYPE_PIXELMAP) >= 0) {
      const path: string = this.uniquePath('.png');
      try {
        const pixelMap: image.PixelMap = data.getPrimaryPixelMap();
        const packer: image.ImagePacker = image.createImagePacker();
        const option: image.PackingOption = { format: 'image/png', quality: 100 };
        let buffer: ArrayBuffer;
        try { buffer = await packer.packing(pixelMap, option); } finally { await packer.release(); }
        const file: fileIo.File = await fileIo.open(path,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
        try {
          TaildropFileSource.writeAll(file.fd, buffer);
        } finally {
          await fileIo.close(file);
        }
        const result: TaildropSourceFile = new TaildropSourceFile();
        result.name = TaildropFileSource.sanitize(imageName);
        result.path = path;
        result.size = buffer.byteLength;
        return result;
      } catch (error) {
        TaildropFileSource.removeCopy(path);
        throw error as Error;
      }
    }
    if (types.indexOf(pasteboard.MIMETYPE_TEXT_PLAIN) < 0 &&
      types.indexOf(pasteboard.MIMETYPE_TEXT_HTML) < 0) {
      return undefined;
    }
    const text: string = data.getPrimaryText();
    if (text.length === 0) { return undefined; }
    const path: string = this.uniquePath('.txt');
    const result: TaildropSourceFile = new TaildropSourceFile();
    result.name = TaildropFileSource.sanitize(textName);
    result.path = path;
    try {
      result.size = await this.writeText(path, text);
      return result;
    } catch (error) {
      TaildropFileSource.removeCopy(path);
      throw error as Error;
    }
  }
}

// 文件管理器可提供 File 对象或 FileUri 记录，拖拽入口同时兼容两者。
export function getDroppedTaildropUris(event: DragEvent | undefined): string[] {
  const uris: string[] = [];
  try {
    const records: unifiedDataChannel.UnifiedRecord[] = event?.getData()?.getRecords() ?? [];
    for (const record of records) {
      const uri: string = record.getType() === uniformTypeDescriptor.UniformDataType.FILE_URI ?
        (record.getValue() as uniformDataStruct.FileUri).oriUri : (record as unifiedDataChannel.File).uri;
      if (typeof uri === 'string' && uri.startsWith('file://')) { uris.push(uri); }
    }
  } catch (_) {
    return [];
  }
  return uris;
}
