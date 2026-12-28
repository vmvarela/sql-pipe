#!/usr/bin/env python3
"""Check stable direct dependency releases; apply only to the local checkout."""
import argparse
import hashlib
import json
import os
import re
import subprocess
import tempfile
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlparse
from urllib.request import Request, urlopen

VERSION = r"v?\d+\.\d+\.\d+"
BLOCK = re.compile(
    r'(?m)^        \.(?P<name>\w+) = \.\{\n'
    r'(?:            //[^\n]*\n)*            \.url = "(?P<url>[^"]+)",\n'
    r'            \.hash = "(?P<hash>[^"]+)",\n        \},'
)
GITHUB = re.compile(
    r"https://github\.com/(?P<repo>[\w.-]+/[\w.-]+)/"
    rf"(?:(?:archive/refs/tags/(?P<tag>{VERSION})\.tar\.gz)|"
    rf"(?:releases/download/(?P<release>{VERSION})/(?P<asset>[\w.+-]+)))"
)
GIT = re.compile(rf"git\+https://github\.com/(?P<repo>[\w.-]+/[\w.-]+?)(?:\.git)?#(?P<tag>{VERSION})")
SQLITE = re.compile(r"https://www\.sqlite\.org/\d{4}/sqlite-amalgamation-(\d{7})\.zip")


def version(tag):
    return tuple(map(int, tag.removeprefix("v").split(".")))


def read(url, limit=64 * 1024 * 1024):
    request = Request(url, headers={"User-Agent": "sql-pipe-deps"})
    token = os.environ.get("GH_TOKEN")
    endpoint = urlparse(url)
    if token and endpoint.scheme == "https" and endpoint.netloc == "api.github.com":
        request.add_unredirected_header("Authorization", f"Bearer {token}")
    with urlopen(request, timeout=60) as response:
        if urlparse(response.url).scheme != "https":
            raise ValueError(f"non-HTTPS response: {url}")
        data = response.read(limit + 1)
    if len(data) > limit:
        raise ValueError(f"response too large: {url}")
    return data


def github_release(repo):
    api = f"https://api.github.com/repos/{repo}"
    try:
        release = json.loads(read(f"{api}/releases/latest"))
    except HTTPError as error:
        if error.code != 404:
            raise
        tags = []
        for page in range(1, 11):
            batch = json.loads(read(f"{api}/tags?per_page=100&page={page}"))
            tags.extend(item["name"] for item in batch if re.fullmatch(VERSION, item["name"]))
            if len(batch) < 100:
                return {"tag_name": max(tags, key=version), "assets": []} if tags else None
        raise ValueError(f"too many tags to check safely: {repo}")
    if release["draft"] or release["prerelease"] or not re.fullmatch(VERSION, release["tag_name"]):
        return None
    return release


def github_update_url(url, tag):
    match = GITHUB.fullmatch(url) or GIT.fullmatch(url)
    groups = match.groupdict()
    repo = groups["repo"]
    old = groups.get("tag") or groups.get("release")
    if url.startswith("git+"):
        return url.rsplit("#", 1)[0] + "#" + tag
    # LibYAML publishes a source release with a digest; prefer that over a tag snapshot.
    if repo == "yaml/libyaml":
        asset_name = f"yaml-{tag.removeprefix('v')}.tar.gz"
    elif groups.get("asset"):
        asset_name = groups["asset"]
        if old in asset_name:
            asset_name = asset_name.replace(old, tag)
        else:
            asset_name = asset_name.replace(old.removeprefix("v"), tag.removeprefix("v"))
    else:
        return f"https://github.com/{repo}/archive/refs/tags/{tag}.tar.gz"
    return f"https://github.com/{repo}/releases/download/{tag}/{asset_name}"


def candidate(url):
    if match := SQLITE.fullmatch(url):
        n = int(match[1])
        old = (n // 1000000, n // 10000 % 100, n // 100 % 100)
        rows = re.findall(
            r"(?m)^PRODUCT,(\d+\.\d+\.\d+),(\d{4}/sqlite-amalgamation-\d{7}\.zip),(\d+),([0-9a-f]{64})\s*$",
            read("https://www.sqlite.org/download.html").decode(),
        )
        (tag, path, size, digest), = rows
        encoded = sum(a * b for a, b in zip(version(tag), (1000000, 10000, 100)))
        if not path.endswith(f"-{encoded}.zip"):
            raise ValueError("SQLite version and archive disagree")
        return (old, version(tag), f"https://www.sqlite.org/{path}", ("sha3_256", digest, int(size)))
    match = GITHUB.fullmatch(url) or GIT.fullmatch(url)
    if not match:
        return None
    groups = match.groupdict()
    repo = groups["repo"]
    old = groups.get("tag") or groups.get("release")
    release = github_release(repo)
    if not release:
        return None
    tag = release["tag_name"]
    if version(tag) <= version(old):
        return (version(old), version(tag), url, None)
    expected_url = github_update_url(url, tag)
    asset_match = GITHUB.fullmatch(expected_url)
    asset_name = asset_match["asset"] if asset_match else None
    if not asset_name:
        return (version(old), version(tag), expected_url, None)
    assets = [a for a in release["assets"] if a["name"] == asset_name and a["browser_download_url"] == expected_url]
    if len(assets) != 1:
        raise ValueError(f"cannot identify release asset: {expected_url}")
    asset = assets[0]
    digest = asset.get("digest")
    if repo == "yaml/libyaml" and not digest:
        raise ValueError(f"libyaml release digest is missing: {expected_url}")
    check = (None, None, asset["size"])
    if digest:
        algo, value = digest.split(":", 1)
        if algo != "sha256" or not re.fullmatch(r"[0-9a-f]{64}", value):
            raise ValueError(f"unsupported release digest: {expected_url}")
        check = (algo, value, asset["size"])
    return (version(old), version(tag), expected_url, check)


def package_hash(url, check, work):
    source = url
    if not url.startswith("git+"):
        data = read(url)
        if check:
            algo, digest, size = check
            if len(data) != size or (digest is not None and hashlib.new(algo, data).hexdigest() != digest):
                raise ValueError(f"archive checksum or size mismatch: {url}")
        source = str(work / Path(urlparse(url).path).name)
        Path(source).write_bytes(data)
    # Fetch only, never build; do not pass GitHub tokens to the Zig subprocess.
    env = {k: v for k, v in os.environ.items() if k.lower() in {
        "path", "home", "userprofile", "systemroot", "tmp", "temp", "tmpdir",
        "ssl_cert_file", "ssl_cert_dir", "http_proxy", "https_proxy", "all_proxy", "no_proxy",
    }}
    env["ZIG_GLOBAL_CACHE_DIR"] = str(work / "cache")
    result = subprocess.run(["zig", "fetch", source], cwd=work, env=env, check=True, capture_output=True, text=True)
    value = result.stdout.strip()
    if not re.fullmatch(r"[A-Za-z0-9._+-]+", value) or len(value) < 44:
        raise ValueError(f"unexpected Zig hash: {url}")
    return value


def update_yaml_flags(build, old, new):
    flags = [(f"YAML_VERSION_{part}", str(old[i]), str(new[i])) for i, part in enumerate(("MAJOR", "MINOR", "PATCH"))]
    flags.append(("YAML_VERSION_STRING", r'\"' + ".".join(map(str, old)) + r'\"', r'\"' + ".".join(map(str, new)) + r'\"'))
    for flag, before, after in flags:
        token = f'"-D{flag}={before}"'
        if build.count(token) != 1:
            raise ValueError(f"libyaml version flag is not in sync: {flag}")
        build = build.replace(token, f'"-D{flag}={after}"')
    return build


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true", help="Update local files (no commit or push)")
    parser.add_argument("--only", nargs="+", help="Limit to specific dependency names")
    args = parser.parse_args()
    root = Path.cwd()
    manifest_path = root / "build.zig.zon"
    build_path = root / "build.zig"
    manifest, build = manifest_path.read_text(), build_path.read_text()
    edits = []
    matches = list(BLOCK.finditer(manifest))
    matched_names = {match["name"] for match in matches}
    if not args.only:
        for name in sorted(set(re.findall(r"(?m)^        \.(\w+) = \.\{", manifest)) - matched_names):
            print(f"{name}: skipped (path or unsupported dependency syntax)")
    if args.only and not set(args.only) <= matched_names:
        raise ValueError("unknown or unsupported dependency name")
    with tempfile.TemporaryDirectory(prefix="zig-deps-") as temp:
        for match in matches:
            name, url = match["name"], match["url"]
            if args.only and name not in args.only:
                continue
            proposed = candidate(url)
            if not proposed:
                print(f"{name}: skipped (unversioned or unsupported URL)")
                continue
            old, new, new_url, check = proposed
            print(f"{name}: {'.'.join(map(str, old))} -> {'.'.join(map(str, new))}" + (" (no update)" if new <= old else ""))
            if not args.apply or new <= old:
                continue
            hash_value = package_hash(new_url, check, Path(temp))
            edits.extend([(match.start("url"), match.end("url"), new_url), (match.start("hash"), match.end("hash"), hash_value)])
            if name == "libyaml":
                build = update_yaml_flags(build, old, new)
                print("libyaml: version flags updated; review header/API compatibility")
        if edits:
            for start, end, value in sorted(edits, reverse=True):
                manifest = manifest[:start] + value + manifest[end:]
            manifest_path.write_text(manifest)
            if build != build_path.read_text():
                build_path.write_text(build)


if __name__ == "__main__":
    main()
