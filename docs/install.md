# Installing sql-pipe

**macOS / Linux via Homebrew:**

```sh
brew tap vmvarela/homebrew-tap
brew install sql-pipe
```

**Pre-built binaries** for Linux, macOS (Intel + Apple Silicon), and Windows are also available on the [Releases page](https://github.com/vmvarela/sql-pipe/releases).

**Shell installer (Linux/macOS):**

```sh
curl -sSL https://raw.githubusercontent.com/vmvarela/sql-pipe/master/install.sh | sh
```

By default it installs to `/usr/local/bin`. Override with `INSTALL_DIR`:

```sh
curl -sSL https://raw.githubusercontent.com/vmvarela/sql-pipe/master/install.sh | INSTALL_DIR="$HOME/.local/bin" sh
```

**npm (Node.js ≥ 18):**

```sh
npm install -g @vmvarela/sql-pipe
# Or run without a global installation:
npx --yes @vmvarela/sql-pipe --version
```

**PyPI (Python package managers):**

```sh
pipx install vmvarela-sql-pipe
# Or run without a global installation:
uvx --from vmvarela-sql-pipe sql-pipe --version
```

The [PyPI package](https://pypi.org/project/vmvarela-sql-pipe/) provides native binaries for supported Linux, macOS and Windows platforms.

**OCI containers (Linux AMD64/ARM64):**

```sh
docker run --rm ghcr.io/vmvarela/sql-pipe:latest --version
printf 'name,age\nAlice,30\nBob,25\n' | docker run --rm -i \
  ghcr.io/vmvarela/sql-pipe:latest 'SELECT name FROM t WHERE age > 27'
```

For reproducible runs, pin a release tag instead of `latest`.

**Debian / Ubuntu (APT repository):**

```sh
curl -sSL https://vmvarela.github.io/apt-packages/key.gpg \
  | sudo tee /etc/apt/keyrings/vmvarela.asc
echo "deb [signed-by=/etc/apt/keyrings/vmvarela.asc] https://vmvarela.github.io/apt-packages stable main" \
  | sudo tee /etc/apt/sources.list.d/vmvarela.list
sudo apt update && sudo apt install sql-pipe
```

Or install a single release asset directly:

```sh
VERSION=0.31.0
wget "https://github.com/vmvarela/sql-pipe/releases/download/v${VERSION}/sql-pipe_${VERSION}_amd64.deb"
sudo dpkg -i "sql-pipe_${VERSION}_amd64.deb"
```

Replace `VERSION` with the release version (e.g. `0.31.0`) and `amd64` with your architecture (`arm64`, `armhf`, or `i386`).

**Fedora / RHEL / openSUSE (RPM repository):**

```sh
sudo curl -fsSL https://vmvarela.github.io/rpm-packages/vmvarela.repo \
  -o /etc/yum.repos.d/vmvarela.repo
sudo dnf install sql-pipe
```

Or install a single release asset directly:

```sh
VERSION=0.31.0
sudo rpm -i "https://github.com/vmvarela/sql-pipe/releases/download/v${VERSION}/sql-pipe-${VERSION}-1.x86_64.rpm"
```

Replace `VERSION` with the release version (e.g. `0.31.0`) and `x86_64` with `aarch64` for ARM64.

**Alpine Linux (APK repository):**

```sh
wget -qO /etc/apk/keys/vmvarela.rsa.pub \
  https://vmvarela.github.io/apk-packages/vmvarela.rsa.pub
echo "https://vmvarela.github.io/apk-packages" >> /etc/apk/repositories
apk update && apk add sql-pipe
```

For APK installations, use the signed repository above rather than disabling package signature verification.

**Arch Linux (AUR):** install with your preferred AUR helper:

```sh
yay -S sql-pipe
# or
paru -S sql-pipe
```

**Nix / NixOS:**

```sh
# Run without installing
nix run github:vmvarela/nix-packages#sql-pipe -- 'SELECT * FROM t'

# Install to profile
nix profile install github:vmvarela/nix-packages#sql-pipe

# Non-flake
nix-env -if https://github.com/vmvarela/nix-packages/archive/main.tar.gz
```

**Windows (WinGet, pending review in winget-pkgs):**

```powershell
winget install vmvarela.sql-pipe
```

**Windows (Scoop):**

```powershell
scoop bucket add vmvarela https://github.com/vmvarela/scoop-bucket
scoop install sql-pipe
```

For maintainers, see [distribution setup](distribution.md).

To build from source (requires [Zig 0.17.1+](https://ziglang.org/download/)):

```sh
git clone https://github.com/vmvarela/sql-pipe
cd sql-pipe
zig build -Dbundle-sqlite=true -Doptimize=ReleaseSafe
```

Zig downloads the pinned SQLite and libyaml sources automatically and verifies their package hashes.
Binary lands at `./zig-out/bin/sql-pipe`. SQLite, libyaml and compression codecs are bundled.

Run `zig build unit-test -Dbundle-sqlite=true` for the unit tests. On Linux and macOS, `zig build test -Dbundle-sqlite=true` runs the unit tests and the CLI integration suites, including a local HTTP server.


### Development builds

Use `zig build -Dbundle-sqlite=true` (Debug by default) for local development.
Zig automatically selects its native backend where supported; optimized
ReleaseSafe, ReleaseFast and ReleaseSmall executables explicitly use LLVM.
On supported Linux x86-64 setups, try a persistent incremental build:

```sh
zig build -Dbundle-sqlite=true -Doptimize=Debug -fincremental --watch
```

Incremental support varies by host and target. On macOS, Windows or ARM64,
use the normal Debug build if watch/incremental is unsupported. The release
optimization mode and cross-compilation targets are unchanged.
