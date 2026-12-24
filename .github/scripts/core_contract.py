"""Shared core lock version and ABI contract for the OpenHarmony release scripts."""

import re

TARGETS = {
    'arm64-v8a': {
        'target': 'openharmony/arm64',
        'asset': 'ohos-vpn-cores-arm64-v8a.tar.gz',
        'elf_machine': 183,
        'elf_label': 'AArch64',
    },
    'x86_64': {
        'target': 'openharmony/amd64',
        'asset': 'ohos-vpn-cores-x86_64.tar.gz',
        'elf_machine': 62,
        'elf_label': 'X86-64',
    },
}
ABIS = tuple(TARGETS)
VERSION_PATTERN = re.compile(r'^v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-(?:pre|rc)\.[1-9][0-9]*)?$')
CORE_VERSION_PATTERN = re.compile(r'^(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-(?:pre|rc)\.[1-9][0-9]*)?$')


def version_key(value):
    """Order stable releases after matching pre-release revisions."""
    text = value[1:] if value.startswith('v') else value
    match = re.fullmatch(r'(\d+)\.(\d+)\.(\d+)(?:-(pre|rc)\.(\d+))?', text)
    if not match:
        raise ValueError('invalid core version: ' + value)
    base = tuple(map(int, match.group(1, 2, 3)))
    if not match[4]:
        return base, 1, 0, 0
    kind = 0 if match[4] == 'pre' else 1
    return base, 0, kind, int(match[5])
