# cargo-dist-apt

Build a Rust project with `cargo dist`, then sign and publish a multi-version
Debian APT repository to a static Git host, such as GitHub Pages.

One command builds Linux binaries for `amd64` and `arm64`, packages them as
`.deb` files, keeps your older releases installable, signs the repository with
your GPG key, and pushes the result.

## Requirements

The script runs on Linux and macOS. On macOS, install GNU dpkg with
`brew install dpkg`. Packages built there get no automatic library dependencies;
see [Things to know](#things-to-know).

On Debian or Ubuntu:

```sh
sudo apt install git jq gzip gnupg dpkg-dev
```

With Rust installed through [rustup](https://rustup.rs):

```sh
cargo install cargo-dist cargo-zigbuild --locked
cargo install cargo-deb --locked
```

Also install [Zig](https://ziglang.org/download/), which `cargo-zigbuild` uses to
cross-compile. Git must be version 2.28 or later.

## One-time setup

1. **Create a GPG key**, if you don't have one, and note its ID:

   ```sh
   gpg --full-generate-key
   gpg --list-secret-keys --keyid-format=long
   ```

2. **Configure Git commit signing**, because the script runs `git commit -S`:

   ```sh
   git config --global user.signingkey YOUR_KEY_ID
   ```

3. **Create the APT repository** on your Git host. The default is a repository
   named `apt` in your organization or account. It can be empty.

4. **Turn on static hosting.** On GitHub, open the `apt` repository, then go to
   Settings, Pages, and deploy from the `main` branch, root folder. The branch
   appears there after your first publish.

5. **Set up your Rust project** with `cargo dist init`, and commit
   `Cargo.lock`. Fill in `description`, `license`, `repository`, and `authors` in
   `Cargo.toml`; `cargo deb` copies them into the package.

## Install

Copy the script to a directory on your `PATH`:

```sh
install -m 0755 bin/cargo-dist-apt ~/.cargo/bin/
```

## Usage

Run from the root of your Rust project. A repository with no root `Cargo.toml`
works too: the script finds the owning Cargo workspace among the `cargo:<dir>`
members listed in `dist-workspace.toml`.

```sh
cargo dist-apt [OPTIONS]    # when cargo-dist-apt is on your PATH
./cargo-dist-apt [OPTIONS]  # when it isn't
```

A successful run **pushes to the `main` branch of your APT repository** unless
you pass `--no-push` (or set `NO_PUSH=1`), which creates the signed commit in
`APT_DIR` without pushing. The next run discards an unpushed commit, so push it
yourself if you want to keep it.

## Options

| Option | Description |
| --- | --- |
| `-h`, `--help` | Show the help message, then exit. |
| `--gpg-key-id ID` | **Required** unless `GPG_KEY_ID` is set. GPG key ID, fingerprint, or email that signs the APT metadata. It must match exactly one secret key that can sign now. |
| `--git-org ORG` | Git organization or username. Default: `GIT_ORG`, then `GITHUB_ORG`, then the `repository` field in `Cargo.toml`. |
| `--pkg-name NAME` | Package to publish. Default: `PKG_NAME`, then the only app that `cargo dist plan` reports. |
| `--tag TAG` | Release tag passed to `cargo dist`, such as `v1.2.0` or `my-app-v1.2.0`. Default: `DIST_TAG`, then inferred by dist (or `<pkg>-v<version>` when several apps exist). |
| `--no-push` | Create the signed commit in `APT_DIR` without pushing to `origin/main`. |
| `--replace` | Allow new `.deb` contents under an already published file name. |
| `--` | End of options. |

Each option that takes a value accepts `--name value` or `--name=value`.

## Environment variables

| Variable | Description | Default |
| --- | --- | --- |
| `GPG_KEY_ID` | Same as `--gpg-key-id`. | None |
| `GIT_ORG` | Same as `--git-org`. | From `Cargo.toml` |
| `PKG_NAME` | Same as `--pkg-name`. | From `cargo dist plan` |
| `DIST_TAG` | Same as `--tag`. | Inferred by dist |
| `NO_PUSH` | `1`, `true`, or `yes` skips `git push` (same as `--no-push`); `0`, `false`, or `no` pushes. | `0` |
| `REPLACE` | Same values as `NO_PUSH`; same as `--replace`. | `0` |
| `APT_DIR` | Directory that holds the APT repository. Each run resets it to what is published. It must be empty, or made by an earlier run for the same `REPO_URL`. | `target/apt` |
| `GIT_HOST` | Git hosting domain. | From `Cargo.toml`, else `github.com` |
| `REPO_URL` | Git remote that receives the APT repository. | `git@GIT_HOST:GIT_ORG/apt.git` |
| `PAGES_URL` | Public URL where the APT repository is served. **Required** unless `REPO_URL` is `GIT_ORG/apt` on github.com. | `https://GIT_ORG.github.io/apt` |

## Examples

Detect the organization, package name, and version automatically:

```sh
cargo dist-apt --gpg-key-id 0E3153FD
```

Publish one app from a workspace:

```sh
cargo dist-apt --gpg-key-id 0E3153FD --tag my-tool-v1.2.0
```

Use a custom staging directory and a non-GitHub host:

```sh
APT_DIR=dist/apt \
REPO_URL=git@git.example.com:my-org/apt.git \
PAGES_URL=https://apt.example.com \
cargo dist-apt --gpg-key-id=0E3153FD --git-org=my-org
```

## What it does

1. Checks every prerequisite, including that the GPG key can sign, and lists
   what is missing.
2. Reads the package name and version from `cargo dist plan`.
3. Resets `APT_DIR` to the published history, and checks that the GPG signature
   and the signed Git commit work, before building.
4. Runs `cargo dist build` for `x86_64` and `aarch64` Linux, then packages those
   same binaries with `cargo deb --no-build`.
5. Exports your public key, and writes `README.md` and `index.html` with install
   instructions.
6. Writes `Packages`, `Packages.gz`, and `Release`, signs `Release` into
   `Release.gpg` and `InRelease`, and checks both against the published key.
7. Makes a signed commit and pushes it to `main` (unless `--no-push` or
   `NO_PUSH=1` is set).

## What gets published

| File | Purpose |
| --- | --- |
| `*.deb` | Every release of every package. |
| `Packages`, `Packages.gz` | Package index. |
| `Release`, `Release.gpg`, `InRelease` | Checksums of the index, and their signatures. |
| `<site>.asc` | Your public key, used by the install instructions. `<site>` comes from `PAGES_URL`, such as `my-org.github.io-apt`. |
| `<pkg>.asc` | The same key under the Debian package name. |
| `README.md`, `index.html` | Install instructions for your users. |
| `.nojekyll` | Stops GitHub Pages from processing the files. |

Your users install with the commands shown in the published `README.md` and
`index.html`.

## Things to know

- **Package names.** The Debian package name can differ from the Cargo name. For
  example, `my_app` becomes `my-app`, because Debian doesn't allow underscores,
  and `name` under `[package.metadata.deb]` sets it outright. The published
  files use the Debian name.
- **Dependencies.** `cargo deb` detects library dependencies only where
  `dpkg-shlibdeps` can find the target's libraries. For the cross-compiled
  architecture, and for both on macOS, the `Depends` field can be empty. To set
  it yourself, list the Debian packages in your project's `Cargo.toml`:

  ```toml
  [package.metadata.deb]
  depends = "libc6, zlib1g"  # replace with the packages your binary needs
  ```

  This list applies to both architectures and replaces automatic detection; to
  keep detection as well, add `$auto` to the list. Check the result with
  `dpkg-deb --field FILE.deb Depends`.
- **Signing keys.** `--gpg-key-id` signs the APT metadata. The Git commit is
  signed with whichever key Git is configured to use.
- **Changing or renewing your key.** Publish with the new key; every `.asc` file
  in the repository is updated. Existing users must download the key again by
  rerunning the install commands, so announce the change before the old key
  expires.
- **Republishing a version.** If a published `.deb` file would change, the run
  stops. Publish a new version, or pass `--replace`.
- **Removing a release.** Delete its `.deb` files from the APT repository, then
  publish again.
- **Several packages** can share one APT repository, and share one key file and
  one `.sources` file. The published instructions name only the most recently
  published package.
- **Upgrading from an earlier version of this script.** Delete your old
  `target/apt`. Users who set up the repository with a `<pkg>.sources` file keep
  working. The new instructions remove that file, because apt refuses two
  sources for one URL with different keys.
- **Size limits.** The repository grows with every release. GitHub rejects files
  over 100 MiB, and limits a Pages site to about 1 GB.

## Troubleshooting

| Message | What to do |
| --- | --- |
| `Missing dependencies:` | Install each item listed. The script exits with status 69. |
| `Rust std for ... lacks it` | A Rust installation other than rustup's is first on your `PATH`. Put `~/.cargo/bin` first. The script prefers `~/.cargo/bin` automatically when rustup is installed. |
| `Several apps found` | Add `--pkg-name NAME`, or `--tag NAME-vVERSION`. |
| `Could not detect GIT_ORG` | Add `--git-org ORG`, or set `repository` in `Cargo.toml`. |
| `Cannot read <url>` | Create the repository, and check your SSH access to it. |
| `usable GPG secret key` | The key is missing, expired, revoked, or can't sign. Check `gpg --list-secret-keys`. |
| `APT_DIR is not empty` | Delete the old staging directory, or choose an empty one. |
| `Set PAGES_URL` | Set `PAGES_URL` to the public URL of your APT repository. |
| `already published with different contents` | Publish a new version, or pass `--replace`. |
| `gpg: signing failed: Inappropriate ioctl for device` | Run `export GPG_TTY=$(tty)`, then try again. |

## Testing

Run the offline self-test suite (uses stubbed `cargo`/`rustc`/`zig`, an
ephemeral GPG key, and a local bare Git remote). It also needs `python3`, and
the lint step needs `shellcheck`:

```sh
sh -n bin/cargo-dist-apt
shellcheck bin/cargo-dist-apt tests/test-cargo-dist-apt.sh tests/e2e-apt.sh
tests/test-cargo-dist-apt.sh
```

`tests/e2e-apt.sh` uses the real build tools, then installs two packages with
`apt` by running the published instructions. It changes the system's apt setup,
so run it only in a disposable Debian or Ubuntu machine or container:

```sh
E2E_DISPOSABLE=1 tests/e2e-apt.sh
```
