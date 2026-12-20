#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  printf 'Usage: bash .github/scripts/install-openharmony.sh <cache-directory>\n' >&2
  exit 2
fi

root="$(mkdir -p -- "$1" && cd -- "$1" && pwd)"
clt="$root/command-line-tools"
sdk="$root/sdk"
stamp="$root/.openharmony-api23-ready"
clt_url='https://repo.huaweicloud.com/harmonyos/ohpm/5.1.0/commandline-tools-linux-x64-5.1.0.840.zip'
clt_sha='1dcefa4741dc289277560b2802040e0c45b433898d8db453d711d5376e0478f1'
sdk_url='https://repo.huaweicloud.com/openharmony/os/6.1-LTS/ohos-sdk-windows_linux-public.tar.gz'
sdk_sha='e5a47f04e466b6072225ce9c04bad8b2b98d5222b0a1672bb98ca22984b304dc'
components=(ets js native toolchains previewer)

cache_is_valid() {
  [[ -f "$stamp" && -x "$clt/bin/hvigorw" && -x "$clt/bin/ohpm" ]] || return 1
  local component metadata
  for component in "${components[@]}"; do
    metadata="$sdk/23/$component/oh-uni-package.json"
    [[ -f "$metadata" ]] || return 1
    python3 - "$metadata" <<'PY' >/dev/null || return 1
import json, pathlib, sys
try:
    if str(json.loads(pathlib.Path(sys.argv[1]).read_text(encoding='utf-8')).get('apiVersion')) != '23':
        raise SystemExit(1)
except (OSError, ValueError):
    raise SystemExit(1)
PY
  done
}

if ! cache_is_valid; then
  work="$(mktemp -d "$root/.install.XXXXXXXX")"
  trap 'rm -rf -- "$work"' EXIT
  stage="$work/stage"
  mkdir -p -- "$stage"

  curl --fail --location --retry 4 --retry-delay 5 --connect-timeout 30 \
    --output "$work/clt.zip" "$clt_url"
  printf '%s  %s\n' "$clt_sha" "$work/clt.zip" | sha256sum --check --strict
  unzip -q "$work/clt.zip" \
    'command-line-tools/bin/*' 'command-line-tools/hvigor/*' \
    'command-line-tools/ohpm/*' 'command-line-tools/tool/node/*' \
    -d "$stage"

  curl --fail --location --retry 4 --retry-delay 5 --connect-timeout 30 \
    --output "$work/sdk.tar.gz" "$sdk_url"
  printf '%s  %s\n' "$sdk_sha" "$work/sdk.tar.gz" | sha256sum --check --strict
  mkdir -p -- "$stage/sdk/23"
  python3 - "$work/sdk.tar.gz" "$stage/sdk/23" "$work" <<'PY'
import pathlib, shutil, subprocess, sys, tarfile

archive_path, destination, scratch = map(pathlib.Path, sys.argv[1:])
expected = {'ets', 'js', 'native', 'toolchains', 'previewer'}
found = set()
with tarfile.open(archive_path, 'r:gz') as archive:
    for item in archive:
        leaf = pathlib.PurePosixPath(item.name).name
        component, marker, _ = leaf.partition('-linux-')
        if not marker or not leaf.endswith('.zip') or component not in expected:
            continue
        if not item.isfile() or component in found:
            raise SystemExit('Invalid or duplicate Linux SDK component: ' + component)
        package = scratch / (component + '.zip')
        stream = archive.extractfile(item)
        if stream is None:
            raise SystemExit('Cannot read SDK component: ' + component)
        with stream, package.open('wb') as output:
            shutil.copyfileobj(stream, output)
        subprocess.run(['unzip', '-q', str(package), '-d', str(destination)], check=True)
        package.unlink()
        found.add(component)
missing = expected - found
if missing:
    raise SystemExit('SDK archive omitted components: ' + ', '.join(sorted(missing)))
PY

  for component in "${components[@]}"; do
    python3 - "$stage/sdk/23/$component/oh-uni-package.json" <<'PY'
import json, pathlib, sys
metadata = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding='utf-8'))
if str(metadata.get('apiVersion')) != '23':
    raise SystemExit('Expected OpenHarmony API 23 component: ' + sys.argv[1])
PY
  done
  [[ -x "$stage/command-line-tools/bin/hvigorw" ]]
  [[ -x "$stage/command-line-tools/bin/ohpm" ]]

  # Replace only the cache products owned by this installer after validation.
  rm -rf -- "$clt" "$sdk"
  mv -- "$stage/command-line-tools" "$clt"
  mv -- "$stage/sdk" "$sdk"
  : > "$stamp"
  rm -- "$work/clt.zip" "$work/sdk.tar.gz"
  rm -rf -- "$work"
  trap - EXIT
fi

export OHOS_CLT_HOME="$clt"
export OHOS_BASE_SDK_HOME="$sdk"
export OHOS_SDK_HOME="$sdk"
if [[ -n "${GITHUB_ENV:-}" ]]; then
  printf 'OHOS_CLT_HOME=%s\nOHOS_BASE_SDK_HOME=%s\nOHOS_SDK_HOME=%s\n' \
    "$OHOS_CLT_HOME" "$OHOS_BASE_SDK_HOME" "$OHOS_SDK_HOME" >> "$GITHUB_ENV"
fi
if [[ -n "${GITHUB_PATH:-}" ]]; then
  printf '%s\n%s\n' "$clt/bin" "$clt/tool/node/bin" >> "$GITHUB_PATH"
fi
printf 'OHOS_CLT_HOME=%s\nOHOS_BASE_SDK_HOME=%s\nOHOS_SDK_HOME=%s\n' \
  "$OHOS_CLT_HOME" "$OHOS_BASE_SDK_HOME" "$OHOS_SDK_HOME"
