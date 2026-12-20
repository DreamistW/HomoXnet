import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { WireGuardConfig, WireGuardConfigError, parseWireGuardConfig, serializeWireGuardConfig } from './WireGuardConfig';

// One encrypted record makes replacement atomic across keys and network settings.
// No secrets in preferences, files, Asset labels, Want parameters or diagnostics.
export class WireGuardConfigStore {
  private alias: string;

  constructor(alias: string = 'homoxnet.wireguard.config.v1') {
    this.alias = alias;
  }

  private query(): asset.AssetMap {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto(this.alias));
    return query;
  }

  async save(config: WireGuardConfig): Promise<void> {
    const bytes: Uint8Array = new util.TextEncoder().encodeInto(serializeWireGuardConfig(config));
    try {
      if (bytes.length > 1024) {
        throw new WireGuardConfigError('配置超出当前安全存储的 1024 字节限制，请减少路由条目');
      }
      const changes: asset.AssetMap = new Map();
      changes.set(asset.Tag.SECRET, bytes);
      try {
        await asset.update(this.query(), changes);
      } catch (error) {
        if ((error as BusinessError).code !== 24000002) {
          throw new Error('安全存储写入失败，原配置已保留');
        }
        const attributes: asset.AssetMap = this.query();
        attributes.set(asset.Tag.SECRET, bytes);
        attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
        attributes.set(asset.Tag.SYNC_TYPE, asset.SyncType.NEVER);
        attributes.set(asset.Tag.AUTH_TYPE, asset.AuthType.NONE);
        // IS_PERSISTENT defaults to false; do not request persistent-data permission.
        try {
          await asset.add(attributes);
        } catch (_) {
          throw new Error('安全存储写入失败');
        }
      }
    } finally {
      bytes.fill(0);
    }
  }

  async load(): Promise<WireGuardConfig | undefined> {
    const query: asset.AssetMap = this.query();
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    let records: asset.AssetMap[];
    try {
      records = await asset.query(query);
    } catch (error) {
      if ((error as BusinessError).code === 24000002) {
        return undefined;
      }
      throw new Error('无法读取 WireGuard 安全配置，请解锁设备后重试');
    }
    if (records.length !== 1) {
      throw new Error('WireGuard 安全配置记录异常');
    }
    const bytes: Uint8Array = records[0].get(asset.Tag.SECRET) as Uint8Array;
    try {
      return parseWireGuardConfig(util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(bytes));
    } finally {
      bytes.fill(0);
      records[0].clear();
    }
  }

  async remove(): Promise<void> {
    try {
      await asset.remove(this.query());
    } catch (error) {
      if ((error as BusinessError).code !== 24000002) {
        throw new Error('删除安全配置失败，请重试');
      }
    }
  }
}
