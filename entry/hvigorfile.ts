// @ts-nocheck – Template file, only used when copied into a project directory
import { hapTasks } from '@ohos/hvigor-ohos-plugin';
import { verifyInstalledCore } from '../scripts/core-build-gate.cjs';

export default {
  system: hapTasks /* Built-in plugin of Hvigor. It cannot be modified. */,
  // 每轮配置重新读取磁盘，不能依赖可能被增量构建跳过的编译任务。
  plugins: [{
    pluginId: 'homoxnet-core-integrity',
    apply(node) {
      verifyInstalledCore(node.getNodePath());
    }
  }],
};
