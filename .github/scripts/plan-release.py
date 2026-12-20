"""Select a release channel before downloading the SDK. No repository writes."""
import json
import os
from pathlib import Path
import re
import subprocess
from urllib.error import HTTPError
from urllib.request import Request, urlopen

UPSTREAM = "DreamistW/ohos-vpn-cores"
ASSET = "ohos-vpn-cores-arm64-v8a.tar.gz"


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


def semver(value):
    if not re.fullmatch(r"v(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", value):
        raise ValueError("Expected a stable vMAJOR.MINOR.PATCH")
    return tuple(map(int, value[1:].split(".")))


def plan():
    env = os.environ
    app = json.loads(Path("AppScope/app.json5").read_text(encoding="utf-8"))["app"]
    version = app["versionName"]
    semver("v" + version)
    tag = "oh-v" + version
    ref = env["GITHUB_REF"]
    if ref.startswith("refs/tags/"):
        if ref != "refs/tags/" + tag or env["GITHUB_EVENT_NAME"] != "push":
            raise ValueError("Only push the tag matching versionName: " + tag)
        subprocess.run(["git", "merge-base", "--is-ancestor", "HEAD", "origin/openharmony"], check=True)
        if not Path(f".github/release-notes/{version}.md").read_text(encoding="utf-8").strip():
            raise ValueError("Missing release notes")
        return dict(channel="stable", tag=tag)
    if ref != "refs/heads/openharmony":
        raise ValueError("Run from openharmony")
    if env["GITHUB_EVENT_NAME"] == "push" or env.get("MODE") == "build":
        return dict(channel="build", tag=tag)

    lock = json.loads(Path("vpn-cores.lock.json").read_text(encoding="utf-8"))
    previous = lock["manifest"]["version"]
    release = api(UPSTREAM + "/releases/latest")
    core = release["tag_name"]
    if release["draft"] or release["prerelease"] or semver(core) <= semver(previous):
        return dict(channel="skip")
    tag += "-core." + core[1:]
    if api(env["GITHUB_REPOSITORY"] + "/releases/tags/" + tag, missing_ok=True):
        return dict(channel="skip")
    asset, = [a for a in release["assets"] if a["name"] == ASSET]
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", asset["digest"]):
        raise ValueError("Missing GitHub asset digest")
    return dict(channel="preview", tag=tag, core=core, previous=previous,
                digest=asset["digest"][7:])


if __name__ == "__main__":
    result = plan()
    print(result)
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        for key, value in result.items():
            print(f"{key}={value}", file=output)
