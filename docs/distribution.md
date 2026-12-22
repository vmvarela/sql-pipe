# Distribution maintenance

The release workflow builds native executables once, publishes the verified GitHub
Release, and then distributes the same binaries. Distribution jobs do not gate
publication of the GitHub Release.

Native npm, PyPI and OCI distribution logic, metadata, platform mappings and
release verification live in [package-distribution](https://github.com/vmvarela/package-distribution),
which owns `catalog/sql-pipe.json` and the shared `prepare-native` and
`smoke-wheel` actions. The producer pins both actions to a full reviewed commit
SHA and retains only its publishing permissions and Trusted Publisher jobs.
When upgrading the shared actions, update both pins to the same merged SHA.

## npm

The existing `@vmvarela/sql-pipe` package uses the npm channel in the
shared catalog. `publish-npm` invokes the shared action and publishes
its staged package using the existing Trusted Publisher. Update supported
platform mappings in the catalog rather than in this repository.

## PyPI

The `build-pypi` job creates platform-specific wheels containing the existing
native executable as a wheel script (no Python application or runtime wrapper).
Linux AMD64 and ARM64, macOS Intel and Apple Silicon, and Windows x86, AMD64
and ARM64 are supported by this initial wheel matrix.

Before the first PyPI publication:

1. Verify that the name `vmvarela-sql-pipe` can be registered on
   [PyPI](https://pypi.org/). Add a
   [pending Trusted Publisher](https://docs.pypi.org/trusted-publishers/creating-a-project-through-oidc/)
   for project `vmvarela-sql-pipe`, owner `vmvarela`, repository `sql-pipe`,
   workflow `release.yml`, and GitHub environment `pypi`.
2. Create the `pypi` environment in this GitHub repository. Restrict its
   deployment branches/tags to release tags as appropriate.
3. Set the repository Actions variable `PYPI_TRUSTED_PUBLISHING=true`.
4. Publish the next stable release and verify the resulting package on PyPI.

No long-lived PyPI API token is needed. The publishing job is disabled until
the repository variable is set. The build job still creates the wheels for
inspection and testing.

After publication, users can run:

```sh
uvx --from vmvarela-sql-pipe sql-pipe --version
pipx install vmvarela-sql-pipe
sql-pipe --version
```

Local test using a checkout of the pinned package-distribution revision and a native executable built by CI:

```sh
python -m pip install wheel==0.48.0
node /path/to/package-distribution/scripts/native-wheel-smoke.mjs \
  --catalog /path/to/package-distribution/catalog/sql-pipe.json \
  --binary zig-out/bin/sql-pipe --license LICENSE
```

## OCI image

The `publish-oci` job publishes a Linux AMD64/ARM64 image with a CA certificate
bundle, a non-root user and a writable temporary directory. It uses
`GITHUB_TOKEN` with `packages: write`; no additional secret is required.
The package is linked to this repository through its source label.
After the first successful push, set the package visibility to **public** in
GitHub Packages if anonymous pulls are not already enabled. Only advertise
the installation command after testing an anonymous pull.

```sh
docker run --rm ghcr.io/vmvarela/sql-pipe:latest --version
printf 'name,age\nAlice,30\nBob,25\n' | docker run --rm -i \
  ghcr.io/vmvarela/sql-pipe:latest 'SELECT name FROM t WHERE age > 27'
```

For reproducible CI, pin the released image version or digest instead of
`latest`. For file-based queries, mount a directory at a path accessible to
the container's non-root user (UID/GID 65532).

## Additional channels

- Check npm, the distribution repositories, AUR and WinGet after releases.
- Chocolatey publication is intentionally disabled due to prior maintenance
  problems; prefer WinGet and Scoop for Windows. Revisit only if explicitly requested.
- An Aqua standard-registry submission and a dedicated setup action should
  use the same release assets and verify their checksums.
