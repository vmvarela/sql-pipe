"""Install a wheel containing the native CI executable and exercise its CLI."""
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

TARGETS = {
    ("Linux", "x86_64"): "sql-pipe-x86_64-linux",
    ("Linux", "aarch64"): "sql-pipe-aarch64-linux",
    ("Darwin", "x86_64"): "sql-pipe-x86_64-macos",
    ("Darwin", "arm64"): "sql-pipe-aarch64-macos",
    ("Windows", "amd64"): "sql-pipe-x86_64-windows.exe",
    ("Windows", "arm64"): "sql-pipe-aarch64-windows.exe",
    ("Windows", "x86"): "sql-pipe-x86-windows.exe",
}


def main() -> None:
    root = Path(__file__).resolve().parents[2]
    asset = TARGETS[(platform.system(), platform.machine().lower())]
    exe_name = "sql-pipe.exe" if asset.endswith(".exe") else "sql-pipe"
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        assets = tmp / "assets"
        assets.mkdir()
        shutil.copyfile(root / "zig-out" / "bin" / exe_name, assets / asset)
        wheels = tmp / "wheels"
        subprocess.run(
            [sys.executable, str(root / "packaging/pypi/build_wheels.py"),
             "--version", "0.0.0", "--assets", str(assets), "--dest", str(wheels),
             "--only", asset],
            check=True,
        )
        venv = tmp / "venv"
        subprocess.run([sys.executable, "-m", "venv", str(venv)], check=True)
        scripts = venv / ("Scripts" if platform.system() == "Windows" else "bin")
        python = scripts / ("python.exe" if platform.system() == "Windows" else "python")
        subprocess.run(
            [str(python), "-m", "pip", "install", "--no-index",
             "--find-links", str(wheels), "vmvarela-sql-pipe==0.0.0"],
            check=True,
        )
        exe = scripts / exe_name
        subprocess.run([str(exe), "--version"], check=True)
        result = subprocess.run(
            [str(exe), "SELECT name FROM t WHERE age > 27"],
            input="name,age\nAlice,30\nBob,25\n", text=True,
            capture_output=True, check=True,
        )
        if result.stdout.strip() != "Alice":
            raise RuntimeError(f"Unexpected result: {result.stdout!r}")


if __name__ == "__main__":
    main()
