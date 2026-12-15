# Development

- [Project layout](#project-layout)
- [Building](#building)
- [Tests](#tests)
- [Screenshots](#screenshots)
- [Trying a dev build](#trying-a-dev-build)
- [Checks against a real game](#checks-against-a-real-game)
- [Contributing](#contributing)
- [Packaging](#packaging)

## Project layout

A Cargo workspace, in Rust (edition 2024, Rust 1.98 or later):

| Crate | What it holds |
| :--- | :--- |
| [`crates/rpf`](../crates/rpf) | `paleto-rpf`: the RPF7 archive reader and editor, with raw, AES and NG encryption and nested archives; a save writes a new copy and renames it over the archive, which is only ever read. |
| [`crates/formats`](../crates/formats) | `paleto-formats`: the game's file formats: RSC7 resources, texture dictionaries (BCn decoding and encoding, DDS and PNG), PSO and resource metadata ↔ XML, text tables, audio containers, model meshes, collision, navmeshes and clip dictionaries. |
| [`crates/core`](../crates/core) | `paleto-core`: game install detection and keys, the `mods/` routing (`vfs`), the OIV engine, and the mod tools: Legacy → Enhanced conversion, add-on packs, the loader and session checks, snapshots, the Wine prefix (.NET for ScriptHookVDotNet mods, backups), the crash report and crash hunt, export and clean-up. |
| [`crates/gui`](../crates/gui) | `paleto-modkit`: the desktop app, built with egui and eframe (native Wayland, with its own drag and drop until winit supports it). |
| [`crates/cli`](../crates/cli) | `paleto-cli`: the `paleto` command-line tool. |

[`rust-toolchain.toml`](../rust-toolchain.toml) pins the compiler for development, CI and the release builds to the rustc of the Flatpak's Rust extension. rustup installs it on first use.

Next to them:

- [`tools/cwconv`](../tools/cwconv): `paleto-cwconv`, the Legacy → Enhanced converter. A small .NET program around CodeWalker.Core, from the [`third_party/codewalker`](../third_party/codewalker) git submodule; `paleto-core` runs it as a separate process (`src/convert.rs`).
- [`data/`](../data): desktop entry, AppStream metadata, MIME types and icons.
- [`build/`](../build): the build scripts and their tests: `flatpak/` (manifest, build, signing and publishing of the repository), `release/` (the release pipeline, its pins and its simulation), `ci/` (which CI jobs run, the docs link test).
- [`screenshots/`](../screenshots) and [`docs/images/`](images): the pictures of the README and of these pages.

## Building

```bash
git clone --recurse-submodules https://github.com/the-beper/PaletoModkit.git
cd paleto-modkit
cargo build --release              # target/release/paleto-modkit and paleto
./build/build-cwconv.sh            # target/cwconv/paleto-cwconv
```

`build-cwconv.sh` uses the .NET 10 SDK when it is installed, otherwise Microsoft's SDK container through podman. The converter is found at run time in `$PALETO_CWCONV`, in `../lib/paleto-modkit/cwconv/` next to the program (installed layout), in `cwconv/` next to it, or in `../cwconv/` (so `target/release/paleto` finds `target/cwconv/`).

## Tests

```bash
build/check.sh
```

`build/check.sh` runs the checks to make before a commit, in this order, and stops at the first failure:

1. the docs link test (`build/ci/docs-links-test.py`);
2. clippy;
3. `cargo test` with an empty home folder (see below);
4. the packaging tests that need no flatpak or ostree, and `build/dev-run-test.sh` (the sandbox of [`build/dev-run.sh`](#trying-a-dev-build), skipped where bubblewrap cannot create a user namespace);
5. `shellcheck`;
6. the desktop, AppStream and MIME file checks;
7. `cargo deny check`.

A step whose tool is not installed is skipped, and the end of the output lists what ran and what was skipped. CI runs these checks as separate jobs, and also `msrv`, `actionlint`, `zizmor` and the two tests that need `ostree`, `simulate.sh` and `repo-test.sh` ([release.md](release.md#testing-the-pipeline-locally) says how to run them in a container); keep `ci.yml` and `build/check.sh` in step.

The tests need no game files: they build small archives, packages and game folders of their own. The GUI tests drive the real app headless with `egui_kittest`, without a display or a compositor. Disk and archive reads run on worker threads (`Task::spawn_cancellable` in `crates/gui/src/task.rs`), so a test calls `settle` (step until `App::idle`) after opening or previewing something, never a fixed number of frames; `App::delay_loads` slows the reads down to test what shows meanwhile.

The tests must not depend on your computer either: on yours the app finds your installed game and cached keys, on CI there are none. `build/check.sh` runs them as CI does, with an empty home folder; by hand:

```bash
CARGO_HOME=~/.cargo RUSTUP_HOME=~/.rustup HOME=$(mktemp -d) cargo test
```

## Panics in the code

A `.unwrap()`, `expect()` or `panic!` reachable from the data the tool is given (a package, an archive, a game folder, a text file) would end a session that must survive bad input: diagnosing a crash, a long install. The policy in `crates/core`:

- Anything the data at hand shapes — a ZIP/OIV record, an XML node, a registry value — goes through `Result`, the module's own error type.
- `expect("why")` for non-local invariants an earlier step guarantees: a folder a `create` call above already made, a name that a path of parts cannot run out of, an `Option` created with `create: true` above.
- A bare `.unwrap()` only for what was built right there: a fixed-size slice of a local buffer, a path taken from a listing over the same folder it is stripped of, a map entry the lines before inserted, a guard that proved the `Some` a line above.

`crates/core/tests/policy.rs` keeps the count honest in `cargo test`: it counts the sites in the production code (test modules and `*_tests.rs` files aside) and fails on any `panic!(` in production code, and on a count over the cap (32; 29 on 2026-11-01). Raise the cap only with one justification per new site, in the pull request.

## Screenshots

The screenshots are rendered by tests from a real game install, and are skipped unless `PALETO_SCREENS` names the output folder. They run against a clean copy of the game, made of links to the game's own files in a temporary folder, so they never touch the real game folder and show none of your mods.

```bash
# README and AppStream screenshots (an Enhanced install when there is one, else Legacy)
PALETO_SCREENS=$PWD/screenshots cargo test --release -p paleto-modkit --test screens readme -- --nocapture

# docs/images (needs an Enhanced install; for the conversion dialogs, put a Legacy add-on
# pack at tmp/sppiccolo/dlc.rpf, a folder git ignores, and build target/cwconv)
PALETO_SCREENS=$PWD/docs/images cargo test --release -p paleto-modkit --test screens docs -- --nocapture

# Every menu and window, to review how they read (uses the installed game as it is, read-only)
PALETO_SCREENS=/tmp/tour cargo test -p paleto-modkit --test screens tour -- --nocapture
```

## Trying a dev build

```bash
build/dev-run.sh                    # the installed game, copied clean
build/dev-run.sh --fake             # a small synthetic game, no installed game needed
build/dev-run.sh --game DIR         # another game folder
build/dev-run.sh -- <app options>   # anything after the options goes to the app
```

The script builds the debug GUI (at low priority, on all but 4 cores; `PALETO_DEV_NO_BUILD=1` skips it) and runs it on the desktop's Wayland session inside a [bubblewrap](https://github.com/containers/bubblewrap) sandbox (the `bwrap` that comes with Flatpak). It is for trying a change by hand; the tests never need it.

| What | How |
| :--- | :--- |
| Filesystem | Read-only everywhere (`--ro-bind / /`) except the sandbox, so the kernel refuses (`EROFS`) the app's writes to the game's original files, to `~/.local/share/paleto` and to `~/.var/app`. `/tmp` and `/dev/shm` are private tmpfs; the rest of `/dev` is shared (graphics). |
| Sandbox | A folder in `/dev/shm` holding `HOME`, `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME`, `XDG_STATE_HOME` and `TMPDIR`. It is deleted when the app exits; the sandboxes of runs killed hard are deleted by the next run. `PALETO_DEV_SANDBOX_DIR=DIR` puts it in a folder on disk instead. |
| Game | Links to the original files, without the real `mods/` or tools (as the README screenshots do, `crates/gui/tests/screens.rs`), with an empty `mods/` of its own, at `$HOME/.local/share/Steam/steamapps/common/<name>` in the sandbox, where the app's detection finds it. The installed game is found as the app does (Steam libraries, `libraryfolders.vdf`; Enhanced before Legacy). `--fake` builds `update/update.rpf` and `x64a.rpf` with the `paleto` CLI, holding a few text and XML files. |
| Data | `keys.bin` and `magic.dat` are copied from the real data folder when it has them; settings start empty on every run. |
| Session | The real Wayland socket and session bus, so file dialogs go through the portal and the theme follows it. A desktop service the app asks over the bus (a portal, systemd) is not confined. |

Limits:

- Whatever the app saves outside the sandbox fails, an export to `~/Downloads` included.
- No Wine prefix features: Steam's `compatdata` is not in the sandbox.
- Editing an archive copies it into the sandbox's `mods/`: with a sandbox in RAM a multi-gigabyte archive can fill it, so use `PALETO_DEV_SANDBOX_DIR`.
- The app is one instance per session bus (`io.github.the_beper.PaletoModkit`): the script refuses to start while that name has an owner, the Flatpak included. It also refuses to run as root, without a Wayland session, and for a game folder under `/tmp` or `/dev`.

## Checks against a real game

Examples that read a whole game folder and check the formats against it; they change nothing:

```bash
cargo run --release -p paleto-rpf --example scan -- <game folder> <keys.bin>                # open every archive
cargo run --release -p paleto-formats --example scan_formats -- <game folder> [kinds…]      # metadata, text, audio, models round trips
cargo run --release -p paleto-formats --example scan_ytd -- <game folder> <keys.bin> [--rebuild] # every texture dictionary
cargo run --release -p paleto-rpf --example compare -- <keys.bin> <a.rpf> <b.rpf> [c.rpf]   # what differs between archives

PROJECT=cwxml ./build/build-cwconv.sh   # target/cwxml/paleto-cwxml (tools/cwxml, not shipped), for roundtrip_xml
cargo run --release -p paleto-formats --example roundtrip_xml -- <game folder> <N> [kinds…] [--keep] # every Nth model's XML export, imported by CodeWalker and compared
```

The keys are in `~/.local/share/paleto/keys.bin` once the app or `paleto setup` has prepared them. Each example's header describes it. `roundtrip` edits a copy of an archive in a work folder you give it.

## Contributing

Pull requests and issues are welcome; [CONTRIBUTING.md](../CONTRIBUTING.md) says what helps. Before sending a change:

- `build/check.sh` passes (see [Tests](#tests));
- the Rust code is formatted by hand, in one style (long lines, method chains on one line) that `rustfmt` does not reproduce: do not run `cargo fmt` over the tree, and match the code around your change;
- a change that users see comes with its test (the GUI tests are small and fast) and an update of the page of [docs/](.) that describes it.

## Packaging

| Script | What it does |
| :--- | :--- |
| `build/build-release.sh` | Builds the tarball (`PaletoModkit-x86_64.tar.gz`) and the AppImage (`PaletoModkit-x86_64.AppImage`, with its `.zsync`) in `dist/`, with `paleto-cwconv`, and `dist/linux-build.txt`. It first removes from `dist/` only what it makes (`clean-dist.sh`), so other files kept there stay. appimagetool and the AppImage runtime are downloaded by URL and SHA-256 from `build/release/release.conf` (`fetch-pinned.sh`) and hashed again before use; `EXPECT_VERSION` must match `Cargo.toml`. The tarball is packed by `reproducible_tar` (`lib.sh`: sorted names, owner 0:0, normalised modes, mtime = commit time of `HEAD` or `SOURCE_DATE_EPOCH`, `gzip -n`), so the same files give the same archive. It writes no checksum file: `SHA256SUMS` is made for the final files by `verify.sh`. Before packing it runs `smoke-test.sh` on the staged tarball folder and on the AppDir (with `LD_LIBRARY_PATH` as `AppRun` sets it), so a failed check stops the build. |
| `build/flatpak/build-flatpak.sh` | Builds `PaletoModkit-x86_64.flatpak` in `dist/` (or `OUT`), unsigned, with flatpak-builder in the Flathub build image (by digest) through rootless podman (docker or rootful podman only with `ALLOW_ROOTFUL=1`). It needs the network and about 15 GB; `WORK` sets where its cache lives (default `~/.cache/paleto-flatpak`), including the Flatpak installation of the SDK (`WORK/flatpak`, kept between builds: the image's own copy sits in overlay layers, where an update fails). The SDK and its extensions are updated to the commits pinned in `release.conf` and checked, and the Rust extension's rustc must be the version of `rust-toolchain.toml`. It refuses to run with `GPG_KEY_ID` or `GNUPGHOME` set: no key enters the container. `EXPORT_REPO=1` (release mode) also writes `flatpak-unsigned-repo.tar` and `flatpak-build.txt` and refuses an empty pin; `BUNDLE=0` skips the bundle. After `flatpak-builder` it runs `smoke-test.sh` on `/app` of the finished build with `flatpak build --runtime` (on the Platform runtime, not the SDK), before the repository is updated, so a failed check fails the build. |
| `build/flatpak/sign-repo.sh` | Signs the repository, outside the build, in steps run by different jobs: `--prepare` (no key) adds the new commits on top of the published ones and makes the summary; `--check-prepared` (no key, a job of its own) checks all of it again and hands over the checked repository as a pinned tar; `--unpack` (no key) unpacks that tar in the signing job, then `--sign` signs the commits and the summary with the key; `--finish` (no key) checks the result with the public key only, makes the static delta from the published head (when there is one) and tries it, and makes the bundle. The key comes in `FLATPAK_GPG_PRIVATE_KEY` and must be the one of `release.conf`. |
| `build/flatpak/publish-repo.sh` | Writes `paleto-modkit.flatpakrepo`, `.flatpakref` and the icon next to the signed repository, for GitHub Pages; it takes the public key file as its third argument and needs no keyring. |
| `build/release/release.conf` | The pins of the release: identity of the Flatpak, signing key fingerprint, the freedesktop runtime branch (`FLATPAK_RUNTIME`, the one place the build scripts read it from), build image digest, Flathub commits of the SDK, tool downloads with their hashes, the files of a release. |
| `build/release/lib.sh`, `validate.sh`, `verify.sh`, `pages.sh`, `publish.sh`, `release-notes.py`, and `build/fetch-pinned.sh` | The release pipeline: checks of the tag and the versions, of the runtime branch and the sandbox permissions, of the build outputs and of the signed repository; the release files the `attest` job signs; the published Flatpak repository; draft release (its notes from the metainfo), the build attestation of each file, gh-pages and publication, safe to run again. Exit codes: 0 ok, 1 usage, 2 validation, 3 refused by policy, 4 signing or attestation, 5 conflict on the remote or remote unreadable. A script that sources `lib.sh` first sets `BUILD` to the absolute `build/` folder, computed from its own location, and `lib.sh` refuses to load without it. |
| `build/release/ci-gate.sh` | Waits for the green CI run of the tagged commit (`ci-gate` job of the release workflow). `CI_WAIT` and `CI_POLL` set the wait. |
| `build/flatpak/permissions.txt` | The reviewed sandbox permissions with the reason for each: the manifest's `finish-args` and the built app's metadata must equal it ([release.md](release.md#sandbox-permissions)). |
| `build/release/pins-test.sh` | Checks on the real tree, with altered copies that must fail: runtime branch (`release.conf`, manifest, image tag), manifest `finish-args` against the allowlist, `ci-gate` required by `sign-flatpak` and `publish`, `attest` required by `publish` and limited to attestation permissions, a full Rust version (`X.Y.Z`) in `rust-toolchain.toml` (no flatpak or ostree needed). |
| `build/smoke-test.sh` | `smoke-test.sh DIR VERSION` starts what an install tree holds: `bin/paleto --version` must end in `VERSION`, `lib/paleto-modkit/cwconv/paleto-cwconv` without arguments must exit 2 with its usage line (the bundled .NET runtime starts), and `ldd bin/paleto-modkit` must show no `not found`. The tarball folder, `AppDir/usr` and the Flatpak's `/app` share that layout, so it takes no other options. Exit 2 when a check fails; `build/smoke-test-test.sh` tests it on fake programs (no build). |
| `build/release/simulate.sh` | Simulates the whole pipeline against a throwaway remote, a stub of `gh` and throwaway keys (needs `flatpak`, `ostree`, `gpg`, `jq`; no network). |
| `build/release/check-env.sh` | Pre-flight check of the signing environment: exit 3 unless `flatpak-signing` exists with a required reviewer and restricted deployment refs, exit 5 when GitHub cannot be read. The release workflow runs it in `check-signing-env`, a job without the environment; `build/release/check-env-test.sh` tests it. |
| `build/release/tarball-test.sh` | Tests `reproducible_tar`: a fixture tree packed twice with other file times, creation order and umask gives the same hash; another epoch or content does not (needs GNU tar; no network). |
| `build/clean-dist.sh` | Used by `build-release.sh`: removes from `dist/` the tarball, AppImage, `.zsync`, `linux-build.txt` and the two working folders, and nothing else; `build/clean-dist-test.sh` tests it (a foreign file, folder or link in `dist/` survives). |
| `build/release/version-bump.sh` | Sets the version of a release in `Cargo.toml`, `Cargo.lock` and the metainfo ([release.md](release.md#cutting-a-release)); `build/release/version-bump-test.sh` tests it. |
| `build/ci/changes.sh` | Says from the list of changed files (stdin) which CI jobs have work: `rust` (clippy, tests, MSRV build) and `release` (release scripts and their tests, desktop file checks, workflow lint). Documentation and repository files set neither; the build and release scripts and their tests, `release.conf`, `permissions.txt`, the manifest, `release.yml`, `dependabot.yml` (zizmor checks it), `tools/` and `third_party/` set `release`; anything else, and an empty list, sets both. `build/ci/changes-test.sh` tests it. |
| `build/ci/docs-links-test.py` | Checks the relative links, images and `#anchors` of the Markdown pages at the root and in `docs/` (Python 3.12 or later, standard library only); exits 1 and lists every broken one. |
| `build/dev-run.sh` | Builds the GUI and runs it in a throwaway sandbox for a hand test ([Trying a dev build](#trying-a-dev-build)); `build/dev-run-test.sh` tests it with a stub for the GUI. |
| `build/check.sh` | Runs the checks to run before a commit ([Tests](#tests)). |
| `build/install.sh` | Installs into `~/.local` (or `$PREFIX`) from a release tarball or from a source tree; `--uninstall` removes it. |
| `build/build-cwconv.sh` | Builds `paleto-cwconv`, self-contained. |
| `build/flatpak/cargo-sources.sh` | Generates `cargo-sources.json` from `Cargo.lock` with flatpak-cargo-generator, for offline Flatpak builds (`build-flatpak.sh` runs it). |
| `build/flatpak/nuget-sources.sh` | Generates `nuget-sources.json` for the converter with flatpak-dotnet-generator (`build-flatpak.sh` runs it too). |

`build/flatpak/io.github.the_beper.PaletoModkit.yml` is the Flatpak manifest; it builds from the working tree. To install what `build-flatpak.sh` made:

```bash
./build/flatpak/build-flatpak.sh
flatpak install --user dist/PaletoModkit-x86_64.flatpak
```

The release workflow (`.github/workflows/release.yml`) builds the tarball and the AppImage (on `ubuntu-22.04`, so the AppImage links an old glibc and carries `libxkbcommon-x11`, which winit loads when there is no Wayland session) and the Flatpak (on the runner itself, after freeing its disk: the build needs more room than a container job has) for each `v*` tag. The builds never see the signing key: it is only in the approved `sign-flatpak` job, and `publish` then makes the release and the `gh-pages` branch (served by GitHub Pages). The one-time setup, cutting a release, recovery and pin bumps are in [release.md](release.md).

Dependabot updates the GitHub Actions weekly; they are pinned to commit SHAs.

CI has no path filter on its triggers, because a skipped workflow leaves the required checks pending. Its four jobs are all required checks: they always run and report, and a pull request skips the steps it has no use for (`build/ci/changes.sh` sets `rust` and `release`, see the table above). On `main` each commit has its own concurrency group and is never cancelled; a pull request cancels its own older runs.

| Job | Runs | Notes |
| :--- | :--- | :--- |
| `check` | the docs link test on every run; clippy and `cargo test` with `rust` | With the Rust of `rust-toolchain.toml`. |
| `msrv` | `cargo check --locked --workspace --all-targets --all-features` with exactly the `rust-version` of `Cargo.toml`, with `rust` | The job sets it as `RUSTUP_TOOLCHAIN`, which overrides `rust-toolchain.toml`. That version is the minimum stated in [Project layout](#project-layout) and in [installation.md](installation.md). If code or a dependency needs a newer compiler, raise `rust-version` and those two pages together, or hold the change back. |
| `release-tooling` | with `release`: the packaging tests, the desktop, AppStream and MIME file checks, `pins-test.sh` (runtime branch, sandbox permissions, Rust pin, wiring of `ci-gate` and `attest`), `shellcheck`, `actionlint`, `zizmor --offline` (the workflows and `dependabot.yml`), `simulate.sh` and `repo-test.sh` | actionlint and zizmor are release binaries checked by SHA-256 (version and hash in `ci.yml`; Dependabot does not bump them). Run both locally before changing a workflow. |
| `deny` | `cargo deny check` (licences, advisories, sources; [`deny.toml`](../deny.toml)) on every run, and weekly on `main` | Advisories appear without any change here. A new dependency under another licence needs an entry in `deny.toml` and in [THIRD_PARTY.md](../THIRD_PARTY.md). |

Third-party code and data, and their licences, are listed in [THIRD_PARTY.md](../THIRD_PARTY.md).
