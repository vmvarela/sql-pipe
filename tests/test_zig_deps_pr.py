import os
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch, call

MODULE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "tools/zig-deps-pr.py"))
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

    def test_reject_manifest_code(self):
        candidate = CANDIDATE.replace(".dependencies =", ".version = \"broken\",\n    .dependencies =")
        with self.assertRaises(ValueError):
            MODULE["prepare"](self.patch_for("build.zig.zon", candidate))


class PublishTests(unittest.TestCase):
    def test_new_pr_and_repeat(self):
        files = {"build.zig.zon": CANDIDATE, "build.zig": "unchanged\n"}
        repo, base, branch = "vmvarela/sql-pipe", "base", "zig-deps/update"
        state = {"branch": None, "pulls": [], "contents": {"build.zig.zon": MANIFEST, "build.zig": "unchanged\n"}}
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
            if endpoint.endswith("/pulls/123") and method == "PATCH":
                state["pulls"][0]["body"] = data["body"]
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
            MODULE["publish"](repo, base, files, "sqlite update")
            newer = CANDIDATE.replace("3550000", "3550100").replace("b" * 44, "c" * 44)
            MODULE["publish"](repo, base, {**files, "build.zig.zon": newer}, "next sqlite update")
        self.assertEqual(len(state["pulls"]), 1)
        self.assertEqual(len(commits), 2)
        self.assertIn("next sqlite update", state["pulls"][0]["body"])
        self.assertIn("Human note", state["pulls"][0]["body"])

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
