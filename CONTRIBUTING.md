# Contributing to Zrawl

Read [docs/PRINCIPLES.md](docs/PRINCIPLES.md) first. A change is judged by success rate, speed and lightness. A change that lowers the success rate is not accepted. The design documents are in Japanese. Issues and pull requests may be in English or Japanese.

By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md). Report a vulnerability as [SECURITY.md](SECURITY.md) says, not in an issue.

## Set up

[README.md](README.md#quick-start) lists the tools you need. Zrawl builds on Linux, macOS and Windows, and CI tests all of them.

```sh
./scripts/fetch-zig-deps.sh --build-no-idn2
./scripts/zig-safe build test         # every test
./scripts/zig-safe build test-main    # one area, see build.zig for the others
```

Never run bare `zig build`. `scripts/zig-safe` runs one build at a time with a 4 GB memory limit. It stops after 300 seconds. Set `ZIG_SAFE_TIMEOUT` to a larger number of seconds if your machine needs longer.

## Before you open a pull request

Run these from the repository root:

```sh
./scripts/zig-safe fmt --check build.zig build.zig.zon src
./scripts/zig-safe build check-no-lgpl
./scripts/zig-safe build test
python3 scripts/check_docs.py
python3 -m unittest discover -s tests
python3 scripts/sbom.py    # SBOM.cdx.json must not change unless a dependency did
```

If you changed the build or a dependency, also run the release binary on glibc 2.17. This needs Podman or Docker:

```sh
./scripts/zig-safe build -Doptimize=ReleaseFast
python3 tests/container_smoke.py    # add --engine podman for Podman
```

- Keep one subject per pull request, and add a regression test for a bug fix.
- Tests must not leak memory and must not contact outside sites. Use a server on localhost.
- On macOS, run `sudo ifconfig lo0 alias 127.0.0.2` once before the tests. Two of them need a second loopback address.
- Return a typed failure when something cannot be read. Never report it as a success.
- Update the documents in the same change. [docs/README.md](docs/README.md) says which document covers what.
- Avoid new dependencies. When one is needed, pin its version and hash in `scripts/fetch-zig-deps.sh`, and record it in `NOTICE`, `licenses/` and `scripts/sbom.py`. GPL and LGPL code must not enter the binary.
- Never commit cookies, tokens, proxy credentials, databases or personal paths.
