#!/usr/bin/env python3
"""Regenerate the core release lock and pinned display metadata from an archive."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import sys
import tarfile
import tempfile

from core_contract import TARGETS, VERSION_PATTERN


ROOT = Path(__file__).resolve().parents[2]
LOCK_PATH = ROOT / 'vpn-cores.lock.json'
CATALOG_PATH = ROOT / 'entry/src/main/ets/models/SecurityPatchCatalog.ets'
LICENSES_PATH = ROOT / 'entry/src/main/ets/components/OpenSourceLicensesDialog.ets'
MAX_ARCHIVE_SIZE = 192 << 20
MAX_MEMBER_SIZE = 64 << 20
HASH = re.compile(r'^[a-f0-9]{64}$')
REQUIRED = {'AUTHORS', 'LICENSE', 'THIRD_PARTY_NOTICES.md', 'SHA256SUMS.json',
            'core-build-id.txt', 'core-manifest.json', 'core-profile.json',
            'libvpncore.h', 'libvpncore.so', 'security-patch-catalog.json', 'upstream.lock'}


def fail(message):
    raise RuntimeError(message)


def sha256(blob):
    return hashlib.sha256(blob).hexdigest()


def safe_member(name):
    if not isinstance(name, str) or not name or '\\' in name or '\x00' in name:
        fail('unsafe archive member path')
    normalized = name[:-1] if name.endswith('/') else name
    path = PurePosixPath(normalized)
    if not normalized or path.is_absolute() or any(part in ('', '.', '..') for part in normalized.split('/')):
        fail('unsafe archive member path: ' + name)
    return path


def read_archive(path, expected_hash):
    if not HASH.fullmatch(expected_hash):
        fail('--sha256 must be 64 lowercase hexadecimal characters')
    archive_path = Path(path).resolve(strict=True)
    if not archive_path.is_file() or archive_path.stat().st_size > MAX_ARCHIVE_SIZE:
        fail('archive is not a regular file or exceeds size limit')
    blob = archive_path.read_bytes()
    if sha256(blob) != expected_hash:
        fail('archive SHA-256 mismatch')
    files = {}
    with tarfile.open(archive_path, mode='r:gz') as archive:
        for member in archive.getmembers():
            safe_member(member.name)
            if member.isdir():
                continue
            if not member.isfile() or member.name in files:
                fail('archive contains a non-file or duplicate member: ' + member.name)
            if member.size < 0 or member.size > MAX_MEMBER_SIZE:
                fail('invalid archive member size: ' + member.name)
            stream = archive.extractfile(member)
            contents = stream.read(MAX_MEMBER_SIZE + 1) if stream is not None else b''
            if len(contents) != member.size or len(contents) > MAX_MEMBER_SIZE:
                fail('invalid archive member length: ' + member.name)
            files[member.name] = contents
    if not REQUIRED <= files.keys():
        fail('archive is missing required members: ' + ', '.join(sorted(REQUIRED - files.keys())))
    if 'libvpncore.so' not in files or 'libvpncore.h' not in files:
        fail('archive is missing target ABI artifacts')
    return blob, files


def json_member(files, name):
    try:
        value = json.loads(files[name].decode('utf-8'))
    except (UnicodeDecodeError, ValueError) as exc:
        fail(f'invalid {name}: {exc}')
    if not isinstance(value, dict):
        fail(f'{name} must contain a JSON object')
    return value


def validate_checksums(files):
    sums = json_member(files, 'SHA256SUMS.json')
    if not ({'libvpncore.so', 'libvpncore.h'} <= sums.keys() <= files.keys() - {'SHA256SUMS.json'}):
        fail('SHA256SUMS.json inventory is not a valid subset of archive members')
    for name, expected in sums.items():
        safe_member(name)
        if not HASH.fullmatch(expected) or sha256(files[name]) != expected:
            fail('SHA256SUMS.json mismatch: ' + name)
    return {name: sha256(files[name]) for name in sorted(files)}


def validate_metadata(files, version, abi):
    spec = TARGETS[abi]
    manifest = json_member(files, 'core-manifest.json')
    profile = json_member(files, 'core-profile.json')
    catalog = json_member(files, 'security-patch-catalog.json')
    if (manifest.get('schema') != 1 or manifest.get('version') != version or
            manifest.get('abiVersion') != 1 or manifest.get('target') != spec['target'] or
            not isinstance(manifest.get('buildId'), str) or not re.fullmatch(r'[a-f0-9]{64}', manifest['buildId']) or
            not isinstance(manifest.get('sourceCommit'), str) or not re.fullmatch(r'[a-f0-9]{40}', manifest['sourceCommit']) or
            not isinstance(manifest.get('goVersion'), str) or not re.fullmatch(r'go[0-9]+\.[0-9]+(?:\.[0-9]+)?', manifest['goVersion']) or
            not isinstance(manifest.get('toolchainRelease'), str) or not manifest['toolchainRelease'] or
            not HASH.fullmatch(manifest.get('toolchainSha256', ''))):
        fail('unsupported or invalid core-manifest.json identity')
    if files['core-build-id.txt'].decode('ascii', errors='strict').strip() != manifest['buildId']:
        fail('core-build-id.txt does not match core-manifest.json')
    if not isinstance(profile.get('components'), dict) or not isinstance(profile.get('modules'), dict):
        fail('core-profile.json is missing components or modules')
    if any(not files[name].strip() for name in ('AUTHORS', 'LICENSE', 'THIRD_PARTY_NOTICES.md')):
        fail('release license or attribution member is empty')
    if catalog.get('schema') != 1 or not isinstance(catalog.get('groups'), list) or not catalog['groups']:
        fail('invalid security-patch-catalog.json')
    group_ids = set()
    for group in catalog['groups']:
        if (not isinstance(group, dict) or set(group) != {'id', 'name', 'version', 'sourceModule', 'cves', 'advisories'} or
                not all(isinstance(group.get(key), str) and group[key] for key in ('id', 'name', 'version')) or
                not re.fullmatch(r'[a-z0-9-]+', group['id']) or group['id'] in group_ids or
                not isinstance(group.get('cves'), list) or not isinstance(group.get('advisories'), list) or
                any(not isinstance(item, str) or not re.fullmatch(r'(?:CVE-[0-9]{4}-[0-9]+|TS-[0-9]{4}-[0-9]+|GO-[0-9]+)', item)
                    for item in group['cves'] + group['advisories'])):
            fail('invalid security-patch group')
        group_ids.add(group['id'])
    return manifest, profile, catalog


def ts_string(value):
    # JSON string literals are valid TypeScript string literals and escape all source syntax.
    return json.dumps(value, ensure_ascii=True)


def render_catalog(catalog):
    lines = [
        '// 对应 vpn-cores.lock.json 中的 security-patch-catalog.json，升级核心时同步。',
        '// CVE 对应已采用的上游修复版本，TS 编号保留上游公告类型。',
        'export interface SecurityPatchGroup {', '  id: string;', '  name: string;',
        '  version: string;', '  cves: string[];', '  advisories: string[];', '}', '',
        'export const SECURITY_PATCH_GROUPS: SecurityPatchGroup[] = ['
    ]
    for index, group in enumerate(catalog['groups']):
        lines.extend(['  {', f"    id: {ts_string(group['id'])},", f"    name: {ts_string(group['name'])},",
                      f"    version: {ts_string(group['version'])},",
                      '    cves: [' + ', '.join(ts_string(x) for x in group['cves']) + '],',
                      '    advisories: [' + ', '.join(ts_string(x) for x in group['advisories']) + ']'])
        lines.append('  }' + (',' if index + 1 < len(catalog['groups']) else ''))
    lines.append('];')
    return ('\n'.join(lines) + '\n').encode('utf-8')


def required_text(value, label):
    if not isinstance(value, str) or not re.fullmatch(r'[A-Za-z0-9.+_-]{1,128}', value):
        fail('invalid ' + label)
    return value


def license_versions(profile, manifest):
    modules = profile['modules']
    versions = {
        'libtailscale': required_text(profile.get('libtailscale_commit'), 'libtailscale commit'),
        'tailscale': required_text(profile.get('tailscale_module'), 'Tailscale module version'),
        'wireguard': required_text(profile.get('wireguard_version'), 'wireguard version'),
        'go': required_text(profile.get('go_version'), 'Go version'),
        'gvisor': required_text(modules.get('gvisor.dev/gvisor'), 'gVisor module version'),
        'xnet': required_text(modules.get('golang.org/x/net'), 'x/net module version'),
        'xcrypto': required_text(modules.get('golang.org/x/crypto'), 'x/crypto module version'),
        'xsys': required_text(modules.get('golang.org/x/sys'), 'x/sys module version'),
    }
    if versions['go'] != manifest['goVersion']:
        fail('Go version in profile does not match manifest')
    return versions


def render_licenses(profile, manifest):
    v = license_versions(profile, manifest)
    wireguard_commit = v['wireguard'].rsplit('-', 1)[-1] if '-' in v['wireguard'] else v['wireguard']
    gvisor_commit = v['gvisor'].rsplit('-', 1)[-1] if '-' in v['gvisor'] else v['gvisor']
    if not re.fullmatch(r'[a-f0-9]{7,40}', wireguard_commit) or not re.fullmatch(r'[a-f0-9]{7,40}', gvisor_commit):
        fail('wireguard or gVisor version does not identify a source commit')
    rows = [
        ('libtailscale', 'BSD-3-Clause', f"https://github.com/tailscale/libtailscale/blob/{v['libtailscale']}/LICENSE"),
        ('Tailscale (tailscale.com)', 'BSD-3-Clause', f"https://github.com/tailscale/tailscale/blob/{v['tailscale']}/LICENSE"),
        ('wireguard-go', 'MIT', f"https://github.com/tailscale/wireguard-go/blob/{wireguard_commit}/LICENSE"),
        ('Go 标准库', 'BSD-3-Clause', f"https://github.com/golang/go/blob/{v['go']}/LICENSE"),
        ('gVisor (netstack)', 'Apache-2.0 / BSD-3-Clause', f"https://github.com/google/gvisor/blob/{gvisor_commit}/LICENSE"),
        ('golang.org/x/net', 'BSD-3-Clause', f"https://go.googlesource.com/net/+/refs/tags/{v['xnet']}/LICENSE"),
        ('golang.org/x/crypto', 'BSD-3-Clause', f"https://go.googlesource.com/crypto/+/refs/tags/{v['xcrypto']}/LICENSE"),
        ('golang.org/x/sys', 'BSD-3-Clause', f"https://go.googlesource.com/sys/+/refs/tags/{v['xsys']}/LICENSE"),
    ]
    body = ['// 许可链接固定到 vpn-cores.lock.json 的实际构建版本；依赖升级时同步核对。',
            'const OPEN_SOURCE_COMPONENTS: OpenSourceComponent[] = [']
    for index, (name, license_name, url) in enumerate(rows):
        body.extend(['  {', f'    name: {ts_string(name)}, license: {ts_string(license_name)},',
                     f'    licenseUrl: {ts_string(url)}', '  }' + (',' if index + 1 < len(rows) else '')])
    body.append('];')
    return '\n'.join(body)


def replace_source_block(path, pattern, replacement):
    original = path.read_text(encoding='utf-8')
    updated, count = re.subn(pattern, lambda _: replacement, original, count=1, flags=re.S)
    if count != 1:
        fail('cannot locate expected source block in ' + str(path.relative_to(ROOT)))
    return updated.encode('utf-8')


def atomic_write(path, contents):
    if path.is_symlink() or not path.is_file():
        fail('expected regular source file: ' + str(path.relative_to(ROOT)))
    fd, temp_name = tempfile.mkstemp(prefix='.' + path.name + '.', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as output:
            output.write(contents)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)


def update(version, inputs):
    if not VERSION_PATTERN.fullmatch(version):
        fail('version must be vMAJOR.MINOR.PATCH with an optional -pre.N or -rc.N suffix')
    if set(inputs) != set(TARGETS):
        fail('exactly one archive is required for each target: ' + ', '.join(TARGETS))
    blobs, files_by_abi, sums_by_abi, metadata = {}, {}, {}, {}
    for abi in TARGETS:
        archive_path, expected_hash = inputs[abi]
        blob, files = read_archive(archive_path, expected_hash)
        blobs[abi] = blob
        files_by_abi[abi] = files
        sums_by_abi[abi] = validate_checksums(files)
        metadata[abi] = validate_metadata(files, version, abi)
    primary = 'arm64-v8a'
    manifest, profile, catalog = metadata[primary]
    ignored = {'libvpncore.so', 'core-manifest.json', 'SHA256SUMS.json'}
    shared = {name: data for name, data in files_by_abi[primary].items() if name not in ignored}
    for abi in TARGETS:
        other_manifest, other_profile, other_catalog = metadata[abi]
        for key in ('version', 'sourceCommit', 'buildId', 'abiVersion', 'goVersion',
                    'toolchainRelease', 'toolchainSha256'):
            if other_manifest.get(key) != manifest.get(key):
                fail('target archives disagree on manifest identity: ' + key)
        other_shared = {name: data for name, data in files_by_abi[abi].items() if name not in ignored}
        if other_shared != shared:
            fail('target archives disagree on shared members')
        if other_profile != profile or other_catalog != catalog:
            fail('target archives disagree on core metadata')
    targets = {}
    for abi, spec in TARGETS.items():
        embedded = files_by_abi[abi]['core-manifest.json'].decode('utf-8')
        targets[abi] = {
            'asset': spec['asset'],
            'archiveSha256': sha256(blobs[abi]),
            'core-manifest.json': embedded,
            'files': sums_by_abi[abi],
            'manifest': metadata[abi][0],
        }
    lock = {
        'schema': 2,
        'repository': 'DreamistW/ohos-vpn-cores',
        'version': version,
        'core-profile.json': files_by_abi[primary]['core-profile.json'].decode('utf-8'),
        'upstream.lock': files_by_abi[primary]['upstream.lock'].decode('utf-8'),
        'security-patch-catalog.json': files_by_abi[primary]['security-patch-catalog.json'].decode('utf-8'),
        'targets': targets,
    }
    license_source = LICENSES_PATH.read_text(encoding='utf-8')
    license_block = render_licenses(profile, manifest)
    license_updated, count = re.subn(r'// 许可链接固定到 vpn-cores\.lock\.json.*?\nconst OPEN_SOURCE_COMPONENTS: OpenSourceComponent\[\] = \[.*?\n\];',
                                    lambda _: license_block, license_source, count=1, flags=re.S)
    if count != 1:
        fail('cannot locate expected license display block')
    atomic_write(LOCK_PATH, (json.dumps(lock, ensure_ascii=False, indent=2) + '\n').encode('utf-8'))
    atomic_write(CATALOG_PATH, render_catalog(catalog))
    atomic_write(LICENSES_PATH, license_updated.encode('utf-8'))
    return {'status': 'updated', 'version': version,
            'targets': {abi: {'buildId': targets[abi]['manifest']['buildId'],
                              'archiveSha256': targets[abi]['archiveSha256']} for abi in targets},
            'files': {abi: len(sums_by_abi[abi]) for abi in TARGETS},
            'securityPatchGroups': len(catalog['groups'])}


def main():
    parser = argparse.ArgumentParser(description='Update locked VPN core metadata from verified release archives')
    parser.add_argument('version')
    parser.add_argument('--archive', action='append', nargs=3, metavar=('ABI', 'FILE', 'SHA256'),
                        required=True, help='repeat for arm64-v8a and x86_64')
    args = parser.parse_args()
    inputs = {}
    for abi, path, expected_hash in args.archive:
        if abi not in TARGETS or abi in inputs:
            fail('unexpected or duplicate target ABI: ' + abi)
        inputs[abi] = (path, expected_hash)
    print(json.dumps(update(args.version, inputs), sort_keys=True))


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, ValueError, KeyError, tarfile.TarError) as error:
        print(f'update-core: {error}', file=sys.stderr)
        raise SystemExit(1)
