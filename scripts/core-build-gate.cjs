'use strict';
const { createHash } = require('node:crypto');
const { readFileSync, lstatSync } = require('node:fs');
const { join } = require('node:path');

// 不加载 Python、子模块或缓存的 JSON；守住直接执行 Hvigor 和增量构建入口。
function verifyInstalledCore(entry) {
  const mode = process.env.HOMOXNET_CORE_MODE ?? 'release';
  // OpenHarmony 发布项目只接受已锁定的公开发行包。
  if (mode !== 'release') throw new Error('Invalid HOMOXNET_CORE_MODE');
  const lock = JSON.parse(readFileSync(join(entry, '..', 'vpn-cores.lock.json'), 'utf8'));
  const validHash = value => typeof value === 'string' && /^(?!0{64}$)[a-f0-9]{64}$/.test(value);
  if (lock.repository !== 'DreamistW/ohos-vpn-cores' || lock.asset !== 'ohos-vpn-cores-arm64-v8a.tar.gz' ||
      !validHash(lock.archiveSha256) || lock.manifest?.schema !== 1 || lock.manifest.abiVersion !== 1 ||
      lock.manifest.target !== 'openharmony/arm64' || !validHash(lock.manifest.buildId)) {
    throw new Error('Invalid vpn-cores.lock.json');
  }
  for (const [name, dir] of [['libvpncore.so', 'libs/arm64-v8a'], ['libvpncore.h', 'src/main/cpp/include']]) {
    const path = join(entry, dir, name);
    const expected = lock.files?.[name];
    if (!validHash(expected) || !lstatSync(path).isFile() ||
        createHash('sha256').update(readFileSync(path)).digest('hex') !== expected) {
      throw new Error(`Locked core mismatch: ${name}; run scripts/install-core.py`);
    }
  }
  const licenseFiles = Object.entries(lock.files ?? {}).filter(([name]) =>
    ['LICENSE', 'AUTHORS', 'THIRD_PARTY_NOTICES.md'].includes(name) || name.startsWith('third_party_licenses/'));
  if (licenseFiles.length === 0) throw new Error('Locked core license inventory is empty');
  for (const [name, expected] of licenseFiles) {
    const relative = name.split('/');
    if (relative.some(part => !part || part === '.' || part === '..')) {
      throw new Error(`Invalid locked license path: ${name}`);
    }
    const path = join(entry, 'src/main/resources/rawfile/licenses', ...relative);
    if (!validHash(expected) || !lstatSync(path).isFile() ||
        createHash('sha256').update(readFileSync(path)).digest('hex') !== expected) {
      throw new Error(`Locked core license mismatch: ${name}; run scripts/install-core.py`);
    }
  }
}

module.exports = { verifyInstalledCore };
if (require.main === module) verifyInstalledCore(join(__dirname, '..', 'entry'));
