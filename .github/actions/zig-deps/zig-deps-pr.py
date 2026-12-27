#!/usr/bin/env python3
"""Publish a reviewed-scope dependency patch as a signed bot PR; never force-push."""
import base64
import json
import os
import re
import runpy
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlencode

BASE = "master"
BRANCH = "zig-deps/update"
FILES = {"build.zig.zon", "build.zig"}
BOT = "github-actions[bot]"
START, END = "<!-- zig-deps:start -->", "<!-- zig-deps:end -->"
UPDATER = runpy.run_path(str(Path(__file__).with_name("zig-deps-update.py")))
BLOCK = UPDATER["BLOCK"]


def git(*args):
    return subprocess.check_output(["git", *args], text=True)


def api(endpoint, method="GET", data=None, missing=False):
    args = ["gh", "api", "--method", method, endpoint]
    if data is not None:
        args += ["--input", "-"]
    result = subprocess.run(args, input=json.dumps(data) if data is not None else None, capture_output=True, text=True)
    if result.returncode:
        if missing and "(HTTP 404)" in result.stderr:
            return None
        raise RuntimeError(result.stderr.strip())
    return json.loads(result.stdout)


def manifest_shape(text):
    return BLOCK.sub(lambda m: m[0].replace(m["url"], "<URL>", 1).replace(m["hash"], "<HASH>", 1), text)


def identity(url):
    if match := UPDATER["SQLITE"].fullmatch(url):
        n = int(match[1])
        if n % 100:
            raise ValueError(f"not a stable SQLite amalgamation: {url}")
        return ("sqlite.org", (n // 1000000, n // 10000 % 100, n // 100 % 100), None)
    match = UPDATER["GITHUB"].fullmatch(url) or UPDATER["GIT"].fullmatch(url)
    if not match:
        raise ValueError(f"unsupported update source: {url}")
    groups = match.groupdict()
    tag = groups.get("tag") or groups.get("release")
    return (groups["repo"], UPDATER["version"](tag), tag)


def validate_changes(before, after):
    if manifest_shape(before["build.zig.zon"]) != manifest_shape(after["build.zig.zon"]):
        raise ValueError("only dependency URLs and hashes may change")
    old = {m["name"]: m for m in BLOCK.finditer(before["build.zig.zon"])}
    changes = []
    expected_build = before["build.zig"]
    for m in BLOCK.finditer(after["build.zig.zon"]):
        previous = old[m["name"]]
        if (previous["url"], previous["hash"]) == (m["url"], m["hash"]):
            continue
        old_source, old_version, _ = identity(previous["url"])
        new_source, new_version, new_tag = identity(m["url"])
        if old_source != new_source or new_version <= old_version:
            raise ValueError(f"not a newer version from the same source: {m['name']}")
        if new_tag is not None and UPDATER["github_update_url"](previous["url"], new_tag) != m["url"]:
            raise ValueError(f"unexpected archive or source format: {m['name']}")
        if not re.fullmatch(r"[A-Za-z0-9._+-]{44,}", m["hash"]) or previous["hash"] == m["hash"]:
            raise ValueError(f"missing new package hash: {m['name']}")
        if m["name"] == "libyaml":
            expected_build = UPDATER["update_yaml_flags"](expected_build, old_version, new_version)
        changes.append(f"- {m['name']}: {previous['url']} → {m['url']}")
    if not changes or after["build.zig"] != expected_build:
        raise ValueError("unexpected build.zig changes or missing manifest update")
    return "\n".join(changes)


def prepare(patch):
    if git("status", "--porcelain", "--untracked-files=no").strip():
        raise ValueError("checkout has local changes")
    before = {p: Path(p).read_text() for p in FILES}
    stats = git("apply", "--numstat", str(patch)).splitlines()
    paths = {line.split("\t")[-1] for line in stats}
    if not paths <= FILES or "build.zig.zon" not in paths or any(line.startswith("-\t") for line in stats):
        raise ValueError("patch contains unexpected paths or binary files")
    git("apply", "--index", "--check", str(patch))
    git("apply", "--index", str(patch))
    git("diff", "--cached", "--check")
    if git("diff", "--cached", "--summary").strip() or any(
        not line.startswith("M\t") or line.split("\t", 1)[1] not in FILES
        for line in git("diff", "--cached", "--name-status", "--no-renames").splitlines()
    ):
        raise ValueError("patch contains unexpected file operations")
    after = {p: Path(p).read_text() for p in FILES}
    return after, validate_changes(before, after)


def ref(repo, branch):
    payload = api(f"repos/{repo}/git/ref/heads/{branch}", missing=True)
    return payload["object"]["sha"] if payload else None


def current_file(repo, head, path):
    payload = api(f"repos/{repo}/contents/{path}?{urlencode({'ref': head})}")
    return base64.b64decode(payload["content"]).decode("utf-8")


def owned_branch(comparison, base):
    commits = comparison["commits"]
    if len(commits) != comparison["ahead_by"] or not all(
        (c.get("author") or {}).get("login") == BOT and c["commit"]["verification"]["verified"]
        for c in commits
    ):
        raise ValueError("update branch has non-bot or unverified commits")
    if not {f["filename"] for f in comparison["files"]} <= FILES:
        raise ValueError("update branch has unrelated changes")
    if git("diff", "--name-only", comparison["merge_base_commit"]["sha"], base, "--", *sorted(FILES)).strip():
        raise ValueError("dependency files changed on master; review the existing PR first")


def signed_commit(repo, head, files):
    query = """mutation($input: CreateCommitOnBranchInput!) {
      createCommitOnBranch(input: $input) { commit { oid signature { isValid } } }
    }"""
    data = {"query": query, "variables": {"input": {
        "branch": {"repositoryNameWithOwner": repo, "branchName": BRANCH},
        "expectedHeadOid": head,
        "message": {"headline": "Update Zig dependencies"},
        "fileChanges": {"additions": [
            {"path": path, "contents": base64.b64encode(text.encode()).decode()} for path, text in sorted(files.items())
        ]},
    }}}
    commit = api("graphql", "POST", data)["data"]["createCommitOnBranch"]["commit"]
    if not (commit.get("signature") or {}).get("isValid"):
        raise ValueError("GitHub did not verify the resulting commit")
    return commit["oid"]


def summary_block(repo, summary, head):
    run_url = f"https://github.com/{repo}/actions/runs/{os.environ['GITHUB_RUN_ID']}"
    return (
        f"{START}\nDependency update prepared by [workflow run]({run_url}).\n\n"
        f"{summary}\n\nCommit: `{head}`.\n\nReview the changes and approve CI before merging.\n{END}"
    )


def replace_summary(previous, block):
    if previous.count(START) != 1 or previous.count(END) != 1 or previous.index(START) > previous.index(END):
        raise ValueError("the existing PR summary was edited; review before updating")
    start, end = previous.index(START), previous.index(END) + len(END)
    # Ignore only the run link when the summary and exact commit are already current.
    run_link = r"/actions/runs/\d+\)"
    if re.sub(run_link, "/actions/runs/RUN)", previous[start:end], count=1) == re.sub(run_link, "/actions/runs/RUN)", block, count=1):
        return previous
    return previous[:start] + block + previous[end:]


def publish(repo, base, files, summary):
    path = f"repos/{repo}"
    if ref(repo, BASE) != base:
        raise ValueError("master moved; rerun against the new head")
    query = urlencode({"state": "all", "head": f"{repo.split('/')[0]}:{BRANCH}", "base": BASE, "per_page": 30})
    pulls = api(f"{path}/pulls?{query}")
    opened = [p for p in pulls if p["state"] == "open"]
    if len(opened) > 1 or any(p["user"]["login"] != BOT for p in opened) or (pulls and pulls[0]["user"]["login"] != BOT):
        raise ValueError("update branch has a non-bot or ambiguous PR")
    if not opened and pulls and not pulls[0].get("merged_at"):
        raise ValueError("a prior dependency PR was closed without merging; review before reopening")
    head = ref(repo, BRANCH)
    if head is None:
        api(f"{path}/git/refs", "POST", {"ref": f"refs/heads/{BRANCH}", "sha": base})
        head = base
    elif head != base:
        comparison = api(f"{path}/compare/{base}...{head}")
        if comparison["status"] == "behind":
            # A reserved branch with no unique commits can be recovered after an interrupted run.
            if comparison["ahead_by"] != 0:
                raise ValueError("update branch has unique commits")
            api(f"{path}/git/refs/heads/{BRANCH}", "PATCH", {"sha": base, "force": False})
            head = base
        else:
            owned_branch(comparison, base)
    if opened and opened[0]["head"]["sha"] != ref(repo, BRANCH) and head != base:
        raise ValueError("PR head moved; retry")
    changes = {p: text for p, text in files.items() if current_file(repo, head, p) != text}
    if ref(repo, BASE) != base:
        raise ValueError("master moved; rerun against the new head")
    if opened:
        replace_summary(opened[0]["body"] or "", summary_block(repo, summary, head))
    if changes:
        head = signed_commit(repo, head, changes)
    if ref(repo, BRANCH) != head:
        raise ValueError("dependency branch moved; retry")
    body = summary_block(repo, summary, head)
    if opened:
        endpoint = f"{path}/pulls/{opened[0]['number']}"
        current = api(endpoint)
        if current["state"] != "open" or current["user"]["login"] != BOT or current["head"]["sha"] != head:
            raise ValueError("PR changed; review before updating")
        previous = current["body"] or ""
        body = replace_summary(previous, body)
        if body != previous:
            api(endpoint, "PATCH", {"body": body})
        print(f"Existing dependency PR: {current['html_url']}")
        return
    pull = api(f"{path}/pulls", "POST", {
        "title": "Update Zig dependencies", "head": BRANCH, "base": BASE, "body": body,
    })
    print(pull["html_url"])


def main():
    repo = os.environ["GITHUB_REPOSITORY"]
    base = os.environ["GITHUB_SHA"]
    if repo != "vmvarela/sql-pipe" or os.environ["GITHUB_REF"] != "refs/heads/master" or git("rev-parse", "HEAD").strip() != base:
        raise ValueError("unexpected repository, branch or checkout")
    files, summary = prepare(Path(sys.argv[1]).resolve())
    publish(repo, base, files, summary)


if __name__ == "__main__":
    main()
