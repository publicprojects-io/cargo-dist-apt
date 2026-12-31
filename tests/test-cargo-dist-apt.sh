#!/bin/sh
# Offline self-test for bin/cargo-dist-apt.
#
# Uses stubbed cargo/rustc/zig, an ephemeral Ed25519 GPG key, and a local bare
# Git remote. Exercises real dpkg-deb, dpkg-scanpackages, gzip, gpg, and signed
# git commits (`git commit -S`).

# Variables are set inside subshells on purpose, so they apply to one run only
# shellcheck disable=SC2030,SC2031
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
printf -- '-----BEGIN PGP PUBLIC KEY BLOCK-----\nold\n-----END PGP PUBLIC KEY BLOCK-----\n' > "$TMP/seed/first-cli.asc"
printf 'unrelated\n' > "$TMP/seed/notes.asc"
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
        [ "${NO_CARGO_DIST:-0}" = "1" ] || echo "    dist"
        cat <<'LIST'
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
                for flag in --artifacts=local --target=x86_64-unknown-linux-gnu \
                    --target=aarch64-unknown-linux-gnu; do
                    case " $* " in
                        *" $flag "*) ;;
                        *) echo "stub: dist build lacks $flag" >&2; exit 67 ;;
                    esac
                done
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
        for flag in "--no-build" "--no-strip" "--profile dist"; do
            case " $* " in
                *" $flag "*) ;;
                *) echo "stub: deb lacks $flag" >&2; exit 68 ;;
            esac
        done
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
        python3 - "$out" "$deb_name" "$ver" "$arch" "${STUB_VARIANT:-}" <<'PY'
import gzip, io, pathlib, sys, tarfile
out_path, pkg, ver, arch, variant = sys.argv[1:]
ctrl = (
    f"Package: {pkg}\n"
    f"Version: {ver}\n"
    f"Architecture: {arch}\n"
    "Maintainer: Test <test@example.invalid>\n"
    "Section: utils\n"
    "Priority: optional\n"
    f"Description: stub{variant}\n"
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
# The key and sources files are named after PAGES_URL
KEY=example-org.github.io-apt.asc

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
(cd "$TMP/project" && APT_DIR="$TMP/apt" "$SCRIPT" --gpg-key-id "$FPR" --pkg-name first-cli >/dev/null)
grep -qx 'first-cli first/Cargo.toml' "$STUB_LOG" || fail "wrong workspace manifest for first-cli"
grep -q -- '--tag=first-cli-v0.3.1' "$STUB_LOG" || fail "did not infer --tag=first-cli-v0.3.1"
cmp "$TMP/apt/first.asc" "$TMP/apt/first-cli.asc" || fail "stale crate key alias"
[ "$(cat "$TMP/apt/notes.asc")" = "unrelated" ] || fail "overwrote an .asc file that is not a public key"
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
git clone -q "$REPO_URL" "$TMP/pushed1"
for f in .nojekyll README.md index.html Packages Packages.gz Release Release.gpg InRelease \
    first.asc "$KEY" first_0.3.1_amd64.deb first_0.3.1_arm64.deb; do
    cmp -s "$TMP/pushed1/$f" "$TMP/apt/$f" || fail "pushed repository lacks $f"
done
[ -z "$(git -C "$TMP/apt" status --porcelain)" ] || fail "staged files differ from the commit"
grep -qx "URIs: $PAGES_URL" "$TMP/pushed1/README.md" || fail "README has wrong URIs"
grep -qx "Signed-By: /etc/apt/keyrings/$KEY" "$TMP/pushed1/README.md" || fail "README has wrong Signed-By"
grep -qx "curl -fsSL $PAGES_URL/$KEY | sudo tee /etc/apt/keyrings/$KEY >/dev/null" \
    "$TMP/pushed1/README.md" || fail "README downloads the wrong key"
grep -q "cat &lt;&lt;SOURCES | sudo tee /etc/apt/sources.list.d/${KEY%.asc}.sources" \
    "$TMP/pushed1/index.html" || fail "index.html instructions are missing or unescaped"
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
(cd "$TMP/single" && \
    SINGLE_APP=1 \
    SCP_REPO_URL=1 \
    NO_PUSH=1 \
    REPO_URL="file://$TMP/empty-remote.git" \
    APT_DIR="$TMP/apt5" \
    "$SCRIPT" dist-apt --gpg-key-id="$FPR" --tag=custom-v1.0.0 >/dev/null)
grep -q -- '--tag=custom-v1.0.0' "$STUB_LOG" || fail "explicit --tag=custom-v1.0.0 not passed"
grep -qx 'Origin: scp-org' "$TMP/apt5/Release" || fail "wrong Origin parsed from git@host:org/repo.git"
[ "$(git -C "$TMP/apt5" log -1 --format=%G?)" = "G" ] || fail "empty-remote commit was not GPG-signed"
if git -C "$TMP/empty-remote.git" rev-parse --verify main >/dev/null 2>&1; then
    fail "NO_PUSH=1 unexpectedly pushed to empty remote"
fi
echo "ok    empty remote, SCP repo URL, --tag, dist-apt prefix, and NO_PUSH=1"

# 12b. A GitHub remote for the same organization needs no PAGES_URL. Git rewrites
#      the URL to a local repository, so nothing leaves the machine.
git init --bare -b main "$TMP/gh-remote.git" >/dev/null
(cd "$TMP/single" && unset PAGES_URL && \
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.file://$TMP/gh-remote.git.insteadOf" \
    GIT_CONFIG_VALUE_0="git@github.com:solo-org/apt.git" \
    SINGLE_APP=1 REPO_URL="git@github.com:solo-org/apt.git" APT_DIR="$TMP/apt5b" \
    "$SCRIPT" --gpg-key-id "$FPR" >/dev/null 2>&1)
git -C "$TMP/gh-remote.git" show main:README.md | grep -qx 'URIs: https://solo-org.github.io/apt' ||
    fail "did not default PAGES_URL for a GitHub remote"
echo "ok    PAGES_URL defaults to GitHub Pages for the organization's GitHub remote"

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
git clone -q "$REPO_URL" "$TMP/pushed2"
python3 - "$TMP/pushed2" <<'PY'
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
: >"$STUB_LOG"
err_out=""
if err_out="$(cd "$TMP/single" && SINGLE_APP=1 NO_PUSH=1 REPO_URL="file://$TMP/does-not-exist.git" APT_DIR="$TMP/apt7" "$SCRIPT" --gpg-key-id "$FPR" 2>&1)"; then
    fail "unreachable REPO_URL unexpectedly succeeded"
fi
grep -q "Cannot read file://$TMP/does-not-exist.git" <<EOF || fail "unexpected unreachable remote error: $err_out"
$err_out
EOF
[ ! -s "$STUB_LOG" ] || fail "built before checking REPO_URL"
echo "ok    unreachable REPO_URL fails before building"

###
# Regression tests. Each uses its own copy of the published repository.

fresh() {
    rm -rf "${TMP:?}/$1.git"
    git clone -q --bare "$TMP/remote-apt.git" "$TMP/$1.git"
    REPO_URL="file://$TMP/$1.git"
}
tip() { git -C "$TMP/$1.git" rev-parse main; }
apt_run() {
    d=$1
    shift
    (cd "$TMP/project" && APT_DIR="$d" "$SCRIPT" "$@") >"$TMP/out" 2>&1
}
new_key() {
    gpg --batch --passphrase "" --quick-generate-key "$1 <$1@example.invalid>" ed25519 sign "$2" >/dev/null 2>&1
    gpg --batch --with-colons --list-secret-keys "$1@example.invalid" | awk -F: '/^fpr:/ { print $10; exit }'
}
verifies() {
    gpg --batch --yes --dearmor -o "$TMP/ring.gpg" "$1" 2>/dev/null &&
        gpgv --keyring "$TMP/ring.gpg" "$2" >/dev/null 2>&1
}
ok() { echo "ok    $1"; }

# Two packages in one repository must give users one and the same setup
fresh r1
apt_run "$TMP/r1a" --gpg-key-id "$FPR" --pkg-name first-cli || fail "publish first: $(cat "$TMP/out")"
git -C "$TMP/r1.git" show main:README.md >"$TMP/readme-a"
apt_run "$TMP/r1b" --gpg-key-id "$FPR" --pkg-name second-app || fail "publish second: $(cat "$TMP/out")"
git -C "$TMP/r1.git" show main:README.md >"$TMP/readme-b"
[ "$(grep -E '^(URIs|Signed-By):' "$TMP/readme-a")" = "$(grep -E '^(URIs|Signed-By):' "$TMP/readme-b")" ] ||
    fail "two packages publish different apt sources"
grep -q "^grep -lxF 'URIs: $PAGES_URL' /etc/apt/sources.list.d/" "$TMP/readme-b" ||
    fail "instructions do not remove an earlier setup"
ok "packages in one repository share one Signed-By path"

# An expired key must stop the run, not be replaced by another key
fresh r2
before=$(tip r2)
expired=$(new_key expired seconds=2)
sleep 4
rc=0
apt_run "$TMP/r2a" --gpg-key-id "$expired" --pkg-name first-cli || rc=$?
[ "$rc" -eq 69 ] || fail "expired key exited $rc (expected 69)"
[ "$before" = "$(tip r2)" ] || fail "published with an expired key"
ok "expired signing key refused"

# Another person's key under the same email must not be published or guessed
fresh r3
mkdir -m 700 "$TMP/other"
GNUPGHOME="$TMP/other" gpg --batch --passphrase "" --quick-generate-key \
    "Other <apt-test@example.invalid>" ed25519 sign 1d >/dev/null 2>&1
GNUPGHOME="$TMP/other" gpg --batch --export | gpg --batch --import >/dev/null 2>&1
apt_run "$TMP/r3a" --gpg-key-id apt-test@example.invalid --pkg-name first-cli ||
    fail "publish by email: $(cat "$TMP/out")"
for f in "$KEY" first.asc first-cli.asc; do
    [ "$(gpg --show-keys --with-colons "$TMP/r3a/$f" | grep -c '^pub:')" -eq 1 ] ||
        fail "$f holds more than the signing key"
done
ok "only the signing key is exported"

# Several usable secret keys for one ID is ambiguous
new_key twin 1d >/dev/null
gpg --batch --passphrase "" --quick-generate-key "Twin Two <twin@example.invalid>" ed25519 sign 1d >/dev/null 2>&1
rc=0
apt_run "$TMP/r3b" --gpg-key-id twin@example.invalid --pkg-name first-cli || rc=$?
[ "$rc" -eq 69 ] || fail "ambiguous key ID exited $rc (expected 69)"
grep -q 'several match' "$TMP/out" || fail "unexpected ambiguous-key error: $(cat "$TMP/out")"
ok "ambiguous key ID refused"

# Packages removed from the remote stay removed, even with a reused APT_DIR
fresh r4
apt_run "$TMP/r4a" --gpg-key-id "$FPR" --pkg-name first-cli || fail "publish: $(cat "$TMP/out")"
git clone -q "$REPO_URL" "$TMP/r4c"
git -C "$TMP/r4c" rm -q first_0.3.1_arm64.deb
git -C "$TMP/r4c" commit -qm withdraw
git -C "$TMP/r4c" push -q origin main
: >"$TMP/r4a/leftover_1_amd64.deb"
apt_run "$TMP/r4a" --gpg-key-id "$FPR" --pkg-name second-app || fail "publish: $(cat "$TMP/out")"
for f in first_0.3.1_arm64.deb leftover_1_amd64.deb; do
    if git -C "$TMP/r4.git" cat-file -e "main:$f" 2>/dev/null; then
        fail "republished $f"
    fi
done
ok "reused APT_DIR publishes only published and new packages"

# New contents under a published name need --replace
fresh r5
apt_run "$TMP/r5a" --gpg-key-id "$FPR" --pkg-name first-cli || fail "publish: $(cat "$TMP/out")"
before=$(tip r5)
if (export STUB_VARIANT=changed; apt_run "$TMP/r5a" --gpg-key-id "$FPR" --pkg-name first-cli); then
    fail "replaced a published .deb without --replace"
fi
grep -q 'pass --replace' "$TMP/out" || fail "unexpected replace error: $(cat "$TMP/out")"
[ "$before" = "$(tip r5)" ] || fail "pushed despite refusing to replace"
(export STUB_VARIANT=changed; apt_run "$TMP/r5a" --gpg-key-id "$FPR" --pkg-name first-cli --replace) ||
    fail "--replace failed: $(cat "$TMP/out")"
git -C "$TMP/r5.git" show main:Packages | grep -q '^Description: stubchanged$' || fail "--replace kept the old .deb"
ok "replacing a published .deb needs --replace"

# A directory this script did not create is never touched, symlinked or not
fresh r6
git init -q -b main "$TMP/mono"
ln -s "$TMP/mono" "$TMP/link"
cp -R "$TMP/project" "$TMP/mono/app"
echo keep >"$TMP/mono/README.md"
if (cd "$TMP/link/app" && APT_DIR=.. "$SCRIPT" --no-push --gpg-key-id "$FPR" --pkg-name first-cli) \
    >"$TMP/out" 2>&1; then
    fail "accepted a symlinked Git top level as APT_DIR"
fi
[ "$(cat "$TMP/mono/README.md")" = keep ] || fail "overwrote the project README"
git init -q -b main "$TMP/site"
echo keep >"$TMP/site/README.md"
git -C "$TMP/site" remote add origin https://example.invalid/site.git
if apt_run "$TMP/site" --no-push --gpg-key-id "$FPR" --pkg-name first-cli; then
    fail "accepted an unrelated repository as APT_DIR"
fi
[ "$(cat "$TMP/site/README.md")" = keep ] || fail "overwrote an unrelated README"
[ "$(git -C "$TMP/site" remote get-url origin)" = https://example.invalid/site.git ] || fail "changed origin"
fresh r6b
apt_run "$TMP/r6b-dir" --no-push --gpg-key-id "$FPR" --pkg-name first-cli || fail "publish: $(cat "$TMP/out")"
fresh r6c
if apt_run "$TMP/r6b-dir" --gpg-key-id "$FPR" --pkg-name first-cli; then
    fail "reused an APT_DIR made for another remote"
fi
ok "refuses directories it did not make for this remote"

# A Git hook's environment must not redirect the cleanup into the project
fresh r7
git init -q -b main "$TMP/hooked"
echo keep >"$TMP/hooked/precious"
(export GIT_DIR="$TMP/hooked/.git" GIT_WORK_TREE="$TMP/hooked"
    apt_run "$TMP/r7a" --gpg-key-id "$FPR" --pkg-name first-cli) || fail "publish: $(cat "$TMP/out")"
[ -f "$TMP/hooked/precious" ] || fail "GIT_DIR redirected the cleanup"
ok "ignores GIT_DIR and GIT_WORK_TREE"

# Every spelling of "don't push" is honored, and nonsense stops the run
fresh r8
before=$(tip r8)
for value in true yes TRUE; do
    (export NO_PUSH="$value"; apt_run "$TMP/r8a" --gpg-key-id "$FPR" --pkg-name first-cli) ||
        fail "NO_PUSH=$value: $(cat "$TMP/out")"
done
if (export NO_PUSH=maybe; apt_run "$TMP/r8a" --gpg-key-id "$FPR" --pkg-name first-cli); then
    fail "NO_PUSH=maybe accepted"
fi
if apt_run "$TMP/r8a" --gpg-key-id "$FPR" --pkg-name first-cli --git-org --no-push; then
    fail "--git-org swallowed --no-push"
fi
[ "$before" = "$(tip r8)" ] || fail "pushed despite a request not to"
ok "NO_PUSH spellings and swallowed options never push"

# The public URL is never guessed for a remote that doesn't prove it
fresh r9
if (unset PAGES_URL; apt_run "$TMP/r9a" --no-push --gpg-key-id "$FPR" --pkg-name second-app); then
    fail "guessed PAGES_URL for a non-GitHub remote"
fi
grep -q 'Set PAGES_URL' "$TMP/out" || fail "unexpected PAGES_URL error: $(cat "$TMP/out")"
ok "PAGES_URL required for other hosts"

# After a key change, every published key file verifies the repository
fresh r10
rotated=$(new_key rotated 1d)
apt_run "$TMP/r10a" --gpg-key-id "$FPR" --pkg-name first-cli || fail "publish: $(cat "$TMP/out")"
apt_run "$TMP/r10b" --gpg-key-id "$rotated" --pkg-name second-app || fail "publish: $(cat "$TMP/out")"
git clone -q "$REPO_URL" "$TMP/r10c"
for f in "$KEY" first.asc first-cli.asc second-app.asc; do
    verifies "$TMP/r10c/$f" "$TMP/r10c/InRelease" || fail "$f does not verify InRelease"
done
ok "all published keys follow the signing key"

# Commit signing is checked before the build
fresh r11
: >"$STUB_LOG"
if (export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.signingkey GIT_CONFIG_VALUE_0=DEADBEEFDEADBEEF
    apt_run "$TMP/r11a" --gpg-key-id "$FPR" --pkg-name first-cli); then
    fail "published without a usable commit-signing key"
fi
[ ! -s "$STUB_LOG" ] || fail "built before checking commit signing"
ok "commit signing checked before building"

# Single-quoted dist-workspace.toml members
fresh r12
cp "$TMP/project/dist-workspace.toml" "$TMP/dist-workspace.bak"
printf "[workspace]\nmembers = ['cargo:first', 'cargo:second'] # 'cargo:no'\n" >"$TMP/project/dist-workspace.toml"
apt_run "$TMP/r12a" --no-push --gpg-key-id "$FPR" --pkg-name first-cli || fail "single quotes: $(cat "$TMP/out")"
cp "$TMP/dist-workspace.bak" "$TMP/project/dist-workspace.toml"
ok "single-quoted workspace members"

# `cargo install cargo-dist` provides `dist`, with no `cargo dist` subcommand
fresh r13
mkdir "$TMP/dist-only"
cat >"$TMP/dist-only/dist" <<'EOF'
#!/bin/sh
[ "${1:-}" != "--version" ] || { echo "cargo-dist 0.33.1"; exit 0; }
exec cargo dist "$@"
EOF
chmod +x "$TMP/dist-only/dist"
(export NO_CARGO_DIST=1 PATH="$TMP/dist-only:$PATH"
    apt_run "$TMP/r13a" --no-push --gpg-key-id "$FPR" --pkg-name first-cli) ||
    fail "dist without cargo dist: $(cat "$TMP/out")"
printf '#!/bin/sh\necho "some other dist 1.0"\n' >"$TMP/dist-only/dist"
rc=0
(export NO_CARGO_DIST=1 PATH="$TMP/dist-only:$PATH"
    apt_run "$TMP/r13b" --no-push --gpg-key-id "$FPR" --pkg-name first-cli) || rc=$?
[ "$rc" -eq 69 ] || fail "accepted an unrelated dist program (rc=$rc)"
ok "works with only the dist program, and ignores unrelated ones"
