# Tasks

## Status (2026-12-31)

Fixes for the audit in `docs/audits/2026-12-31.md` are in place: 31 offline checks pass on macOS, and `tests/e2e-apt.sh` passes with real tools and `apt` on Ubuntu 24.04 (arm64). Hosted CI has not run on them yet.

- [ ] Publish `ucum-rust` with the new script, then point its READMEs, locales, website, skill, and `apt.yml` at `ucum-rust.github.io-apt.asc`. Publishing needs the signing key, and the new key file doesn't exist until then.
- [ ] Re-vendor the script into the other projects that carry it, and delete each old `target/apt`.
- [ ] Decide whether `Release` should carry `Valid-Until`. It would detect a stale index, but the repository would expire unless republished in time.

## Status (2026-12-29)

All tasks in this repository are complete at `8fc6e48` (hosted CI green on `ubuntu-latest` and `macos-latest`, 16/16 offline self-tests in `tests/test-cargo-dist-apt.sh`, `sh -n` and `shellcheck` clean).

### Remaining work (external repositories)

- [x] Commit the already-synced `bin/cargo-dist-apt` inside the `ucum-rust` repository (`8587ea1`).

## Handoff from Claude (2026-12-28)

- [x] Review `352de54` and upstream general-purpose fixes from `fhir-rust` (`cf9897f`) into `bin/cargo-dist-apt` (`757b307`, `a2936ca`, `6c2588f`, `8fc6e48`):
  - Select the Cargo workspace owning `--pkg-name` across all `cargo:<dir>` members in `dist-workspace.toml` (stripping full-line and inline `#` comments and normalizing `cargo:./`).
  - Infer `--tag=<pkg>-v<version>` when `cargo dist plan` reports multiple apps and `--tag` is omitted.
  - Refuse `APT_DIR` pointing at a `dist-workspace.toml` root, current directory, or project Git top-level, and use `APT_DIR_ABS`.
  - Add `--no-push` / `NO_PUSH=1`, prefer `~/.cargo/bin` in `prefer_rustup_toolchain`, set `GPG_TTY` for interactive signing, verify non-empty `.asc` export, use deterministic `gzip -9nc`, trim `wc -c`, parse `ssh://host:port` and SCP `git@host:org/repo` URLs, and discover `.deb` files recursively.
  - Add `.github/workflows/ci.yml` and offline self-test suite `tests/test-cargo-dist-apt.sh` (16/16 passing on Ubuntu and macOS), and update `README.md`.
- [x] Synced the updated `bin/cargo-dist-apt` verbatim into `ucum-rust` (replacing `63a7bc17`); verified byte-for-byte parity with `cmp`, `sh -n`, `shellcheck`, and `ucum-rust`'s `tests/apt/scripts.sh`. `fhir-rust` already reconciled with `352de54` in `cf9897f` and retains project-specific dual `dists/stable` indexing and FHIR notices.
