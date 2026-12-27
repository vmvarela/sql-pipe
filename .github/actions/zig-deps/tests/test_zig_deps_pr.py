import os
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch, call

MODULE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "zig-deps-pr.py"))
GLOBALS = MODULE["publish"].__globals__

MANIFEST = '''.{
    .dependencies = .{
        .sqlite = .{
            .url = "https://www.sqlite.org/2025/sqlite-amalgamation-3490100.zip",
            .hash = "N-V-old",
        },
    },
}
'''
MANIFEST = MANIFEST.replace("N-V-old", "N-V-" + "a" * 44)
CANDIDATE = MANIFEST.replace("2025/sqlite-amalgamation-3490100", "2026/sqlite-amalgamation-3550000").replace("N-V-" + "a" * 44, "N-V-" + "b" * 44)


class PatchTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.previous = Path.cwd()
        os.chdir(self.temp.name)
        subprocess.run(["git", "init", "-q"], check=True)
        Path("build.zig.zon").write_text(MANIFEST)
        Path("build.zig").write_text("unchanged\n")
        Path("other").write_text("original\n")
        subprocess.run(["git", "add", "."], check=True)
        subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "base"], check=True)

    def tearDown(self):
        os.chdir(self.previous)
        self.temp.cleanup()

    def patch_for(self, path, text):
        p = Path(path)
        original = p.read_text()
        p.write_text(text)
        diff = subprocess.check_output(["git", "diff"])
        p.write_text(original)
        patchfile = Path("test.patch").resolve()
        patchfile.write_bytes(diff)
        return patchfile

    def test_patch_scope(self):
        files, summary = MODULE["prepare"](self.patch_for("build.zig.zon", CANDIDATE))
        self.assertEqual(files["build.zig.zon"], CANDIDATE)
        self.assertIn("sqlite", summary)

    def test_reject_unrelated_file(self):
        with self.assertRaises(ValueError):
            MODULE["prepare"](self.patch_for("other", "malicious\n"))

    def test_reject_source_swap_and_downgrade(self):
        before = {"build.zig.zon": MANIFEST, "build.zig": "unchanged\n"}
        for candidate in (CANDIDATE.replace("www.sqlite.org", "example.com"), CANDIDATE.replace("3550000", "3490000")):
            with self.assertRaises(ValueError):
                MODULE["validate_changes"](before, {"build.zig.zon": candidate, "build.zig": "unchanged\n"})
        with self.assertRaises(ValueError):
            MODULE["validate_changes"](before, {"build.zig.zon": CANDIDATE, "build.zig": "run arbitrary code\n"})

    def test_reject_wrong_archive_and_source_format(self):
        old_sqlite = "https://www.sqlite.org/2025/sqlite-amalgamation-3490100.zip"
        for old, expected, invalid in (
            (
                "https://github.com/example/lib/releases/download/v1.2.3/lib-v1.2.3.tar.gz",
                "https://github.com/example/lib/releases/download/v1.2.4/lib-v1.2.4.tar.gz",
                "https://github.com/example/lib/releases/download/v1.2.4/different-asset.tar.gz",
            ),
            (
                "https://github.com/example/lib/archive/refs/tags/1.2.3.tar.gz",
                "https://github.com/example/lib/archive/refs/tags/1.2.4.tar.gz",
                "git+https://github.com/example/lib#1.2.4",
            ),
            (
                "git+https://github.com/example/lib.git#v1.2.3",
                "git+https://github.com/example/lib.git#v1.2.4",
                "git+https://github.com/example/lib#v1.2.4",
            ),
        ):
            with self.subTest(old=old):
                manifest = MANIFEST.replace(old_sqlite, old)
                before = {"build.zig.zon": manifest, "build.zig": "unchanged\n"}
                accepted = manifest.replace(old, expected).replace("a" * 44, "b" * 44)
                MODULE["validate_changes"](before, {**before, "build.zig.zon": accepted})
                with self.assertRaisesRegex(ValueError, "unexpected archive or source format"):
                    MODULE["validate_changes"](before, {**before, "build.zig.zon": accepted.replace(expected, invalid)})
        before = {"build.zig.zon": MANIFEST, "build.zig": "unchanged\n"}
        with self.assertRaisesRegex(ValueError, "not a stable SQLite"):
            MODULE["validate_changes"](before, {**before, "build.zig.zon": CANDIDATE.replace("3550000", "3550001")})

    def test_libyaml_official_archive_and_flags(self):
        old = "https://github.com/yaml/libyaml/archive/refs/tags/0.2.5.tar.gz"
        new = "https://github.com/yaml/libyaml/releases/download/0.2.7/yaml-0.2.7.tar.gz"
        manifest = MANIFEST.replace(".sqlite =", ".libyaml =").replace(
            "https://www.sqlite.org/2025/sqlite-amalgamation-3490100.zip", old
        )
        build = '\n'.join(['"-DYAML_VERSION_MAJOR=0"', '"-DYAML_VERSION_MINOR=2"',
                           '"-DYAML_VERSION_PATCH=5"', r'"-DYAML_VERSION_STRING=\"0.2.5\""'])
        before = {"build.zig.zon": manifest, "build.zig": build}
        after = {"build.zig.zon": manifest.replace(old, new).replace("a" * 44, "b" * 44),
                 "build.zig": build.replace("PATCH=5", "PATCH=7").replace("0.2.5", "0.2.7")}
        MODULE["validate_changes"](before, after)
        with self.assertRaises(ValueError):
            MODULE["validate_changes"](before, {**after, "build.zig": build})
        with self.assertRaises(ValueError):
            MODULE["validate_changes"](before, {**after, "build.zig.zon": after["build.zig.zon"].replace("yaml-0.2.7.tar.gz", "other.tar.gz")})

    def test_reject_manifest_code(self):
        candidate = CANDIDATE.replace(".dependencies =", ".version = \"broken\",\n    .dependencies =")
        with self.assertRaises(ValueError):
            MODULE["prepare"](self.patch_for("build.zig.zon", candidate))


class PublishTests(unittest.TestCase):
    def test_new_pr_and_repeat(self):
        files = {"build.zig.zon": CANDIDATE, "build.zig": "unchanged\n"}
        repo, base, branch = "vmvarela/sql-pipe", "base", "zig-deps/update"
        state = {"branch": None, "pulls": [], "contents": {"build.zig.zon": MANIFEST, "build.zig": "unchanged\n"}, "fail_body": False}
        body_updates = []
        def ref(_, name):
            return base if name == "master" else state["branch"]
        def api(endpoint, method="GET", data=None, missing=False):
            if "/pulls?" in endpoint:
                return state["pulls"]
            if endpoint.endswith("/git/refs"):
                self.assertEqual(data, {"ref": "refs/heads/" + branch, "sha": base})
                state["branch"] = base
                return {}
            if "/compare/" in endpoint:
                return {"status": "ahead", "ahead_by": 1, "commits": [{"author": {"login": "github-actions[bot]"}, "commit": {"verification": {"verified": True}}}], "files": [{"filename": "build.zig.zon"}], "merge_base_commit": {"sha": base}}
            if endpoint.endswith("/pulls") and method == "POST":
                state["pulls"].append({"number": 123, "state": "open", "user": {"login": "github-actions[bot]"}, "head": {"sha": state["branch"]}, "html_url": "https://example.test/pr", "body": data["body"] + "\nHuman note"})
                return state["pulls"][0]
            if endpoint.endswith("/pulls/123"):
                if method == "GET":
                    return state["pulls"][0]
                if method == "PATCH":
                    if state["fail_body"]:
                        raise RuntimeError("simulated PR body outage")
                    state["pulls"][0]["body"] = data["body"]
                    body_updates.append(data["body"])
                    return state["pulls"][0]
            self.fail(f"unexpected API call: {method} {endpoint}")
        commits = []
        def signed(_, head, changes):
            self.assertEqual(head, state["branch"])
            self.assertEqual(set(changes), {"build.zig.zon"})
            commits.append(changes)
            state["branch"] = f"signed-{len(commits)}"
            state["contents"].update(changes)
            if state["pulls"]:
                state["pulls"][0]["head"]["sha"] = state["branch"]
            return state["branch"]
        with patch.dict(GLOBALS, {"ref": ref, "api": api, "signed_commit": signed,
                                 "current_file": lambda _, __, path: state["contents"][path],
                                 "git": lambda *args: ""}), patch.dict(os.environ, {"GITHUB_RUN_ID": "123"}):
            MODULE["publish"](repo, base, files, "sqlite update")
            with patch.dict(os.environ, {"GITHUB_RUN_ID": "124"}):
                MODULE["publish"](repo, base, files, "sqlite update")
            self.assertEqual(body_updates, [])
            newer = CANDIDATE.replace("3550000", "3550100").replace("b" * 44, "c" * 44)
            newer_files = {**files, "build.zig.zon": newer}
            state["fail_body"] = True
            with self.assertRaisesRegex(RuntimeError, "simulated PR body outage"):
                MODULE["publish"](repo, base, newer_files, "next sqlite update")
            self.assertNotIn("next sqlite update", state["pulls"][0]["body"])
            state["fail_body"] = False
            state["pulls"][0]["body"] += "\nNew human note"
            MODULE["publish"](repo, base, newer_files, "next sqlite update")
        self.assertEqual(len(state["pulls"]), 1)
        self.assertEqual(len(commits), 2)
        self.assertEqual(len(body_updates), 1)
        self.assertIn("next sqlite update", state["pulls"][0]["body"])
        self.assertIn("Commit: `signed-2`", state["pulls"][0]["body"])
        self.assertIn("Human note", state["pulls"][0]["body"])
        self.assertIn("New human note", state["pulls"][0]["body"])

    def test_recover_orphan_branch_after_master_advances(self):
        files = {"build.zig.zon": CANDIDATE, "build.zig": "unchanged\n"}
        head = "old-base"
        base = "new-base"
        writes = []
        def ref(_, branch):
            return base if branch == "master" else head
        def api(endpoint, method="GET", data=None, missing=False):
            nonlocal head
            if "/pulls?" in endpoint:
                return []
            if "/compare/" in endpoint:
                return {"status": "behind", "ahead_by": 0}
            if method == "PATCH" and endpoint.endswith("/git/refs/heads/zig-deps/update"):
                self.assertEqual(data, {"sha": base, "force": False})
                head = base
                writes.append("fast-forward")
                return {}
            if method == "POST" and endpoint.endswith("/pulls"):
                writes.append("new PR")
                return {"html_url": "https://example.test/pr"}
            self.fail(f"unexpected API call: {method} {endpoint}")
        def signed(_, expected, changes):
            nonlocal head
            self.assertEqual(expected, base)
            self.assertEqual(head, base)
            self.assertEqual(changes, {"build.zig.zon": CANDIDATE})
            head = "signed"
            writes.append("signed commit")
            return head
        with patch.dict(GLOBALS, {"ref": ref, "api": api, "signed_commit": signed,
                                 "current_file": lambda _, __, path: MANIFEST if path == "build.zig.zon" else "unchanged\n"}), patch.dict(os.environ, {"GITHUB_RUN_ID": "123"}):
            MODULE["publish"]("vmvarela/sql-pipe", base, files, "sqlite update")
        self.assertEqual(writes, ["fast-forward", "signed commit", "new PR"])

    def test_signed_commit_uses_expected_head_and_authored_files(self):
        calls = []
        def api(endpoint, method, data):
            calls.append((endpoint, method, data))
            return {"data": {"createCommitOnBranch": {"commit": {"oid": "new", "signature": {"isValid": True}}}}}
        with patch.dict(GLOBALS, {"api": api}):
            self.assertEqual(MODULE["signed_commit"]("vmvarela/sql-pipe", "expected", {"build.zig.zon": CANDIDATE}), "new")
        _, _, request = calls[0]
        self.assertEqual(request["variables"]["input"]["expectedHeadOid"], "expected")
        self.assertEqual(request["variables"]["input"]["branch"]["branchName"], "zig-deps/update")
        self.assertEqual(request["variables"]["input"]["fileChanges"]["additions"][0]["path"], "build.zig.zon")

    def test_reject_unverified_or_nonbot_commit(self):
        comparison = {"ahead_by": 1, "commits": [{"author": {"login": "human"}, "commit": {"verification": {"verified": True}}}], "files": [{"filename": "build.zig.zon"}]}
        with self.assertRaises(ValueError):
            MODULE["owned_branch"](comparison, "base")
        comparison["commits"][0]["author"]["login"] = "github-actions[bot]"
        comparison["commits"][0]["commit"]["verification"]["verified"] = False
        with self.assertRaises(ValueError):
            MODULE["owned_branch"](comparison, "base")

    def test_stale_master_and_human_pr(self):
        files = {"build.zig.zon": CANDIDATE, "build.zig": "unchanged\n"}
        with patch.dict(GLOBALS, {"ref": lambda *_: "new", "api": lambda *_: self.fail("unexpected write")}):
            with self.assertRaises(ValueError):
                MODULE["publish"]("vmvarela/sql-pipe", "old", files, "update")
        with patch.dict(GLOBALS, {"ref": lambda *_: "base", "api": lambda *_: [{"state": "open", "user": {"login": "human"}}]}):
            with self.assertRaises(ValueError):
                MODULE["publish"]("vmvarela/sql-pipe", "base", files, "update")


if __name__ == "__main__":
    unittest.main()
