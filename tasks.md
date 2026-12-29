# Tasks

## Status (2026-12-29)

All tasks in this repository are complete at `8fc6e48` (hosted CI green on `ubuntu-latest` and `macos-latest`, 16/16 offline self-tests in `tests/test-cargo-dist-apt.sh`, `sh -n` and `shellcheck` clean).

### Remaining work (external repositories)

- [ ] Commit the already-synced `bin/cargo-dist-apt` inside the `ucum-rust` repository (currently copied byte-for-byte from `8fc6e48`, left uncommitted alongside other in-progress work in `ucum-rust`).

## Handoff from Claude (2026-12-28)

- [x] Review `352de54` and upstream general-purpose fixes from `fhir-rust` (`cf9897f`) into `bin/cargo-dist-apt` (`757b307`, `a2936ca`, `6c2588f`, `8fc6e48`):
  - Select the Cargo workspace owning `--pkg-name` across all `cargo:<dir>` members in `dist-workspace.toml` (stripping full-line and inline `#` comments and normalizing `cargo:./`).
  - Infer `--tag=<pkg>-v<version>` when `cargo dist plan` reports multiple apps and `--tag` is omitted.
  - Refuse `APT_DIR` pointing at a `dist-workspace.toml` root, current directory, or project Git top-level, and use `APT_DIR_ABS`.
  - Add `--no-push` / `NO_PUSH=1`, prefer `~/.cargo/bin` in `prefer_rustup_toolchain`, set `GPG_TTY` for interactive signing, verify non-empty `.asc` export, use deterministic `gzip -9nc`, trim `wc -c`, parse `ssh://host:port` and SCP `git@host:org/repo` URLs, and discover `.deb` files recursively.
  - Add `.github/workflows/ci.yml` and offline self-test suite `tests/test-cargo-dist-apt.sh` (16/16 passing on Ubuntu and macOS), and update `README.md`.
- [x] Synced the updated `bin/cargo-dist-apt` verbatim into `ucum-rust` (replacing `63a7bc17`); verified byte-for-byte parity with `cmp`, `sh -n`, `shellcheck`, and `ucum-rust`'s `tests/apt/scripts.sh`. `fhir-rust` already reconciled with `352de54` in `cf9897f` and retains project-specific dual `dists/stable` indexing and FHIR notices.
