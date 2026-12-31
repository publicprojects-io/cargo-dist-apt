#!/bin/sh
# End-to-end test with real tools: build a two-app workspace, publish both apps
# into one APT repository, then install each by running the published README's
# commands, as a user would.
#
# This changes the system's apt sources and installs packages, so it runs only
# when E2E_DISPOSABLE=1 marks the machine or container as disposable.
#
# Needs Debian or Ubuntu with sudo, plus the script's prerequisites.
set -eu

[ "${E2E_DISPOSABLE:-}" = "1" ] || {
    >&2 echo "Set E2E_DISPOSABLE=1 to run this on a disposable machine"
    exit 1
}

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/bin/cargo-dist-apt"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/e2e-apt.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
# apt reads file:// sources as an unprivileged user
chmod 755 "$TMP"

fail() {
    >&2 printf 'FAIL: %s\n' "$*"
    exit 1
}

export GNUPGHOME="$TMP/gnupg"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
mkdir -m 700 "$GNUPGHOME"

gpg --batch --passphrase "" --quick-generate-key \
    "E2E <e2e@example.invalid>" ed25519 sign 1d >/dev/null 2>&1
FPR="$(gpg --batch --with-colons --list-secret-keys | awk -F: '/^fpr:/ { print $10; exit }')"
cat >"$GIT_CONFIG_GLOBAL" <<EOF
[user]
    name = E2E
    email = e2e@example.invalid
    signingkey = $FPR
[gpg]
    program = gpg
[init]
    defaultBranch = main
EOF

# A workspace with two apps at different versions
mkdir -p "$TMP/project/crates/one/src" "$TMP/project/crates/two/src"
cd "$TMP/project"
cat >Cargo.toml <<'EOF'
[workspace]
members = ["crates/one", "crates/two"]
resolver = "2"

[profile.dist]
inherits = "release"
EOF
for app in one:0.1.0 two:0.2.0; do
    name=${app%:*}
    cat >"crates/$name/Cargo.toml" <<EOF
[package]
name = "e2e-$name"
version = "${app#*:}"
edition = "2021"
description = "cargo-dist-apt end-to-end fixture"
license = "MIT"
authors = ["E2E <e2e@example.invalid>"]
repository = "https://github.com/example-org/fixture"
EOF
    echo "fn main() { println!(\"e2e-$name\"); }" >"crates/$name/src/main.rs"
done
cat >dist-workspace.toml <<EOF
[workspace]
members = ["cargo:."]

[dist]
cargo-dist-version = "$({ cargo dist --version 2>/dev/null || dist --version; } | awk '{ print $2 }')"
installers = []
targets = ["x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu"]
EOF
echo target >.gitignore
cargo generate-lockfile
git init -q
git add -A
git -c commit.gpgsign=false commit -qm fixture

git init -q --bare -b main "$TMP/apt.git"
export REPO_URL="file://$TMP/apt.git"
export PAGES_URL="file://$TMP/site"

# Publish one app, then follow the published instructions
publish_and_install() {
    "$SCRIPT" --gpg-key-id "$FPR" --pkg-name "$1"

    rm -rf "$TMP/site"
    git clone -q "$REPO_URL" "$TMP/site"
    chmod -R a+rX "$TMP/site"

    awk '/^```sh$/ { run = 1; next } /^```$/ { run = 0 } run' "$TMP/site/README.md" |
        sed -e 's/^sudo apt update$/sudo apt-get update/' \
            -e 's/^sudo apt install /sudo apt-get install -y /' >"$TMP/install.sh"
    grep -q "^sudo apt-get install -y $1\$" "$TMP/install.sh" || fail "README lacks install command for $1"
    sh -eu "$TMP/install.sh"

    [ "$("$1")" = "$1" ] || fail "$1 was not installed"
}

# A setup left by an older release of the script, with a per-package key path
sudo install -d -m 0755 /etc/apt/keyrings
printf 'Types: deb\nURIs: %s\nSuites: ./\nSigned-By: /etc/apt/keyrings/old.asc\n' "$PAGES_URL" |
    sudo tee /etc/apt/sources.list.d/old.sources >/dev/null

publish_and_install e2e-one
publish_and_install e2e-two

[ ! -e /etc/apt/sources.list.d/old.sources ] || fail "the old setup was not removed"
# The log is ours, so it is right that the redirect runs without sudo
# shellcheck disable=SC2024
sudo apt-get update >"$TMP/update.log" 2>&1 || fail "apt-get update: $(cat "$TMP/update.log")"
if grep -E '^(W|E):' "$TMP/update.log"; then
    fail "apt-get update reported problems"
fi
echo "ok    both packages installed from one repository"
