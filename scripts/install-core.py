#!/usr/bin/env python3
"""Install one locked OpenHarmony VPN core ABI and its bundled notices."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import sys
import tarfile
import tempfile
from urllib.request import Request, urlopen


APP = Path(__file__).resolve().parents[1]
LOCK_PATH = APP / 'vpn-cores.lock.json'
MAX_ARCHIVE_SIZE = 192 << 20
LICENSE_ROOTS = {'LICENSE', 'AUTHORS', 'THIRD_PARTY_NOTICES.md'}
TARGETS = {
    'arm64-v8a': {'target': 'openharmony/arm64', 'asset': 'ohos-vpn-cores-arm64-v8a.tar.gz'},
    'x86_64': {'target': 'openharmony/amd64', 'asset': 'ohos-vpn-cores-x86_64.tar.gz'},
}
VERSION_PATTERN = re.compile(r'^v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-(?:pre|rc)\.[1-9][0-9]*)?$')


def fail(message):
    raise RuntimeError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def is_hash(value):
    return isinstance(value, str) and len(value) == 64 and all(c in '0123456789abcdef' for c in value)


def safe_member(name):
    if not isinstance(name, str) or not name or '\\' in name or '\x00' in name:
        fail('unsafe archive member path')
    normalized = name[:-1] if name.endswith('/') else name
    path = PurePosixPath(normalized)
    if not normalized or path.is_absolute() or any(part in ('', '.', '..') for part in normalized.split('/')):
        fail('unsafe archive member path: ' + name)
    return path


def load_lock():
    lock = json.loads(LOCK_PATH.read_text(encoding='utf-8'))
    if (lock.get('schema') != 2 or lock.get('repository') != 'DreamistW/ohos-vpn-cores' or
            not isinstance(lock.get('version'), str) or not VERSION_PATTERN.fullmatch(lock['version'])):
        fail('invalid or unsupported vpn-cores.lock.json')
    targets = lock.get('targets')
    if not isinstance(targets, dict) or set(targets) != set(TARGETS):
        fail('incomplete locked target inventory')
    for abi, spec in TARGETS.items():
        target = targets[abi]
        manifest = target.get('manifest', {}) if isinstance(target, dict) else {}
        files = target.get('files') if isinstance(target, dict) else None
        if (not isinstance(target, dict) or target.get('asset') != spec['asset'] or
                not is_hash(target.get('archiveSha256')) or
                not isinstance(manifest, dict) or manifest.get('version') != lock['version'] or
                manifest.get('schema') != 1 or manifest.get('abiVersion') != 1 or
                manifest.get('target') != spec['target'] or not is_hash(manifest.get('buildId'))):
            fail('invalid locked target: ' + abi)
        if not isinstance(files, dict) or not {'libvpncore.so', 'libvpncore.h', 'core-manifest.json'} <= files.keys():
            fail('incomplete locked archive member list: ' + abi)
        for name, expected in files.items():
            safe_member(name)
            if not is_hash(expected):
                fail('invalid locked member hash: ' + name)
        embedded = target.get('core-manifest.json')
        if (not isinstance(embedded, str) or digest(embedded.encode('utf-8')) != files['core-manifest.json'] or
                json.loads(embedded) != manifest):
            fail('embedded core-manifest.json mismatch: ' + abi)
    return lock


def archive_bytes(lock, abi, path):
    target = lock['targets'][abi]
    if path is not None:
        source = Path(path).expanduser().resolve(strict=True)
        if not source.is_file() or source.stat().st_size > MAX_ARCHIVE_SIZE:
            fail('local archive is not a regular file or exceeds size limit')
        return source.read_bytes()
    url = f"https://github.com/{lock['repository']}/releases/download/{lock['version']}/{target['asset']}"
    request = Request(url, headers={'User-Agent': 'HomoXnet-core-installer/1'})
    with urlopen(request, timeout=60) as response:
        data = response.read(MAX_ARCHIVE_SIZE + 1)
    if len(data) > MAX_ARCHIVE_SIZE:
        fail('release archive exceeds size limit')
    return data


def unpack_and_verify(blob, target):
    if len(blob) > MAX_ARCHIVE_SIZE or digest(blob) != target['archiveSha256']:
        fail('archive SHA-256 mismatch')
    expected = target['files']
    files = {}
    fd, temp_name = tempfile.mkstemp(suffix='.tar.gz')
    try:
        with os.fdopen(fd, 'wb') as temp:
            temp.write(blob)
        try:
            with tarfile.open(temp_name, mode='r:gz') as archive:
                for member in archive.getmembers():
                    safe_member(member.name)
                    if member.isdir():
                        continue
                    if not member.isfile() or member.name in files:
                        fail('archive contains a non-file or duplicate member: ' + member.name)
                    if member.size < 0 or member.size > MAX_ARCHIVE_SIZE:
                        fail('invalid archive member size: ' + member.name)
                    stream = archive.extractfile(member)
                    if stream is None:
                        fail('cannot read archive member: ' + member.name)
                    contents = stream.read(MAX_ARCHIVE_SIZE + 1)
                    if len(contents) != member.size or len(contents) > MAX_ARCHIVE_SIZE:
                        fail('invalid archive member length: ' + member.name)
                    files[member.name] = contents
        except (tarfile.TarError, OSError) as exc:
            fail(f'invalid release archive: {exc}')
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)
    if files.keys() != expected.keys():
        missing = sorted(expected.keys() - files.keys())
        extra = sorted(files.keys() - expected.keys())
        fail(f'archive member inventory mismatch (missing={missing}, extra={extra})')
    for name, contents in files.items():
        if digest(contents) != expected[name]:
            fail('archive member SHA-256 mismatch: ' + name)
    try:
        manifest = json.loads(files['core-manifest.json'])
    except (KeyError, ValueError) as exc:
        fail(f'invalid core manifest: {exc}')
    if manifest != target['manifest']:
        fail('release manifest does not match locked identity')
    return files


def license_members(target):
    return sorted(name for name in target['files']
                  if name in LICENSE_ROOTS or name.startswith('third_party_licenses/'))


def ensure_directory(path):
    relative = path.relative_to(APP)
    current = APP
    for part in relative.parts:
        current = current / part
        if current.is_symlink():
            fail('refusing to write through symlink: ' + str(current))
        if current.exists():
            if not current.is_dir():
                fail('expected a directory: ' + str(current))
        else:
            current.mkdir()


def checked_destination(path):
    if path.is_symlink():
        fail('refusing to replace symlink: ' + str(path))
    ensure_directory(path.parent)


def atomic_write(path, contents):
    checked_destination(path)
    fd, temp_name = tempfile.mkstemp(prefix='.' + path.name + '.', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(contents)
            out.flush()
            os.fsync(out.fileno())
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)


def protect_existing_core(abi, target):
    path = APP / 'entry/libs' / abi / 'libvpncore.so'
    if not path.exists() and not path.is_symlink():
        return None
    if path.is_symlink() or not path.is_file():
        fail('existing core is not a regular file; refusing to replace it')
    old = path.read_bytes()
    old_hash = digest(old)
    if old_hash == target['files']['libvpncore.so']:
        return None
    backup_dir = APP / 'artifacts/private/core-install-backups'
    ensure_directory(backup_dir)
    backup = backup_dir / f'libvpncore.so.{abi}.{old_hash}.bak'
    if backup.exists():
        if backup.is_symlink() or digest(backup.read_bytes()) != old_hash:
            fail('existing private backup does not match its name: ' + str(backup))
    else:
        atomic_write(backup, old)
    return backup


def install(files, target, abi):
    lib = APP / 'entry/libs' / abi / 'libvpncore.so'
    header = APP / 'entry/src/main/cpp/include/libvpncore.h'
    licenses = APP / 'entry/src/main/resources/rawfile/licenses'
    protect_existing_core(abi, target)
    atomic_write(lib, files['libvpncore.so'])
    atomic_write(header, files['libvpncore.h'])
    for name in license_members(target):
        relative = PurePosixPath(name)
        target_path = licenses.joinpath(*relative.parts)
        if licenses.exists() and licenses.is_symlink():
            fail('license directory must not be a symlink')
        atomic_write(target_path, files[name])


def main():
    parser = argparse.ArgumentParser(description='Install one locked VPN core ABI and legal notices')
    parser.add_argument('--abi', choices=tuple(TARGETS), default='arm64-v8a')
    parser.add_argument('--archive', help='use this local release tar.gz instead of downloading the pinned GitHub release')
    args = parser.parse_args()
    lock = load_lock()
    target = lock['targets'][args.abi]
    blob = archive_bytes(lock, args.abi, args.archive)
    files = unpack_and_verify(blob, target)
    install(files, target, args.abi)
    print(json.dumps({'status': 'installed', 'version': lock['version'], 'abi': args.abi,
                      'target': target['manifest']['target'], 'buildId': target['manifest']['buildId'],
                      'asset': target['asset'], 'licenseFiles': len(license_members(target)),
                      'libvpncore.so': target['files']['libvpncore.so'],
                      'libvpncore.h': target['files']['libvpncore.h']}, sort_keys=True))


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, ValueError, KeyError) as error:
        print(f'install-core: {error}', file=sys.stderr)
        raise SystemExit(1)
