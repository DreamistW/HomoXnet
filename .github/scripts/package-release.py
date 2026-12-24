#!/usr/bin/env python3
"""Validate one locked, release-mode unsigned HAP ABI and create its two release assets."""

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile

from core_contract import TARGETS, VERSION_PATTERN


PROJECT = Path(__file__).resolve().parents[2]
HAP_ROOT = PROJECT / 'entry' / 'build'
BUNDLE = 'com.dreamist.homoxnet_oh'
TAG_PATTERN = re.compile(r'^oh-v(?P<app>\d+\.\d+\.\d+)(?:-core\.(?P<core>\d+\.\d+\.\d+(?:-(?:pre|rc)\.\d+)?))?$')
VERSION_PATTERN_APP = re.compile(r'"versionName"\s*:\s*"([0-9]+\.[0-9]+\.[0-9]+)"')


def fail(message):
    raise RuntimeError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_json(path):
    try:
        return json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError) as error:
        fail(f'cannot read JSON {path}: {error}')


def configured_version():
    source = (PROJECT / 'AppScope' / 'app.json5').read_text(encoding='utf-8')
    match = VERSION_PATTERN_APP.search(source)
    if not match:
        fail('AppScope/app.json5 has no supported versionName')
    return match.group(1)


def core_lock(abi):
    lock = read_json(PROJECT / 'vpn-cores.lock.json')
    if (lock.get('schema') != 2 or lock.get('repository') != 'DreamistW/ohos-vpn-cores' or
            not isinstance(lock.get('version'), str) or not VERSION_PATTERN.fullmatch(lock['version'])):
        fail('unsupported vpn-cores.lock.json identity')
    targets = lock.get('targets')
    if not isinstance(targets, dict) or set(targets) != set(TARGETS):
        fail('incomplete vpn-cores.lock.json target inventory')
    for name_abi, spec in TARGETS.items():
        target = targets[name_abi]
        manifest = target.get('manifest') if isinstance(target, dict) else None
        files = target.get('files') if isinstance(target, dict) else None
        if (not isinstance(manifest, dict) or not isinstance(files, dict) or
                target.get('asset') != spec['asset'] or
                not re.fullmatch(r'[0-9a-f]{64}', target.get('archiveSha256', '')) or
                manifest.get('schema') != 1 or manifest.get('abiVersion') != 1 or
                manifest.get('target') != spec['target'] or manifest.get('version') != lock['version']):
            fail('unsupported locked target: ' + name_abi)
        for name, checksum in files.items():
            if (not isinstance(name, str) or not isinstance(checksum, str) or
                    not re.fullmatch(r'[0-9a-f]{64}', checksum)):
                fail('invalid member entry in vpn-cores.lock.json: ' + name_abi)
        embedded = target.get('core-manifest.json')
        if not isinstance(embedded, str):
            fail('vpn-cores.lock.json has no embedded core-manifest.json: ' + name_abi)
        if digest(embedded.encode('utf-8')) != files.get('core-manifest.json'):
            fail('embedded core-manifest.json does not match vpn-cores.lock.json checksum')
        try:
            if json.loads(embedded) != manifest:
                fail('vpn-cores.lock.json manifest does not match its core-manifest.json')
        except ValueError as error:
            fail(f'invalid embedded core-manifest.json: {error}')
    return lock, targets[abi]


def candidates():
    return sorted(path for path in HAP_ROOT.rglob('*.hap')
                  if path.is_file() and 'unsigned' in path.name.lower()) if HAP_ROOT.exists() else []


def has_signature_block(path, archive):
    # OpenHarmony signing inserts a block between the last ZIP member and its central directory.
    last = max(archive.infolist(), key=lambda entry: entry.header_offset)
    with path.open('rb') as stream:
        stream.seek(last.header_offset)
        header = stream.read(30)
        if len(header) != 30 or header[:4] != b'PK\x03\x04':
            fail('invalid final ZIP member header')
        name_size, extra_size = struct.unpack_from('<HH', header, 26)
        end = last.header_offset + 30 + name_size + extra_size + last.compress_size
        if last.flag_bits & 8:
            stream.seek(end)
            descriptor = stream.read(4)
            if descriptor == b'PK\x07\x08':
                end += 4
            end += 20 if max(last.file_size, last.compress_size) >= 2**32 else 12
    return end != archive.start_dir


def safe_archive_names(archive):
    names = set()
    for entry in archive.infolist():
        name = entry.filename
        path = PurePosixPath(name)
        if path.is_absolute() or any(part in ('', '.', '..') for part in name.rstrip('/').split('/')):
            fail('unsafe HAP member path')
        if name in names:
            fail('duplicate HAP member: ' + name)
        names.add(name)
    return names


def verify_elf(blob, abi, label='Native library'):
    spec = TARGETS[abi]
    if len(blob) < 20 or blob[:4] != b'\x7fELF' or blob[4] != 2 or blob[5] != 1:
        fail(f'{label} is not a 64-bit little-endian ELF file')
    if struct.unpack_from('<H', blob, 18)[0] != spec['elf_machine']:
        fail(f'{label} is not a {spec["elf_label"]} binary')


def find_strip_tool():
    names = ('llvm-strip', 'llvm-strip.exe')
    roots = []
    for variable in ('OHOS_BASE_SDK_HOME', 'OHOS_SDK_HOME'):
        value = os.environ.get(variable)
        if value:
            base = Path(value)
            roots.extend((base / '23' / 'native' / 'llvm' / 'bin', base / 'native' / 'llvm' / 'bin'))
    for directory in roots:
        for name in names:
            candidate = directory / name
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
    found = shutil.which('llvm-strip')
    if found:
        return found
    fail('cannot locate llvm-strip from the OpenHarmony SDK for HAP core verification')


def verify_external_core(target, abi):
    installed = PROJECT / 'entry' / 'libs' / abi / 'libvpncore.so'
    try:
        info = installed.lstat()
        if not stat.S_ISREG(info.st_mode):
            fail('installed core is not a regular file')
        contents = installed.read_bytes()
    except OSError as error:
        fail(f'cannot read installed core: {error}')
    if digest(contents) != target['files'].get('libvpncore.so'):
        fail(f'installed {abi} core does not match vpn-cores.lock.json; run scripts/install-core.py --abi {abi}')


def verify_packaged_core(binary, target, abi):
    verify_elf(binary, abi)
    verify_external_core(target, abi)
    installed = PROJECT / 'entry' / 'libs' / abi / 'libvpncore.so'
    strip = find_strip_tool()
    with tempfile.TemporaryDirectory(prefix='package-release-') as temporary:
        stripped = Path(temporary) / 'libvpncore.so'
        # Mirror hvigor's DoNativeStrip invocation so the comparison is deterministic.
        result = subprocess.run([strip, '--keep-section=.permission',
                                 '-o' + str(stripped), str(installed)],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if result.returncode != 0 or not stripped.is_file():
            fail('failed to strip the installed core for HAP verification')
        if digest(stripped.read_bytes()) != digest(binary):
            fail('HAP core binary is not the stripped locked core')


def validate_hap(path, lock, target, abi, app_version, expected_core):
    try:
        with zipfile.ZipFile(path) as archive:
            if archive.testzip() is not None:
                fail('HAP ZIP integrity check failed')
            names = safe_archive_names(archive)
            if 'module.json' not in names:
                fail('HAP has no module.json')
            module = json.loads(archive.read('module.json'))
            app = module.get('app', {})
            if app.get('debug') is not False:
                fail('HAP is not a release build (app.debug must be false)')
            if app.get('bundleName') != BUNDLE:
                fail('HAP bundleName does not match HomoXnet')
            if app.get('versionName') != app_version:
                fail('HAP versionName does not match AppScope/app.json5')
            if expected_core and lock['version'] != 'v' + expected_core:
                fail('release tag core version does not match vpn-cores.lock.json')

            required_libs = {f'libs/{abi}/libentry.so', f'libs/{abi}/libvpncore.so'}
            packaged_libs = {name for name in names if name.startswith('libs/')}
            if not required_libs <= packaged_libs or any(not name.startswith(f'libs/{abi}/') for name in packaged_libs):
                fail(f'HAP native libraries do not match ABI {abi}: {sorted(packaged_libs)}')
            for name in sorted(packaged_libs):
                if name.endswith('.so'):
                    verify_elf(archive.read(name), abi, name)
            verify_packaged_core(archive.read(f'libs/{abi}/libvpncore.so'), target, abi)

            licensed = [name for name in target['files']
                        if name in {'LICENSE', 'AUTHORS', 'THIRD_PARTY_NOTICES.md'} or
                        name.startswith('third_party_licenses/')]
            if not licensed:
                fail('vpn-cores.lock.json contains no license inventory')
            for member in licensed:
                packaged = 'resources/rawfile/licenses/' + member
                if packaged not in names:
                    fail('HAP omitted locked license file: ' + member)
                if digest(archive.read(packaged)) != target['files'][member]:
                    fail('HAP license file differs from lock: ' + member)

            if has_signature_block(path, archive):
                fail('HAP contains an OpenHarmony signing block')
            if any(name.upper().startswith('META-INF/') and
                   any(token in name.upper() for token in ('CERT', 'SIGNATURE', 'PROFILE'))
                   for name in names):
                fail('HAP contains signing metadata')
            return app['versionName']
    except (OSError, KeyError, ValueError, zipfile.BadZipFile) as error:
        fail(f'invalid release HAP {path}: {error}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--tag', required=True)
    parser.add_argument('--abi', required=True, choices=tuple(TARGETS))
    args = parser.parse_args()

    tag = TAG_PATTERN.fullmatch(args.tag)
    if not tag:
        fail('tag must be oh-v<major.minor.patch> or oh-v<major.minor.patch>-core.<major.minor.patch>[-pre.N|-rc.N]')
    version = configured_version()
    if tag.group('app') != version:
        fail('tag application version does not match AppScope/app.json5')

    lock, target = core_lock(args.abi)
    available = candidates()
    if len(available) != 1:
        fail(f'expected exactly one unsigned HAP under entry/build, found {len(available)}')
    validate_hap(available[0], lock, target, args.abi, version, tag.group('core'))

    try:
        commit = subprocess.check_output(
            ['git', 'rev-parse', '--short=7', 'HEAD'], cwd=PROJECT, text=True,
            stderr=subprocess.PIPE).strip()
    except (OSError, subprocess.CalledProcessError) as error:
        fail(f'cannot determine source commit: {error}')
    if not re.fullmatch(r'[0-9a-f]{7}', commit):
        fail('git returned an invalid short commit ID')

    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    if any(output.iterdir()):
        fail('output directory must be empty so it contains only the two release assets')
    filename = f'HomoXnet-OpenHarmony-{args.tag.removeprefix("oh-v")}-{commit}-{args.abi}-release-unsigned.hap'
    hap_target = output / filename
    checksum_target = output / (filename + '.sha256')
    contents = available[0].read_bytes()
    checksum = digest(contents)

    with tempfile.TemporaryDirectory(prefix='.package-release-', dir=output) as temporary:
        stage = Path(temporary)
        (stage / filename).write_bytes(contents)
        (stage / (filename + '.sha256')).write_text(
            f'{checksum}  {filename}\n', encoding='ascii')
        shutil.move(str(stage / filename), hap_target)
        shutil.move(str(stage / (filename + '.sha256')), checksum_target)
    print(f'packaged {filename} ({checksum})')


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError) as error:
        print(f'package-release: {error}', file=sys.stderr)
        raise SystemExit(1)
