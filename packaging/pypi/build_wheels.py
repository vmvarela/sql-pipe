"""Pack the existing native release executables as platform-specific wheels."""
import argparse
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]

# Conservative platform floors. Linux release binaries are statically linked
# with musl and do not require a particular host libc.
PLATFORMS = {
    "sql-pipe-x86_64-linux": ("manylinux_2_17_x86_64", "musllinux_1_2_x86_64"),
    "sql-pipe-aarch64-linux": ("manylinux_2_17_aarch64", "musllinux_1_2_aarch64"),
    "sql-pipe-x86_64-macos": ("macosx_13_0_x86_64",),
    "sql-pipe-aarch64-macos": ("macosx_13_0_arm64",),
    "sql-pipe-x86_64-windows.exe": ("win_amd64",),
    "sql-pipe-aarch64-windows.exe": ("win_arm64",),
    "sql-pipe-x86-windows.exe": ("win32",),
}


def build(asset: Path, version: str, dest: Path) -> None:
    name = f"vmvarela_sql_pipe-{version}"
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / name
        info = root / f"{name}.dist-info"
        scripts = root / f"{name}.data" / "scripts"
        info.mkdir(parents=True)
        scripts.mkdir(parents=True)
        exe = scripts / ("sql-pipe.exe" if asset.suffix == ".exe" else "sql-pipe")
        shutil.copyfile(asset, exe)
        exe.chmod(stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)
        licenses = info / "licenses"
        licenses.mkdir()
        shutil.copyfile(ROOT / "LICENSE", licenses / "LICENSE")
        (info / "METADATA").write_text(
            "Metadata-Version: 2.4\n"
            "Name: vmvarela-sql-pipe\n"
            f"Version: {version}\n"
            "Summary: Query structured data with SQL from the command line\n"
            "License-Expression: MIT\n"
            "License-File: LICENSE\n"
            "Project-URL: Homepage, https://github.com/vmvarela/sql-pipe\n"
            "Project-URL: Issues, https://github.com/vmvarela/sql-pipe/issues\n"
            "Description-Content-Type: text/markdown\n"
            "\n"
            "Run SQL queries against CSV, JSON, NDJSON, YAML, XML and Parquet "
            "data from stdin, files or URLs. A standalone executable written in Zig.\n",
            encoding="utf-8",
        )
        (info / "WHEEL").write_text(
            "Wheel-Version: 1.0\n"
            "Generator: sql-pipe\n"
            "Root-Is-Purelib: false\n"
            + "".join(f"Tag: py3-none-{platform}\n" for platform in PLATFORMS[asset.name]),
            encoding="utf-8",
        )
        subprocess.run(
            [sys.executable, "-m", "wheel", "pack", str(root), "--dest-dir", str(dest)],
            check=True,
        )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--assets", type=Path, required=True)
    parser.add_argument("--dest", type=Path, required=True)
    parser.add_argument("--only", choices=PLATFORMS, action="append")
    args = parser.parse_args()
    if not re.fullmatch(r"(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)", args.version):
        parser.error("version must be a stable X.Y.Z release")
    assets = [args.assets / name for name in (args.only or PLATFORMS)]
    for asset in assets:
        if not asset.is_file() or asset.stat().st_size == 0:
            parser.error(f"missing or empty executable: {asset}")
    args.dest.mkdir(parents=True, exist_ok=True)
    for asset in assets:
        build(asset, args.version, args.dest)


if __name__ == "__main__":
    main()
