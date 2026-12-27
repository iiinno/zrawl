# Zrawl: instructions for coding agents

Read `docs/PRINCIPLES.md` first (the design principles and the owner's
decisions), then `docs/STATUS.md` (the current state and the measured results).
`docs/README.md` lists every other document and says when to update it.

## Rules

- **Target.** Fetch any given site correctly, fast and light. Judge every change
  by success rate, speed and lightness only. A change that lowers the success
  rate does not go in. Code that helps none of the three goes out.
- **No fake success.** Return the right body or a typed failure. Unimplemented
  options return typed errors.
- **Search before you ask.** Before asking the owner to decide something, or
  proposing it, search `docs/DECISIONS.md` and `docs/PRINCIPLES.md` for the
  subject. Do not reopen a settled question.
- **A decision is done when the repository shows it.** The change that retires a
  feature, tool or document removes it from the code, scripts, CI and every
  living document, and adds its name to `docs/retired.toml`.
- **Living documents and records are separate.** `docs/*.md` describes the
  present and changes together with the code. `docs/DECISIONS.md` and
  `CHANGELOG.md` are records: append to them. Do not commit dated reports,
  finished plans or old results.
- **Report evidence.** Do not call features, tests or performance complete
  without evidence from the exact commit. Distinguish skipped, blocked, timed
  out and passed.
- **Keep private data out.** Never put machine paths, user names, server
  addresses, session IDs, cookies, tokens, proxy credentials or Chrome profiles
  into files, commits, tests or tool output. `scripts/check_docs.py` rejects some
  of these, but not all of them.
- **Pushing publishes.** The repository is public. Push, tag or release only
  when the owner asks for it, and check the diff for private data first.
- **Respect licenses.** Record attribution in `NOTICE` and `licenses/` when you
  reuse code. Do not link GPL or LGPL code into the binary.

## Code

The product is `src/`, in Zig 0.17.1. `src/cli.zig` defines the command line and
`build.zig` defines the build and test steps. Keep
decision code free of I/O, use closed error sets, and test with
`std.testing.allocator` so that leaks fail the test.

There is no line limit for the whole project. Keep each module to a size that
fits its job, and remove duplicates and dead code.

## Build and test

Build on Linux x86_64. Never run bare `zig build`. `scripts/zig-safe` runs one
build at a time with a memory limit.

```sh
./scripts/fetch-zig-deps.sh --build-no-idn2      # pinned C libraries, without libidn2
./scripts/zig-safe build test                    # every test
./scripts/zig-safe build test-core               # one area, see build.zig for the others
./scripts/zig-safe build -Doptimize=ReleaseFast  # zig-out/bin/zrawl
```

- Do not use paid cloud builds.
- Prefer deterministic localhost tests. Keep live-site and real-Chrome runs
  separate from them, and run live sites one at a time.
- Run `python3 scripts/check_docs.py` after changing documents, commands or file
  names.

## Working with others

- Inspect `git status`, `git log` and other active agents before editing. Do not
  overwrite anybody's uncommitted files.
- Work on a branch. Put a backup tag on the current commit before a destructive
  change.
- Keep one subject per change. Say which commands you ran, their exit codes and
  the known risks.
