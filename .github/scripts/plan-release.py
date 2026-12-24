"""Select a release channel before downloading the SDK. No repository writes."""
import json
import os
from pathlib import Path
import re
import subprocess
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from core_contract import TARGETS, VERSION_PATTERN, version_key

UPSTREAM = "DreamistW/ohos-vpn-cores"
APP_TAG = re.compile(r'^oh-v(?P<app>\d+\.\d+\.\d+)(?:-core\.(?P<core>\d+\.\d+\.\d+(?:-(?:pre|rc)\.\d+)?))?$')


def api(path, missing_ok=False):
    request = Request("https://api.github.com/repos/" + path,
                      headers={"Accept": "application/vnd.github+json"})
    if os.getenv("GH_TOKEN"):
        request.add_header("Authorization", "Bearer " + os.environ["GH_TOKEN"])
    try:
        with urlopen(request, timeout=30) as response:
            return json.load(response)
    except HTTPError as exc:
        if missing_ok and exc.code == 404:
            return None
        raise


def load_lock():
    lock = json.loads(Path("vpn-cores.lock.json").read_text(encoding="utf-8"))
    if (lock.get("schema") != 2 or lock.get("repository") != UPSTREAM or
            not isinstance(lock.get("version"), str) or not VERSION_PATTERN.fullmatch(lock["version"])):
        raise ValueError("Invalid vpn-cores.lock.json")
    targets = lock.get("targets")
    if not isinstance(targets, dict) or set(targets) != set(TARGETS):
        raise ValueError("Invalid target inventory in vpn-cores.lock.json")
    for abi, spec in TARGETS.items():
        target = targets[abi]
        if (not isinstance(target, dict) or target.get("asset") != spec["asset"] or
                not re.fullmatch(r"[a-f0-9]{64}", target.get("archiveSha256", "")) or
                target.get("manifest", {}).get("target") != spec["target"] or
                target.get("manifest", {}).get("version") != lock["version"]):
            raise ValueError("Invalid locked target: " + abi)
    return lock


def plan():
    env = os.environ
    app = json.loads(Path("AppScope/app.json5").read_text(encoding="utf-8"))["app"]
    version = app["versionName"]
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError("Expected a stable app versionName")
    tag = "oh-v" + version
    ref = env["GITHUB_REF"]
    if ref.startswith("refs/tags/"):
        name = ref.removeprefix("refs/tags/")
        match = APP_TAG.fullmatch(name)
        if not match or match["app"] != version or env["GITHUB_EVENT_NAME"] != "push":
            raise ValueError("Only push a tag matching versionName or its core preview: " + tag)
        subprocess.run(["git", "merge-base", "--is-ancestor", "HEAD", "origin/openharmony"], check=True)
        lock = load_lock()
        if match["core"]:
            if "v" + match["core"] != lock["version"]:
                raise ValueError("Preview tag core version does not match vpn-cores.lock.json")
            targets = lock["targets"]
            return dict(channel="preview-tag", tag=name, core=lock["version"], previous="",
                        digest_arm64=targets["arm64-v8a"]["archiveSha256"],
                        digest_x86_64=targets["x86_64"]["archiveSha256"])
        if "-" in lock["version"]:
            raise ValueError("Stable release requires a stable core pin")
        if not Path(f".github/release-notes/{version}.md").read_text(encoding="utf-8").strip():
            raise ValueError("Missing release notes")
        return dict(channel="stable", tag=name)
    if ref != "refs/heads/openharmony":
        raise ValueError("Run from openharmony")
    if env["GITHUB_EVENT_NAME"] == "push" or env.get("MODE") == "build":
        return dict(channel="build", tag=tag)

    lock = load_lock()
    previous = lock["version"]
    best = None
    for release in api(UPSTREAM + "/releases?per_page=50"):
        if release.get("draft"):
            continue
        core = release.get("tag_name", "")
        if not VERSION_PATTERN.fullmatch(core) or version_key(core) <= version_key(previous):
            continue
        assets = {asset["name"]: asset for asset in release.get("assets", [])}
        digests = {}
        for abi, spec in TARGETS.items():
            asset = assets.get(spec["asset"])
            if not asset or not re.fullmatch(r"sha256:[0-9a-f]{64}", asset.get("digest", "")):
                break
            digests[abi] = asset["digest"][7:]
        else:
            candidate = (version_key(core), release, digests)
            if best is None or candidate[0] > best[0]:
                best = candidate
    if best is None:
        return dict(channel="skip")
    _, release, digests = best
    core = release["tag_name"]
    preview_tag = tag + "-core." + core[1:]
    if api(env["GITHUB_REPOSITORY"] + "/releases/tags/" + preview_tag, missing_ok=True):
        return dict(channel="skip")
    return dict(channel="preview", tag=preview_tag, core=core, previous=previous,
                digest_arm64=digests["arm64-v8a"], digest_x86_64=digests["x86_64"])


if __name__ == "__main__":
    result = plan()
    print(result)
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        for key, value in result.items():
            print(f"{key}={value}", file=output)
