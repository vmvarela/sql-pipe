import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("updater", Path(__file__).resolve().parents[1] / "tools/zig-deps-update.py")
updater = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(updater)


class DependencyUpdates(unittest.TestCase):
    def test_sqlite_metadata(self):
        data = b"PRODUCT,3.55.0,2026/sqlite-amalgamation-3550000.zip,42," + b"a" * 64
        with patch.object(updater, "read", return_value=data):
            old, new, url, checksum = updater.candidate("https://www.sqlite.org/2025/sqlite-amalgamation-3490100.zip")
        self.assertEqual((old, new), ((3, 49, 1), (3, 55, 0)))
        self.assertEqual(url, "https://www.sqlite.org/2026/sqlite-amalgamation-3550000.zip")
        self.assertEqual(checksum, ("sha3_256", "a" * 64, 42))

    @patch.object(updater, "github_release", return_value={"tag_name": "v1.2.30", "assets": []})
    def test_tag_archive_and_git(self, _):
        for url in (
            "https://github.com/example/lib/archive/refs/tags/v1.2.3.tar.gz",
            "git+https://github.com/example/lib.git#v1.2.3",
        ):
            self.assertEqual(updater.candidate(url)[2], url.replace("v1.2.3", "v1.2.30"))
        self.assertIsNone(updater.candidate("https://github.com/example/lib/archive/abcdef1234.tar.gz"))

    def test_release_asset(self):
        url = "https://github.com/example/lib/releases/download/v1.2.3/lib-v1.2.3.tar.gz"
        expected = url.replace("v1.2.3", "v1.2.30")
        release = {"tag_name": "v1.2.30", "assets": [{"name": "lib-v1.2.30.tar.gz", "browser_download_url": expected, "size": 1, "digest": "sha256:" + "b" * 64}]}
        with patch.object(updater, "github_release", return_value=release):
            self.assertEqual(updater.candidate(url)[2:], (expected, ("sha256", "b" * 64, 1)))
        release["assets"] = []
        with patch.object(updater, "github_release", return_value=release):
            with self.assertRaises(ValueError):
                updater.candidate(url)

    def test_libyaml_release_and_no_downgrade(self):
        old = "https://github.com/yaml/libyaml/archive/refs/tags/0.2.5.tar.gz"
        new = "https://github.com/yaml/libyaml/releases/download/0.2.7/yaml-0.2.7.tar.gz"
        release = {"tag_name": "0.2.7", "assets": [{"name": "yaml-0.2.7.tar.gz", "browser_download_url": new, "size": 1, "digest": "sha256:" + "c" * 64}]}
        with patch.object(updater, "github_release", return_value=release):
            self.assertEqual(updater.candidate(old)[2], new)
            self.assertEqual(updater.candidate(new)[0:2], ((0, 2, 7), (0, 2, 7)))
        release["tag_name"] = "0.2.5"
        with patch.object(updater, "github_release", return_value=release):
            self.assertEqual(updater.candidate(new)[2], new)

    def test_wrong_digest_prevents_zig_fetch(self):
        with tempfile.TemporaryDirectory() as work, patch.object(updater, "read", return_value=b"x"), patch.object(updater.subprocess, "run") as run:
            with self.assertRaises(ValueError):
                updater.package_hash("https://example.com/archive.tar.gz", ("sha256", "a" * 64, 1), Path(work))
            run.assert_not_called()

    def test_libyaml_flags(self):
        build = '\n'.join(['"-DYAML_VERSION_MAJOR=0"', '"-DYAML_VERSION_MINOR=2"', '"-DYAML_VERSION_PATCH=5"', r'"-DYAML_VERSION_STRING=\"0.2.5\""'])
        new = updater.update_yaml_flags(build, (0, 2, 5), (0, 2, 7))
        self.assertEqual(new, build.replace("PATCH=5", "PATCH=7").replace("0.2.5", "0.2.7"))
        with self.assertRaises(ValueError):
            updater.update_yaml_flags(new, (0, 2, 5), (0, 2, 7))


if __name__ == "__main__":
    unittest.main()
