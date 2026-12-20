import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { serializeWireGuardConfig } from './WireGuardConfig';
import { WireGuardConfigStore } from './WireGuardConfigStore';
import { WIREGUARD_LEGACY_ALIAS, WireGuardMigrationResult, WireGuardRepository } from './WireGuardRepository';

const TAG = 'WireGuardMigration';

// 旧单配置一次性迁移：数据库事务提交并回读校验后才删除 Asset 记录。
// 任一步失败都保留旧记录，下次启动重试不会重复导入。
// 探针可传入隔离库名与专用别名，从不触碰产品库和用户 Asset 记录。
export interface LegacyMigrationScope {
  databaseName: string;
  alias: string;
}

let migrationRunning: Promise<void> | undefined = undefined;

export async function runLegacyMigration(context: common.Context,
  scope?: LegacyMigrationScope): Promise<void> {
  const databaseName: string = scope !== undefined ? scope.databaseName : '';
  const alias: string = scope !== undefined ? scope.alias : WIREGUARD_LEGACY_ALIAS;
  if (scope !== undefined) {
    // 隔离范围不共享进程级去重，避免与产品迁移互相等待。
    await migrate(context, databaseName, alias);
    return;
  }
  const active: Promise<void> | undefined = migrationRunning;
  if (active !== undefined) {
    return active;
  }
  const pending: Promise<void> = migrate(context, databaseName, alias);
  migrationRunning = pending;
  try {
    await pending;
  } finally {
    migrationRunning = undefined;
  }
}

async function migrate(context: common.Context, databaseName: string, alias: string): Promise<void> {
  const repository: WireGuardRepository = databaseName.length > 0 ?
    new WireGuardRepository(context, databaseName) : new WireGuardRepository(context);
  const state: string = await repository.migrationState();
  if (state === 'committed') {
    // 上次在提交后、清理前中断：这里只补清理，不重复写库。
    await cleanupLegacy(repository, alias);
    return;
  }
  if (state === 'cleaned') {
    return;
  }
  const store: WireGuardConfigStore = new WireGuardConfigStore(alias);
  const legacy = await store.load();
  if (legacy === undefined) {
    return;
  }
  try {
    const result: WireGuardMigrationResult = await repository.migrateLegacy(serializeWireGuardConfig(legacy));
    if (result.imported) {
      hilog.info(0, TAG, 'WIREGUARD_MIGRATION IMPORTED|count=1');
    }
    await cleanupLegacy(repository, alias);
  } catch (error) {
    // 不输出原始消息，避免把配置内容带进日志。
    const code: number = (error as BusinessError).code;
    hilog.error(0, TAG, 'WIREGUARD_MIGRATION RETAINED|code=%{public}d', Number.isSafeInteger(code) ? code : -1);
    throw error as Error;
  } finally {
    legacy.clearSecrets();
  }
}

async function cleanupLegacy(repository: WireGuardRepository, alias: string): Promise<void> {
  await new WireGuardConfigStore(alias).remove();
  await repository.markLegacyCleaned();
}
