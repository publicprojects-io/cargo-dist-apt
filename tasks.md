# Tasks

## Handoff from Claude (2026-12-28)

- [x] Review `352de54` and upstream general-purpose fixes from `fhir-rust` (`cf9897f`) into `bin/cargo-dist-apt`:
  - Select the Cargo workspace owning `--pkg-name` across all `cargo:<dir>` members in `dist-workspace.toml` (fixing greedy `sed` and multi-workspace selection).
  - Infer `--tag=<pkg>-v<version>` when `cargo dist plan` reports multiple apps and `--tag` is omitted.
  - Refuse `APT_DIR` pointing at a `dist-workspace.toml` root, current directory, or project Git top-level, and use `APT_DIR_ABS`.
  - Add `--no-push` / `NO_PUSH=1`, improve `prefer_rustup_toolchain` to prefer `~/.cargo/bin`, handle `GPG_TTY` for interactive signing, use deterministic `gzip -9nc`, trim `wc -c`, parse `ssh://` URLs with ports, and discover `.deb` files recursively.
  - Verified with `sh -n`, `shellcheck`, and offline self-test `tests/test-cargo-dist-apt.sh` (11/11 passing).
- [x] Synced the updated `bin/cargo-dist-apt` verbatim into `ucum-rust` (replacing `63a7bc17`); verified byte-for-byte parity with `cmp`, `sh -n`, `shellcheck`, and `ucum-rust`'s `tests/apt/scripts.sh`. `fhir-rust` already reconciled with `352de54` in `cf9897f` and retains project-specific dual `dists/stable` indexing and FHIR notices.
