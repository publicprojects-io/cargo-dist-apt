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
`APT_DIR` without pushing.

## Options

| Option | Description |
| --- | --- |
| `-h`, `--help` | Show the help message, then exit. |
| `--gpg-key-id ID` | **Required** unless `GPG_KEY_ID` is set. GPG key ID, fingerprint, or email that signs the APT metadata. |
| `--git-org ORG` | Git organization or username. Default: `GIT_ORG`, then `GITHUB_ORG`, then the `repository` field in `Cargo.toml`. |
| `--pkg-name NAME` | Package to publish. Default: `PKG_NAME`, then the only app that `cargo dist plan` reports. |
| `--tag TAG` | Release tag passed to `cargo dist`, such as `v1.2.0` or `my-app-v1.2.0`. Default: `DIST_TAG`, then inferred by dist (or `<pkg>-v<version>` when several apps exist). |
| `--no-push` | Create the signed commit in `APT_DIR` without pushing to `origin/main`. |
| `--` | End of options. |

Each option that takes a value accepts `--name value` or `--name=value`.

## Environment variables

| Variable | Description | Default |
| --- | --- | --- |
| `GPG_KEY_ID` | Same as `--gpg-key-id`. | None |
| `GIT_ORG` | Same as `--git-org`. | From `Cargo.toml` |
| `PKG_NAME` | Same as `--pkg-name`. | From `cargo dist plan` |
| `DIST_TAG` | Same as `--tag`. | Inferred by dist |
| `NO_PUSH` | Set to `1` to skip `git push` (same as `--no-push`). | `0` |
| `APT_DIR` | Where `.deb` files are built and staged. It becomes its own Git repository, so don't point it at your project. | `target/apt` |
| `GIT_HOST` | Git hosting domain. | From `Cargo.toml`, else `github.com` |
| `REPO_URL` | Git remote that receives the APT repository. | `git@GIT_HOST:GIT_ORG/apt.git` |
| `PAGES_URL` | Public URL where the APT repository is served. Set it if you don't use GitHub Pages. | `https://GIT_ORG.github.io/apt` |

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

1. Checks every prerequisite, including the GPG secret key, and lists everything
   missing before doing any work.
2. Reads the package name and version from `cargo dist plan`.
3. Runs `cargo dist build` for `x86_64` and `aarch64` Linux, then packages those
   same binaries with `cargo deb --no-build`.
4. Fetches the published history, and restores older `.deb` files.
5. Exports your public key, and writes `README.md` and `index.html` with install
   instructions.
6. Writes `Packages`, `Packages.gz`, and `Release`, then signs `Release` into
   `Release.gpg` and `InRelease`.
7. Makes a signed commit and pushes it to `main` (unless `--no-push` or
   `NO_PUSH=1` is set).

## What gets published

| File | Purpose |
| --- | --- |
| `*.deb` | Every release of every package. |
| `Packages`, `Packages.gz` | Package index. |
| `Release`, `Release.gpg`, `InRelease` | Checksums of the index, and their signatures. |
| `<pkg>.asc` | Your public key. `<pkg>` is the Debian package name. |
| `README.md`, `index.html` | Install instructions for your users. |
| `.nojekyll` | Stops GitHub Pages from processing the files. |

Your users install with the commands shown in the published `README.md` and
`index.html`.

## Things to know

- **Package names.** The Debian package name can differ from the Cargo name. For
  example, `my_app` becomes `my-app`, because Debian doesn't allow underscores,
  and `name` under `[package.metadata.deb]` sets it outright. The published
  files and instructions use the Debian name. If you already published
  `<crate>.asc`, it stays and is kept up to date.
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
- **Republishing a version** replaces its published `.deb` files. Prefer a new
  version number.
- **Staging directory.** Every `.deb` file in `APT_DIR` is published, including
  any left over from an earlier run that failed.
- **Several packages** can share one APT repository. The published instructions
  describe only the most recently published package.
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
| `gpg: signing failed: Inappropriate ioctl for device` | Run `export GPG_TTY=$(tty)`, then try again. |

## Testing

Run the offline self-test suite (uses stubbed `cargo`/`rustc`/`zig`, an
ephemeral GPG key, and a local bare Git remote):

```sh
sh -n bin/cargo-dist-apt
shellcheck bin/cargo-dist-apt tests/test-cargo-dist-apt.sh
tests/test-cargo-dist-apt.sh
```
