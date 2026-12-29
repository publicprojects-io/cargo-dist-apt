#!/bin/sh
# Offline self-test for bin/cargo-dist-apt.
#
# Uses stubbed cargo/rustc/zig, an ephemeral Ed25519 GPG key, and a local bare
# Git remote. Exercises real dpkg-deb, dpkg-scanpackages, gzip, gpg, and signed
# git commits (`git commit -S`).
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/bin/cargo-dist-apt"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-cargo-dist-apt.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

mkdir -p "$TMP/bin" "$TMP/project/first" "$TMP/project/second" "$TMP/single" "$TMP/gnupg" "$TMP/seed"
chmod 700 "$TMP/gnupg"

touch "$TMP/project/first/Cargo.toml" "$TMP/project/first/Cargo.lock"
touch "$TMP/project/second/Cargo.toml" "$TMP/project/second/Cargo.lock"
cat > "$TMP/project/dist-workspace.toml" <<'EOF'
# "cargo:commented-out"
[workspace]
members = ["cargo:first", "cargo:second"] # "cargo:inline-commented-out"
EOF

touch "$TMP/single/Cargo.toml" "$TMP/single/Cargo.lock"
cat > "$TMP/single/dist-workspace.toml" <<'EOF'
[workspace]
members = ["cargo:./"]
EOF

export GNUPGHOME="$TMP/gnupg"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
export GIT_CONFIG_NOSYSTEM=1

fail() {
    >&2 printf 'FAIL: %s\n' "$*"
    exit 1
}

make_deb() {
    python3 - "$1" "$2" "$3" "$4" <<'PY'
import gzip, io, pathlib, sys, tarfile
out_path, pkg, ver, arch = sys.argv[1:]
ctrl = (
    f"Package: {pkg}\n"
    f"Version: {ver}\n"
    f"Architecture: {arch}\n"
    "Maintainer: Test <test@example.invalid>\n"
    "Section: utils\n"
    "Priority: optional\n"
    "Description: test package\n"
).encode()

def tar_gz(items):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.GNU_FORMAT) as tar:
        for name, data, mode in items:
            info = tarfile.TarInfo("./" + name)
            info.mode, info.uname, info.gname = mode, "root", "root"
            if data is None:
                info.type = tarfile.DIRTYPE
                tar.addfile(info)
            else:
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
    return gzip.compress(raw.getvalue(), mtime=0)

def ar(members):
    out = bytearray(b"!<arch>\n")
    for name, data in members:
        hdr = f"{name:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{len(data):<10}`\n"
        out += hdr.encode("ascii") + data + (b"\n" if len(data) % 2 else b"")
    return bytes(out)

pathlib.Path(out_path).write_bytes(ar([
    ("debian-binary", b"2.0\n"),
    ("control.tar.gz", tar_gz([("control", ctrl, 0o644)])),
    ("data.tar.gz", tar_gz([("usr/", None, 0o755), ("usr/bin/", None, 0o755)])),
]))
PY
}

# Create ephemeral GPG signing key.
gpg --batch --passphrase "" --quick-generate-key \
    "APT Test <apt-test@example.invalid>" ed25519 sign 1d >/dev/null 2>&1
FPR="$(gpg --batch --with-colons --list-secret-keys | awk -F: '/^fpr:/ { print $10; exit }')"
[ -n "$FPR" ] || fail "could not extract ephemeral GPG fingerprint"

cat > "$GIT_CONFIG_GLOBAL" <<EOF
[user]
    name = APT Test
    email = apt-test@example.invalid
    signingkey = $FPR
[commit]
    gpgsign = true
[gpg]
    program = gpg
[init]
    defaultBranch = main
EOF

# Seed a bare remote APT repo with a legacy pool/ .deb, an old crate key alias,
# and a duplicate crate-named .deb for the version about to be republished.
git init --bare -b main "$TMP/remote-apt.git" >/dev/null
git -C "$TMP/seed" init -b main >/dev/null
mkdir -p "$TMP/seed/pool/main/f/first"
make_deb "$TMP/seed/pool/main/f/first/first_0.2.0-1_amd64.deb" "first" "0.2.0-1" "amd64"
printf 'old key\n' > "$TMP/seed/first-cli.asc"
make_deb "$TMP/seed/first-cli_0.3.1_amd64.deb" "first" "0.3.1-1" "amd64"
git -C "$TMP/seed" add -A
git -C "$TMP/seed" commit -m "seed legacy repo" >/dev/null
git -C "$TMP/seed" remote add origin "file://$TMP/remote-apt.git"
git -C "$TMP/seed" push -u origin main >/dev/null 2>&1

# Stub zig, rustc, and cargo.
cat > "$TMP/bin/zig" <<'EOF'
#!/bin/sh
echo "0.14.0"
EOF
chmod +x "$TMP/bin/zig"

cat > "$TMP/bin/rustc" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--print" ] && [ "${2:-}" = "sysroot" ]; then
    echo "/mock/toolchains/1.100.0"
    exit 0
fi
echo "rustc 1.100.0"
EOF
chmod +x "$TMP/bin/rustc"

cat > "$TMP/bin/cargo" <<'EOF'
#!/bin/sh
set -eu
case "${1:-}" in
    --list)
        cat <<'LIST'
    dist
    deb
    zigbuild
LIST
        ;;
    dist)
        shift
        case "${1:-}" in
            plan)
                if [ "${SINGLE_APP:-0}" = "1" ]; then
                    cat <<'JSON'
{
  "releases": [
    {"app_name": "solo-cli", "app_version": "1.0.0"}
  ]
}
JSON
                else
                    cat <<'JSON'
{
  "releases": [
    {"app_name": "first-cli", "app_version": "0.3.1"},
    {"app_name": "second-app", "app_version": "0.7.2"}
  ]
}
JSON
                fi
                ;;
            build)
                printf '%s\n' "$*" >> "$STUB_LOG"
                ;;
            *)
                exit 64
                ;;
        esac
        ;;
    metadata)
        shift
        manifest=""
        while [ $# -gt 0 ]; do
            case "$1" in
                --manifest-path) manifest="$2"; shift ;;
            esac
            shift
        done
        case "$manifest" in
            Cargo.toml)
                if [ "${SCP_REPO_URL:-0}" = "1" ]; then
                    cat <<'JSON'
{"packages":[{"name":"solo-cli","repository":"git@git.example.net:scp-org/solo-repo.git"}]}
JSON
                else
                    cat <<'JSON'
{"packages":[{"name":"solo-cli","repository":"https://github.com/solo-org/solo-repo"}]}
JSON
                fi
                ;;
            first/Cargo.toml)
                cat <<'JSON'
{"packages":[{"name":"first-cli","repository":"https://github.com/example-org/example-repo/"}]}
JSON
                ;;
            second/Cargo.toml)
                cat <<'JSON'
{"packages":[{"name":"second-app","repository":"ssh://git@git.example.com:2222/example-org/example-repo.git"}]}
JSON
                ;;
            *)
                echo '{"packages":[]}'
                ;;
        esac
        ;;
    deb)
        shift
        manifest=""
        pkg=""
        target=""
        out=""
        while [ $# -gt 0 ]; do
            case "$1" in
                --manifest-path) manifest="$2"; shift ;;
                --package) pkg="$2"; shift ;;
                --target) target="$2"; shift ;;
                --output) out="$2"; shift ;;
            esac
            shift
        done
        case "$pkg" in
            first-cli) deb_name="first"; ver="0.3.1-1" ;;
            second-app) deb_name="second-app"; ver="0.7.2-1" ;;
            solo-cli) deb_name="solo"; ver="1.0.0-1" ;;
            *) exit 65 ;;
        esac
        printf '%s %s\n' "$pkg" "$manifest" >> "$STUB_LOG"
        case "$target" in
            x86_64-unknown-linux-gnu) arch="amd64" ;;
            aarch64-unknown-linux-gnu) arch="arm64" ;;
            *) exit 66 ;;
        esac
        python3 - "$out" "$deb_name" "$ver" "$arch" <<'PY'
import gzip, io, pathlib, sys, tarfile
out_path, pkg, ver, arch = sys.argv[1:]
ctrl = (
    f"Package: {pkg}\n"
    f"Version: {ver}\n"
    f"Architecture: {arch}\n"
    "Maintainer: Test <test@example.invalid>\n"
    "Section: utils\n"
    "Priority: optional\n"
    "Description: stub\n"
).encode()
def tar_gz(items):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.GNU_FORMAT) as tar:
        for name, data, mode in items:
            info = tarfile.TarInfo("./" + name)
            info.mode, info.uname, info.gname = mode, "root", "root"
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return gzip.compress(raw.getvalue(), mtime=0)
def ar(members):
    out = bytearray(b"!<arch>\n")
    for name, data in members:
        hdr = f"{name:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{len(data):<10}`\n"
        out += hdr.encode("ascii") + data + (b"\n" if len(data) % 2 else b"")
    return bytes(out)
pathlib.Path(out_path).write_bytes(ar([
    ("debian-binary", b"2.0\n"),
    ("control.tar.gz", tar_gz([("control", ctrl, 0o644)])),
    ("data.tar.gz", tar_gz([("usr/bin/stub", b"bin", 0o755)])),
]))
PY
        ;;
    *)
        exit 64
        ;;
esac
EOF
chmod +x "$TMP/bin/cargo"

export PATH="$TMP/bin:$PATH"
export STUB_LOG="$TMP/dist-build.log"
export REPO_URL="file://$TMP/remote-apt.git"
export PAGES_URL="https://example-org.github.io/apt"

# 1. --help
out="$("$SCRIPT" --help)"
grep -q '^USAGE:' <<EOF || fail "--help missing USAGE:"
$out
EOF
grep -q -- '--no-push' <<EOF || fail "--help missing --no-push"
$out
EOF
echo "ok    --help prints usage and --no-push"

# 2. Unknown option
if "$SCRIPT" --bogus >/dev/null 2>&1; then
    fail "unknown option unexpectedly succeeded"
fi
echo "ok    unknown option refused"

# 3. Missing --gpg-key-id
if (cd "$TMP/project" && "$SCRIPT" --pkg-name first-cli >/dev/null 2>&1); then
    fail "missing --gpg-key-id unexpectedly succeeded"
fi
echo "ok    missing --gpg-key-id refused"

# 4. Missing GPG secret key exits 69
rc=0
(cd "$TMP/project" && "$SCRIPT" --gpg-key-id DEADBEEF --pkg-name first-cli >/dev/null 2>&1) || rc=$?
[ "$rc" -eq 69 ] || fail "missing secret key exited $rc (expected 69)"
echo "ok    missing GPG secret key exits 69"

# 5. Missing Cargo.lock in a dist-workspace.toml member exits 69
mv "$TMP/project/second/Cargo.lock" "$TMP/project/second/Cargo.lock.bak"
rc=0
(cd "$TMP/project" && "$SCRIPT" --gpg-key-id "$FPR" --pkg-name first-cli >/dev/null 2>&1) || rc=$?
mv "$TMP/project/second/Cargo.lock.bak" "$TMP/project/second/Cargo.lock"
[ "$rc" -eq 69 ] || fail "missing member Cargo.lock exited $rc (expected 69)"
echo "ok    missing dist-workspace member Cargo.lock exits 69"

# 6. Multiple apps without --pkg-name fails clearly
out=""
if out="$(cd "$TMP/project" && "$SCRIPT" --gpg-key-id "$FPR" 2>&1)"; then
    fail "multi-app workspace without --pkg-name unexpectedly succeeded"
fi
printf '%s\n' "$out" | grep -q 'Several apps found' || fail "unexpected multi-app error: $out"
echo "ok    multi-app workspace requires --pkg-name"

# 7. Refuses APT_DIR=. in a dist-workspace.toml-only root
if (cd "$TMP/project" && APT_DIR=. "$SCRIPT" --no-push --gpg-key-id "$FPR" --pkg-name first-cli >/dev/null 2>&1); then
    fail "accepted dist-workspace.toml root as APT_DIR"
fi
[ ! -e "$TMP/project/.git" ] || fail "initialized Git in project root"
echo "ok    refuses project root as APT_DIR"

# 8. Publish first-cli -> Package: first (selects first/Cargo.toml, infers tag)
mkdir "$TMP/apt"
printf 'unrelated\n' > "$TMP/apt/unrelated.asc"
(cd "$TMP/project" && APT_DIR="$TMP/apt" "$SCRIPT" --gpg-key-id "$FPR" --pkg-name first-cli >/dev/null)
grep -qx 'first-cli first/Cargo.toml' "$STUB_LOG" || fail "wrong workspace manifest for first-cli"
grep -q -- '--tag=first-cli-v0.3.1' "$STUB_LOG" || fail "did not infer --tag=first-cli-v0.3.1"
cmp "$TMP/apt/first.asc" "$TMP/apt/first-cli.asc" || fail "stale crate key alias"
if git -C "$TMP/apt" cat-file -e HEAD:unrelated.asc 2>/dev/null; then
    fail "included unrelated .asc file"
fi
if git -C "$TMP/apt" cat-file -e HEAD:first-cli_0.3.1_amd64.deb 2>/dev/null; then
    fail "published duplicate package under old crate name"
fi
[ -f "$TMP/apt/pool/main/f/first/first_0.2.0-1_amd64.deb" ] || fail "legacy pool/ .deb not restored"
[ -f "$TMP/apt/first_0.3.1_amd64.deb" ] || fail "first amd64 .deb missing"
[ -f "$TMP/apt/first_0.3.1_arm64.deb" ] || fail "first arm64 .deb missing"
grep -q 'pool/main/f/first/first_0.2.0-1_amd64.deb' "$TMP/apt/README.md" || fail "README missing legacy pool/ .deb"
grep -q 'sudo apt install first$' "$TMP/apt/README.md" || fail "README missing sudo apt install first"
# Check deterministic gzip header (bytes 4..7 are mtime == 0).
python3 - "$TMP/apt/Packages.gz" <<'PY'
import pathlib, sys
hdr = pathlib.Path(sys.argv[1]).read_bytes()[:8]
assert hdr[4:8] == b"\x00\x00\x00\x00", f"non-zero gzip mtime: {hdr[4:8]!r}"
PY
gpg --batch --verify "$TMP/apt/InRelease" >/dev/null 2>&1 || fail "InRelease verification failed"
gpg --batch --verify "$TMP/apt/Release.gpg" "$TMP/apt/Release" >/dev/null 2>&1 || fail "Release.gpg verification failed"
[ "$(git -C "$TMP/apt" log -1 --format=%G?)" = "G" ] || fail "commit was not GPG-signed"
echo "ok    first-cli built, restored legacy .deb, indexed, signed, and pushed"

# 9. Publish second-app (ssh://git@host:2222/org/repo.git) into same repo
(cd "$TMP/project" && APT_DIR="$TMP/apt2" "$SCRIPT" --gpg-key-id "$FPR" --pkg-name second-app >/dev/null)
grep -qx 'second-app second/Cargo.toml' "$STUB_LOG" || fail "wrong workspace manifest for second-app"
grep -q -- '--tag=second-app-v0.7.2' "$STUB_LOG" || fail "did not infer --tag=second-app-v0.7.2"
grep -qx 'Origin: example-org' "$TMP/apt2/Release" || fail "wrong Origin parsed from ssh://...:2222 URL"
grep -q '^Package: first$' "$TMP/apt2/Packages" || fail "Packages missing first"
grep -q '^Version: 0.2.0-1$' "$TMP/apt2/Packages" || fail "Packages missing legacy first 0.2.0-1"
grep -q '^Package: second-app$' "$TMP/apt2/Packages" || fail "Packages missing second-app"
gpg --batch --verify "$TMP/apt2/InRelease" >/dev/null 2>&1 || fail "pass 2 InRelease failed"
echo "ok    second-app parsed ssh port URL and coexists with first"

# 10. --no-push commits locally without advancing origin/main
before_remote="$(git -C "$TMP/remote-apt.git" rev-parse main)"
(cd "$TMP/project" && APT_DIR="$TMP/apt3" "$SCRIPT" --no-push --gpg-key-id "$FPR" --pkg-name first-cli >/dev/null)
after_remote="$(git -C "$TMP/remote-apt.git" rev-parse main)"
[ "$before_remote" = "$after_remote" ] || fail "--no-push unexpectedly pushed to origin/main"
echo "ok    --no-push commits locally without pushing"

# 11. Single root Cargo.toml project with dist-workspace.toml members = ["cargo:."]
(cd "$TMP/single" && SINGLE_APP=1 APT_DIR="$TMP/apt4" "$SCRIPT" --no-push --gpg-key-id "$FPR" >/dev/null)
grep -qx 'solo-cli Cargo.toml' "$STUB_LOG" || fail "wrong manifest for root Cargo.toml project"
[ -f "$TMP/apt4/solo_1.0.0_amd64.deb" ] || fail "solo amd64 .deb missing"
[ -f "$TMP/apt4/solo.asc" ] || fail "solo.asc missing"
echo "ok    single root Cargo.toml project works with --no-push"

# 12. Fresh empty remote (no main branch yet), SCP git@host:org/repo URL,
#     non-GitHub PAGES_URL warning, explicit --tag, and NO_PUSH=1 env var
git init --bare -b main "$TMP/empty-remote.git" >/dev/null
warn_out="$(cd "$TMP/single" && \
    SINGLE_APP=1 \
    SCP_REPO_URL=1 \
    NO_PUSH=1 \
    REPO_URL="file://$TMP/empty-remote.git" \
    PAGES_URL="" \
    APT_DIR="$TMP/apt5" \
    "$SCRIPT" dist-apt --gpg-key-id="$FPR" --tag=custom-v1.0.0 2>&1 >/dev/null)"
grep -q 'Warning: PAGES_URL is unset, so assuming GitHub Pages, not git.example.net' <<EOF || fail "missing non-GitHub PAGES_URL warning: $warn_out"
$warn_out
EOF
grep -q -- '--tag=custom-v1.0.0' "$STUB_LOG" || fail "explicit --tag=custom-v1.0.0 not passed"
grep -qx 'Origin: scp-org' "$TMP/apt5/Release" || fail "wrong Origin parsed from git@host:org/repo.git"
[ "$(git -C "$TMP/apt5" log -1 --format=%G?)" = "G" ] || fail "empty-remote commit was not GPG-signed"
if git -C "$TMP/empty-remote.git" rev-parse --verify main >/dev/null 2>&1; then
    fail "NO_PUSH=1 unexpectedly pushed to empty remote"
fi
echo "ok    empty remote, SCP repo URL, --tag, dist-apt prefix, and NO_PUSH=1"

# 13. prefer_rustup_toolchain switches from Homebrew rustc to CARGO_HOME/bin
mkdir -p "$TMP/homebrew-bin" "$TMP/cargo-home/bin"
cat > "$TMP/homebrew-bin/rustc" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--print" ] && [ "${2:-}" = "sysroot" ]; then
    echo "/opt/homebrew/Cellar/rust/1.100.0"
    exit 0
fi
echo "rustc 1.100.0"
EOF
chmod +x "$TMP/homebrew-bin/rustc"
cp "$TMP/bin/rustc" "$TMP/cargo-home/bin/rustc"
cp "$TMP/bin/cargo" "$TMP/cargo-home/bin/cargo"
(cd "$TMP/single" && \
    PATH="$TMP/homebrew-bin:$PATH" \
    CARGO_HOME="$TMP/cargo-home" \
    SINGLE_APP=1 \
    NO_PUSH=1 \
    APT_DIR="$TMP/apt6" \
    "$SCRIPT" --gpg-key-id "$FPR" >/dev/null)
[ -f "$TMP/apt6/solo_1.0.0_amd64.deb" ] || fail "prefer_rustup_toolchain failed to switch to CARGO_HOME/bin"
echo "ok    prefer_rustup_toolchain switches from Homebrew rustc to CARGO_HOME/bin"

# 14. Full APT metadata integrity: Release SHA256/sizes, Packages.gz content,
#     and every Packages stanza's Filename/Size/SHA256 against files on disk
python3 - "$TMP/apt2" <<'PY'
import gzip, hashlib, pathlib, sys

root = pathlib.Path(sys.argv[1])
packages_raw = (root / "Packages").read_bytes()
packages_gz = (root / "Packages.gz").read_bytes()
assert gzip.decompress(packages_gz) == packages_raw, "Packages.gz content mismatch"

release_lines = (root / "Release").read_text().splitlines()
sha_idx = release_lines.index("SHA256:")
entries = {}
for line in release_lines[sha_idx + 1:]:
    if not line.startswith(" "):
        break
    digest, size_s, name = line.split()
    entries[name] = (digest, int(size_s))

assert set(entries) == {"Packages", "Packages.gz"}, f"unexpected Release entries: {entries}"
for name, (digest, size) in entries.items():
    data = (root / name).read_bytes()
    assert len(data) == size, f"size mismatch for {name}: {len(data)} != {size}"
    assert hashlib.sha256(data).hexdigest() == digest, f"sha256 mismatch for {name}"

stanzas = [s for s in packages_raw.decode().strip().split("\n\n") if s.strip()]
assert len(stanzas) >= 5, f"expected >= 5 package stanzas, got {len(stanzas)}"
html = (root / "index.html").read_text()
for stanza in stanzas:
    fields = dict(line.split(": ", 1) for line in stanza.splitlines() if ": " in line)
    rel = fields["Filename"].removeprefix("./")
    deb = root / rel
    assert deb.is_file(), f"missing deb referenced in Packages: {rel}"
    data = deb.read_bytes()
    assert len(data) == int(fields["Size"]), f"Size mismatch for {rel}"
    assert hashlib.sha256(data).hexdigest() == fields["SHA256"], f"SHA256 mismatch for {rel}"
    assert f'href="{rel}"' in html, f"index.html missing link to {rel}"
PY
echo "ok    Release, Packages, Packages.gz, and index.html integrity verified"

# 15. Default relative APT_DIR (target/apt) and reusing an existing APT_DIR
(cd "$TMP/single" && SINGLE_APP=1 NO_PUSH=1 "$SCRIPT" --gpg-key-id "$FPR" >/dev/null)
[ -d "$TMP/single/target/apt/.git" ] || fail "default target/apt was not initialized"
(cd "$TMP/single" && SINGLE_APP=1 NO_PUSH=1 "$SCRIPT" --gpg-key-id "$FPR" >/dev/null)
[ "$(git -C "$TMP/single/target/apt" log -1 --format=%G?)" = "G" ] || fail "rerun commit was not GPG-signed"
echo "ok    default relative target/apt works and succeeds on rerun"

# 16. Unreachable REPO_URL fails clearly without advancing anything
err_out=""
if err_out="$(cd "$TMP/single" && SINGLE_APP=1 NO_PUSH=1 REPO_URL="file://$TMP/does-not-exist.git" APT_DIR="$TMP/apt7" "$SCRIPT" --gpg-key-id "$FPR" 2>&1)"; then
    fail "unreachable REPO_URL unexpectedly succeeded"
fi
grep -q "Cannot read file://$TMP/does-not-exist.git" <<EOF || fail "unexpected unreachable remote error: $err_out"
$err_out
EOF
echo "ok    unreachable REPO_URL fails with clear error"
