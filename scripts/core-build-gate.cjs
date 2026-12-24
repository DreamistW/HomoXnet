'use strict';
const { createHash } = require('node:crypto');
const { readFileSync, lstatSync } = require('node:fs');
const { join } = require('node:path');
const { isDeepStrictEqual } = require('node:util');

const TARGETS = {
  'arm64-v8a': { target: 'openharmony/arm64', asset: 'ohos-vpn-cores-arm64-v8a.tar.gz' },
  'x86_64': { target: 'openharmony/amd64', asset: 'ohos-vpn-cores-x86_64.tar.gz' },
};
const VERSION_PATTERN = /^v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-(?:pre|rc)\.[1-9][0-9]*)?$/;

function readJson5(path) {
  return JSON.parse(readFileSync(path, 'utf8').replace(/,\s*([}\]])/g, '$1'));
}

function verifyInstalledCore(entry) {
  const mode = process.env.HOMOXNET_CORE_MODE ?? 'release';
  // OpenHarmony 发布项目只接受已锁定的公开发行包。
  if (mode !== 'release') throw new Error('Invalid HOMOXNET_CORE_MODE');
  const project = join(entry, '..');
  const lock = JSON.parse(readFileSync(join(project, 'vpn-cores.lock.json'), 'utf8'));
  const validHash = value => typeof value === 'string' && /^(?!0{64}$)[a-f0-9]{64}$/.test(value);
  if (lock.schema !== 2 || lock.repository !== 'DreamistW/ohos-vpn-cores' ||
      typeof lock.version !== 'string' || !VERSION_PATTERN.test(lock.version) ||
      lock.targets === null || typeof lock.targets !== 'object' ||
      Object.keys(lock.targets).sort().join(',') !== Object.keys(TARGETS).sort().join(',')) {
    throw new Error('Invalid vpn-cores.lock.json');
  }
  for (const [abi, spec] of Object.entries(TARGETS)) {
    const target = lock.targets[abi];
    const manifest = target?.manifest;
    if (!target || target.asset !== spec.asset || !validHash(target.archiveSha256) ||
        !manifest || manifest.schema !== 1 || manifest.abiVersion !== 1 ||
        manifest.target !== spec.target || manifest.version !== lock.version ||
        !validHash(manifest.buildId) || !validHash(target.files?.['core-manifest.json']) ||
        !target.files || !validHash(target.files['libvpncore.so']) || !validHash(target.files['libvpncore.h'])) {
      throw new Error('Invalid locked target: ' + abi);
    }
    const embedded = target['core-manifest.json'];
    if (typeof embedded !== 'string' ||
        createHash('sha256').update(Buffer.from(embedded, 'utf8')).digest('hex') !== target.files['core-manifest.json'] ||
        !isDeepStrictEqual(JSON.parse(embedded), manifest)) {
      throw new Error('Invalid embedded core manifest: ' + abi);
    }
  }
  const profile = readJson5(join(entry, 'build-profile.json5'));
  const filters = profile?.buildOption?.externalNativeOptions?.abiFilters;
  if (!Array.isArray(filters) || filters.length === 0 ||
      filters.some(abi => !Object.prototype.hasOwnProperty.call(TARGETS, abi)) ||
      new Set(filters).size !== filters.length) {
    throw new Error('Invalid entry/build-profile.json5 abiFilters');
  }
  const sharedHeader = lock.targets[filters[0]].files['libvpncore.h'];
  for (const abi of filters) {
    const target = lock.targets[abi];
    if (target.files['libvpncore.h'] !== sharedHeader) {
      throw new Error('Locked ABI header mismatch: ' + abi);
    }
    const corePath = join(entry, 'libs', abi, 'libvpncore.so');
    if (!lstatSync(corePath).isFile() ||
        createHash('sha256').update(readFileSync(corePath)).digest('hex') !== target.files['libvpncore.so']) {
      throw new Error(`Locked core mismatch: ${abi}/libvpncore.so; run scripts/install-core.py --abi ${abi}`);
    }
    const headerPath = join(entry, 'src/main/cpp/include/libvpncore.h');
    if (!lstatSync(headerPath).isFile() ||
        createHash('sha256').update(readFileSync(headerPath)).digest('hex') !== target.files['libvpncore.h']) {
      throw new Error('Locked core mismatch: libvpncore.h; run scripts/install-core.py');
    }
    const licenseFiles = Object.entries(target.files).filter(([name]) =>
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
}

module.exports = { verifyInstalledCore };
if (require.main === module) verifyInstalledCore(join(__dirname, '..', 'entry'));
