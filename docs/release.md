# Release and recovery

For the maintainer who cuts releases and fixes them when they fail. The workflow is [`.github/workflows/release.yml`](../.github/workflows/release.yml); the scripts are in [`build/release/`](../build/release) and [`build/flatpak/`](../build/flatpak) (see [development.md](development.md#packaging) for what each one does). The pins are in [`build/release/release.conf`](../build/release/release.conf).

- [One-time setup](#one-time-setup)
- [Cutting a release](#cutting-a-release)
- [The job graph](#the-job-graph)
- [Artifacts and how to verify them](#artifacts-and-how-to-verify-them)
- [Sandbox permissions](#sandbox-permissions)
- [The signing key](#the-signing-key)
- [Draft, gh-pages, publish](#draft-gh-pages-publish)
- [Downgrade and old tags](#downgrade-and-old-tags)
- [Broken gh-pages](#broken-gh-pages)
- [Lost signing key](#lost-signing-key)
- [Re-running](#re-running)
- [Partial failures](#partial-failures)
- [How users get updates](#how-users-get-updates)
- [Bumping pins](#bumping-pins)
- [Testing the pipeline locally](#testing-the-pipeline-locally)

Exit codes of every release script: 0 ok or nothing to do, 1 usage or internal error, 2 validation (format, mismatch, missing file, checksum, structure), 3 refused by policy (downgrade, same tag with other content, Flatpak identity change), 4 signing or attestation (wrong key, a release file without a valid build attestation), 5 conflict on the remote or remote unreadable (lease lost, gh-pages missing, tag moved, several releases for one tag, Pages ahead of the release, gh-pages below the published release, GitHub answer missing or malformed).

## One-time setup

These are GitHub settings. Only the maintainer can change them, from the web page of the repository (or with `gh` under the maintainer's own login). The workflow cannot, and a task or an agent must not. Until they are done, the workflow still runs, but its protections are not in place.

| Setting | Where | Value |
| :--- | :--- | :--- |
| Environment `flatpak-signing` | Settings, Environments | Required reviewer: the maintainer. Deployment branches and tags: selected, tag rule `v*` and branch `main`. The release workflow checks the reviewer and the restriction before it signs (`check-signing-env`). |
| Signing key | the same environment | Secret `FLATPAK_GPG_PRIVATE_KEY`. Move it here with `gh secret set FLATPAK_GPG_PRIVATE_KEY --env flatpak-signing`. |
| Repository-level secret | Settings, Secrets and variables | Delete `FLATPAK_GPG_PRIVATE_KEY`. This also stops old runs, made before this workflow, from signing when they are re-run. |
| Tag ruleset | Settings, Rules | Target `refs/tags/v*`: restrict updates and deletions. A released tag can never be moved. |
| `main` ruleset | Settings, Rules | Pull request and CI required; the maintainer may bypass it (a direct push). Restrict deletion of `gh-pages` and `gh-pages-previous` too. |
| Actions approving pull requests | Settings, Actions, General | Turn off "Allow GitHub Actions to create and approve pull requests". |
| Immutable releases | Settings, General | Turn on. A published release can no longer get other files. |
| Pages | Settings, Pages | Deploy from `gh-pages`, root. Set it after the first run. |

`bootstrap_pages` is only for a repository without `gh-pages` (see [Broken gh-pages](#broken-gh-pages)). This one has had it since v1.5.1: the first stable tag builds on it, and `validate` refuses a bootstrap (exit 5).

## Cutting a release

The tag must point to a commit that is on `main`. `validate.sh` refuses anything else.

1. Bump the version to `X.Y.Z` (or `X.Y.Z-rc.N` for a candidate) with `build/release/version-bump.sh X.Y.Z NOTES`, on a branch with no other uncommitted change to these files. `NOTES` is a plain text file (no markup): the first line is the summary, every other line an item `- text`. The script refuses a version that is not above the current one and the newest release tag of this clone (run `git fetch --tags` first), and a new `<release>` without notes; a version that follows candidates of the same `X.Y.Z` replaces their entries and, when `NOTES` is left out, keeps their notes (a stable version drops the "Release candidate: " opening of the summary). It changes the three places the check compares with the tag, and never commits:

   | File | What |
   | :--- | :--- |
   | `Cargo.toml` | `[workspace.package] version`. Every crate must use `version.workspace = true`. |
   | `Cargo.lock` | Every `paleto-*` package at the same version. |
   | `data/io.github.the_beper.PaletoModkit.metainfo.xml` | A new first `<release version="X.Y.Z" date="YYYY-MM-DD">`. A candidate needs `type="development"`, a stable release must not have it. A stable release replaces the `<release>` entries of its own candidates: AppStream sorts `X.Y.Z-rc.N` above `X.Y.Z`, and CI's `appstreamcli validate` fails with `releases-not-in-order`. The items of its `<ul>` become the notes of the GitHub release (`build/release/release-notes.py`, with a "Full Changelog" link to the next older `<release>`); the `<p>` is only for software centers. |

2. Get it onto `main`, through a pull request or a direct push. CI runs on the push to `main` either way.
3. Tag the commit at the head of `main` and push the tag:

   ```bash
   git switch main && git pull
   git tag -a vX.Y.Z -m "Paleto Modkit X.Y.Z"
   git push origin vX.Y.Z
   ```

   `ci-gate` waits up to 30 minutes for the CI run of that commit (the push to `main`), so you can tag right after the push. Nothing is signed or published unless that run succeeded.

   The tag is `vMAJOR.MINOR.PATCH`, or `-rc.N` after it. Nothing else (`v1.6`, `v1.6.0-beta.1`) is accepted. A tag push is always a release.

   Push only the tag; never make the release on the GitHub web page ("Draft a new release", "Publish release"). The workflow makes it, with its files. A release published by hand has no files and, being immutable, can never get them: `validate` then stops ("published but incomplete"), and that tag can no longer be released. Cut the next version (`-rc.N+1`, or the next patch).
4. Watch the run. The builds take most of the time. When `sign-flatpak` waits, open the run and approve the deployment to `flatpak-signing`. It waits only after `check-flatpak` and `ci-gate` are green, so everything the key will sign has been checked by then. Check first that the run is yours and the tag is the one you pushed.
5. When `publish` ends, check the release page and `flatpak remote-info` as in [the next section](#artifacts-and-how-to-verify-them).

A release candidate becomes a GitHub prerelease. It never touches `gh-pages`, and its Flatpak repository is a fresh one of its own. A candidate uses the same Flatpak branch (`master`) as a stable release, so installing its bundle replaces a stable install of the app (inferred, not tried).

To try the builds without publishing, start the workflow by hand from `main` with the tag and `mode: build-only` (the default). The graph ends at `verify`.

A manual run checks out the tag and runs the scripts of that tag from `build/release/` and `build/flatpak/`, the folders the workflow on `main` names. Tags up to v1.9.2 keep them elsewhere (`packaging/` up to v1.9.0, then `build/` with other names), so every manual mode (`build-only`, `publish-flatpak`, the bootstrap of [Broken gh-pages](#broken-gh-pages)) fails in `validate` for them. A manual `release` run of a tag that predates the `ci-gate` and `attest` jobs (v1.9.1 and older) fails in them: that tag lacks their scripts.

## The job graph

Every job checks out the commit the tag points to. Nothing comes from `main`. Only `publish` can write to the repository.

| Job | Runs on | What it does | Secret or write access |
| :--- | :--- | :--- | :--- |
| `validate` | ubuntu-24.04 | Checks the tag, the versions in the three files, the submodule, the pins and the downgrade rules. Decides the plan: `build`, `publish` or `noop`. | none |
| `ci-gate` | ubuntu-24.04 | `ci-gate.sh`: waits, in parallel with the builds, for the CI run of the tagged commit (`ci.yml`, event push, branch `main`, the newest run of that commit) to succeed. A tag push waits up to 30 minutes; a manual `release` run looks once; `publish-flatpak` skips the wait and `build-only` the job. Exit codes: [Partial failures](#partial-failures). `sign-flatpak` and `publish` need it. | none (read-only token, `actions: read`) |
| `build-linux` | ubuntu-22.04 | `cargo test --locked`, then `build-release.sh`: tarball, AppImage and `.zsync`. Skipped in `publish-flatpak` mode. | none |
| `build-flatpak` | ubuntu-24.04 | `build-flatpak.sh` with `EXPORT_REPO=1`: the unsigned OSTree repository, in the pinned Flathub image. | none |
| `verify` | ubuntu-24.04 | `verify.sh builds`: structure and hashes of everything built; writes `release-manifest.txt`. | none |
| `check-signing-env` | ubuntu-24.04 | `check-env.sh`: fails unless the environment `flatpak-signing` exists with a required reviewer and deployments limited to selected branches and tags. A job that names a missing environment makes GitHub create it unprotected, so this runs in a job without `environment:`, in parallel with the builds; `prepare-flatpak`, `check-flatpak` and `sign-flatpak` need it. | none (read-only token) |
| `prepare-flatpak` | ubuntu-24.04 | Reads the build and `gh-pages` (the untrusted data), checks the version rules, adds the new unsigned commits on top of the published repository, makes the summary. `flatpak-prepared.txt` names the commit of every head, and its hash is the job output `prepared_sha256`. Refuses a published `repo/config` other than the four expected lines (exit 2). | none |
| `check-flatpak` | ubuntu-24.04 | Everything that is read before the key, on a machine that never sees it. Fetches and verifies `gh-pages` again and runs `sign-repo.sh --check-prepared`: mode, `repo/config`, refs, the content checksums of the app and Debug commits against `release-manifest.txt` from `verify`, and for every new commit its parent (the published head), ref binding, exactly the expected metadata keys, `xa.ref`, `xa.metadata` and `xa.installed-size` of the verified build, `xa.download-size` equal to the sum of the compressed sizes of the objects of its tree in the repository (not the build's: `build-commit-from` keeps the objects that `gh-pages` holds, which another build image may have compressed differently), no object of it bigger than its content plus 1/256 plus 8 KiB (padding in a compressed object changes no checksum, and clients download it), subject and body, absence of a detached signature and date (not before its parent, not more than an hour ahead). The other heads must be byte for byte the published ones, and so must every object file that `gh-pages` has too (an honest preparation only adds objects and prunes some). A release candidate is only checked against a repository of its own (`--fresh`), so it skips that comparison. It deletes the old summary files and static deltas. It requires the pin of `prepare-flatpak` on `flatpak-prepared.txt` and that every head is the commit that file names. Then it makes a tar of the checked repository from a plain tree (its own, not the preparation's) and a record, `flatpak-check-result.txt`, with the hash of the tar, the sign list and the base. The hash of the record and the id of the artifact are its job outputs. | none (read-only token) |
| `sign-flatpak` | ubuntu-24.04 | Needs `check-flatpak` and `ci-gate`, so the approval is asked for after the checks, not before. Downloads the artifact by the pinned id, then `--unpack`, a step of its own without the key and without ostree, gpg, flatpak, git or network: the hash of the record against the job output of `check-flatpak` and the one of `prepared.txt` against the job output of `prepare-flatpak`, the hashes of the tar and the sign list against the record, the sign list and the refs and commit objects in the tar against `prepared.txt` (every head: the SHA-256 of its commit object is its id; the list names only those commits, none has detached metadata of its own, and the detached metadata files are exactly the described ones), the member names of the tar (only `config`, `objects` named like an archive repository's, `refs` and an empty `tmp`: no summary, state or lock), the config; the tar is unpacked into an empty folder. Then `--sign` (the only step with the key) signs only the new heads and the summary, and fails if a head moved. With the key it reads the commit objects (`ostree gpg-sign`) and the config, refs and commit metadata (`flatpak build-update-repo --no-update-appstream`), and no file of the app. It builds nothing and makes no bundle. | environment `flatpak-signing` (approval) |
| `finish-flatpak` | ubuntu-24.04 | Verifies the signed repository with the public key only, on a machine that never held the key: config, the keys of the summary (an allowlist), the parents from `base.txt` of `check-flatpak`. With a published head to continue (not the first publication, not a release candidate) it makes the static delta from the published app commit to the new one, and tries it like a client with only the public key: in a scratch repository it pulls the published commit, then the new one with static deltas required; the result must be the verified build. The summary files and every other name of the repository must be unchanged, and exactly one delta and its index must exist. Builds the bundle. | none (read-only, no environment) |
| `attest` | ubuntu-24.04 | Needs `verify` and `finish-flatpak`. `verify.sh files` checks the release files (the three Linux files and the bundle) against `release-manifest.txt` and `flatpak-signed.txt`, which must be the pinned ones: hashes only, nothing is unpacked, and there is no ostree or gpg. Then `actions/attest` signs one build attestation whose subjects are those files. With nothing to upload (the signing job skipped the tag) it attests nothing. Not run in `publish-flatpak` mode, which uploads no release file. | `id-token: write` and `attestations: write`; no environment, no secret |
| `publish` | ubuntu-24.04 | Needs `finish-flatpak`, `ci-gate` and `attest`. `publish.sh`: the draft release with its files, then `gh attestation verify` for each of them (exit 4, draft kept, when one has no attestation of this workflow at this commit and ref), then `gh-pages`, then the release itself. One at a time (`concurrency: release-publish`). | `contents: write`, `attestations: read` |

Jobs that parse untrusted data (`verify`, `prepare-flatpak`, `check-flatpak`, `finish-flatpak`) run on other virtual machines than the one with the key. The one that signs only unpacks a tar that `check-flatpak` made and pinned. The Windows build is a slot for a later milestone.

Modes of a manual run:

| Mode | Does |
| :--- | :--- |
| `build-only` (default) | Builds and verifies. Publishes nothing. |
| `release` | The full release of an existing tag. |
| `publish-flatpak` | Only `gh-pages`, for the highest published release with all its files. No Linux build, the release is not touched. |

A manual run must start from `main`.

## Artifacts and how to verify them

A release has five files:

| File | What |
| :--- | :--- |
| `PaletoModkit-x86_64.tar.gz` | The tarball with `install.sh`. |
| `PaletoModkit-x86_64.AppImage` and `.zsync` | The AppImage and its update data. |
| `PaletoModkit-x86_64.flatpak` | The Flatpak bundle, signed with the repository key. |
| `SHA256SUMS` | The SHA-256 of the four files above, sorted. |

The files are built on GitHub's runners and are not byte-reproducible: a rebuild of the same tag is a new build, not the same one. Only the packing of the tarball is deterministic (sorted names, owner 0:0, mtime = commit time of the tag, `gzip -n`); the binaries inside it are not.

The run also keeps workflow artifacts for 14 days (30 for the Linux build). The ones to know when you debug a run:

| Artifact | Made by | What |
| :--- | :--- | :--- |
| `verified-<commit>` | `verify` | `release-manifest.txt`, the checksums every later check compares with. |
| `flatpak-prepared-<commit>` | `prepare-flatpak` | The unsigned repository with the new commits, and `flatpak-prepared.txt` (the commit of every head). `check-flatpak` runs `--check-prepared` on it; the job with the key never reads the repository. |
| `flatpak-checked-<commit>` | `check-flatpak` | The checked repository (a tar of the check job's own), `signlist` (the commits that may be signed), `prepared.txt` (a copy of `flatpak-prepared.txt`), `base.txt` (the mode and published heads that were checked) and `flatpak-check-result.txt` (the hash of the tar, `signlist` and `base.txt`). `sign-flatpak` unpacks the tar; `finish-flatpak` reads the records. |
| `flatpak-sign-result-<commit>` | `sign-flatpak` | The signed repository, the exported public key and `flatpak-sign-result.txt` (their hashes). `finish-flatpak` verifies it; kept one day only, because its summary was signed over the base of this run. |
| `flatpak-signed-<commit>` | `finish-flatpak` | The verified repository (with its static delta, if any) and the bundle. `publish` uploads from it. |

A run artifact can be replaced by a compromised job of the same run (it can read the run's token), while a job output cannot be changed by another job. So each file that goes from one job to the next is pinned by the hash of a record, which the job that made it writes as a job output; the next job gets it in an environment variable and exits 2, before it reads the file, if the hash is empty or differs.

| Record | Made by | Job output, variable | Checked by |
| :--- | :--- | :--- | :--- |
| `release-manifest.txt` | `verify` | `manifest_sha256`, `MANIFEST_SHA256` | `check-flatpak`, `finish-flatpak`, `attest` and `publish` (the Linux files) |
| `flatpak-prepared.txt` (the commit of every head) | `prepare-flatpak` | `prepared_sha256`, `PREPARED_SHA256` | `check-flatpak`, `sign-flatpak` (`--unpack`), `finish-flatpak` |
| `flatpak-check-result.txt` (the hashes of the checked tar, `signlist` and `base.txt`) | `check-flatpak` | `checked_sha256`, `CHECKED_SHA256`; also `checked_artifact_id` | `sign-flatpak` (`--unpack`), `finish-flatpak` |
| `flatpak-sign-result.txt` (the hashes of the signed repository and the public key) | `sign-flatpak` | `result_sha256`, `RESULT_SHA256` | `finish-flatpak` |
| `flatpak-signed.txt` (the hashes of the signed repository, the public key, the bundle and the superblock of the delta) | `finish-flatpak` | `signed_sha256`, `SIGNED_SHA256` | `attest`, `publish` |

`sign-flatpak` and `finish-flatpak` download the checked artifact by its id: an artifact of the same name uploaded later has another one. `flatpak-prepared.txt` is what ties the key to the preparation: `check-flatpak` alone, if compromised, cannot change what is signed. It can write any tar, list, description and record and pin them itself, but `--unpack` refuses a description other than the pinned one, a list that names another commit than the one the description names for that ref, a commit object whose SHA-256 is not its id and a ref that is not the described commit, a ref the description does not name, and detached metadata files (`.commitmeta`, `.commitmeta2`: the signatures of the published commits and what flatpak writes, which `flatpak build-update-repo` parses with the key) other than the ones it lists with their hashes. Content and metadata keys of the commits were checked by `check-flatpak` (honest run) against the manifest and `gh-pages`; a lie there needs `prepare-flatpak` compromised as well, and `finish-flatpak` verifies the signed repository against the same pin.

What is not closed: the signing machine still parses bytes of the check job before the key (the unzip of the artifact download, then `tar` listing the members and reading the headers), and a flaw in them, triggered by a crafted tar, is not stopped by the pins, which are only checked against files already unzipped. The check job alone controls those bytes, so exploiting such a flaw needs only a compromised `check-flatpak` (inferred; no such flaw is known). The checks above limit what the key signs, not what a flaw in a parser could do on the signing machine.

Releases after v1.9.1 have a build attestation for every file except `SHA256SUMS` (v1.9.1 and older have none). It is a statement, signed through Sigstore and stored by GitHub, that `release.yml` of this repository built a file with that hash in a run at the commit and ref it names: for a tag push, the tagged commit and the tag. The release itself is immutable and GitHub attests it too, but that attestation only proves the files are unchanged since publication, not which workflow made them. `publish` verifies each file against its attestation before the release becomes public.

A user checks a release like this:

```bash
sha256sum --strict -c SHA256SUMS
flatpak install --user PaletoModkit-x86_64.flatpak        # refuses a bundle whose signature does not verify
flatpak remote-info --log paletomodkit io.github.the_beper.PaletoModkit
gh attestation verify PaletoModkit-x86_64.AppImage --repo the-beper/PaletoModkit --source-ref refs/tags/vX.Y.Z \
  --cert-identity https://github.com/the-beper/PaletoModkit/.github/workflows/release.yml@refs/tags/vX.Y.Z   # built by the release workflow of the tag
gh release verify vX.Y.Z --repo the-beper/PaletoModkit                    # the release and its files are unchanged since publication
```

For a manual run the workflow file comes from `main`: put `refs/heads/main` in place of `refs/tags/vX.Y.Z` in both places. Without `--source-ref` and the exact `--cert-identity`, an attestation made by a modified `release.yml` dispatched from another branch would pass too.

`remote-info --log` lists the commits of the repository, newest first. Each is named `Paleto Modkit X.Y.Z (vX.Y.Z)` and its body says `source <commit>`, the commit of the tag. `https://the-beper.github.io/PaletoModkit/release.txt` records the tag, the source commit, the OSTree commits, the hash of `SHA256SUMS` and the key fingerprint of the repository.

## Sandbox permissions

The sandbox permissions are reviewed in one file, [`build/flatpak/permissions.txt`](../build/flatpak/permissions.txt): the `finish-args` with the reason for each, and the rule for changing them. The manifest's `finish-args` must equal it as a set: CI (`pins-test.sh`) and `validate.sh` check that. `verify.sh builds` checks that what the built app grants, in its `/metadata` and its `xa.metadata`, maps to exactly those entries; anything the check does not understand is refused. The freedesktop runtime adds no grant of its own today; a runtime that did would make `verify` refuse the build until the allowlist has it.

## The signing key

| | |
| :--- | :--- |
| Fingerprint | `FBC1FA631AD56F05322DB693320B3555C885070B` (the same as `FLATPAK_KEY_FPR` in `release.conf`) |
| Private key | Only in the secret `FLATPAK_GPG_PRIVATE_KEY` of the environment `flatpak-signing`, and in an offline backup of the maintainer. Never in the repository, never in the build jobs. |
| Public key | In `paleto-modkit.flatpakrepo` on GitHub Pages, which every user added the remote with. |

`sign-repo.sh --sign` imports the key into a private keyring in memory (`/dev/shm/paleto-gnupg.*`), stops with exit 4 if its fingerprint is not the pinned one, signs, and removes the keyring. An `always()` step runs `--cleanup`, which removes any keyring left over.

There is no rotation. Clients trust the key in the file they added the remote with, and the scripts refuse any other key (exit 3 in `--prepare` and `--check-prepared`, exit 4 in `--sign`). A new key means a new remote: see [Lost signing key](#lost-signing-key).

## Draft, gh-pages, publish

`publish.sh` always does the same three steps, in this order. After any failure it reads the remote again and continues, replaces or refuses.

1. **Draft release.** It creates a draft (no draft is public), uploads `SHA256SUMS` first and then the files, and checks name, size and SHA-256 of each asset. A draft with another build's `SHA256SUMS` is deleted and made again (the tag stays). The list of releases is a few seconds behind, so the script waits (`RELEASE_WAIT`, 60 s) until the new draft is listed, or the old one is gone, before it goes on.
2. **gh-pages** (stable tags only, and only if the published version is lower). It makes one new orphan commit with the signed repository, `release.txt` and the two remote files, and pushes it atomically with leases:

   ```text
   gh-pages            = the new commit
   gh-pages-previous   = the old gh-pages
   ```

   The `.flatpakrepo` and `.flatpakref` must be byte-identical to the published ones (exit 3 otherwise). Then it waits up to `PAGES_WAIT` (600 s) until the site serves this tag's `release.txt`, and `repo/summary` and `repo/summary.sig` byte for byte as in the pushed commit. Clients read those two files, and a CDN may serve older ones for a while.
3. **Publish.** `gh release edit --draft=false --latest` (a candidate: `--prerelease --latest=false`).

How to read a partial state:

| You see | It means | Next |
| :--- | :--- | :--- |
| A draft with some or all files, `gh-pages` still at the old version | The job stopped in step 1 or before the push. Nothing is public. | Re-run the `publish` job. |
| A complete draft, `gh-pages` at this tag, release still a draft | The job stopped in the wait or before the edit. Users of the Flatpak remote already get the update. | Re-run the `publish` job: it skips the push and publishes the draft. |
| Published release, `gh-pages` still old | Only `publish-flatpak` mode leaves this, or a hand edit. | Run the workflow in `publish-flatpak` mode for the tag. |
| `gh-pages` at this tag, no draft or another one | Pages is ahead of the release (exit 5). | See [Partial failures](#partial-failures). |

## Downgrade and old tags

The release is refused with exit 3, in `validate` and again in `publish`, when:

- a stable tag is lower than the highest published stable release, or than the version on `gh-pages`;
- a candidate is not above every published release and the version on `gh-pages`;
- the tag is already on `gh-pages` for another commit, or is published with other files than this build;
- the Flatpak id, branch or remote files would change.

A new stable version is refused with exit 5 when `gh-pages` has a lower version than the highest published stable release that has its files: a release is published only after its Pages, so `gh-pages` was rolled back (a signed but older state) or not updated. Restore it first ([Broken gh-pages](#broken-gh-pages)). It is refused the same way when `gh-pages` is gone and such a release exists (a new chain would not continue it). A release without the files (made by hand) does not count: whoever can make one can also push `gh-pages`. Candidates have no Pages.

The Flatpak history is a chain: each commit has the published one as parent, and an older commit on top would be refused by clients. The answer to a bad release is always a new, higher version. There is no rollback mode. A user can go back locally with `flatpak update --commit`.

Tag the same version again after a failure only if nothing was published. An equal tag with the same commit and a complete release is a no-op (`plan=noop`, exit 0).

## Broken gh-pages

Every release keeps the previous state in the branch `gh-pages-previous`. If `gh-pages` is damaged (it fails to clone, `release.txt` is unreadable, the exit codes 5 and 2 come from `pages.sh`):

1. Restore the backup, with a lease on what you saw. Use your own credentials, from a clone:

   ```bash
   git fetch origin gh-pages gh-pages-previous
   git push --force-with-lease=gh-pages:<broken-sha> origin origin/gh-pages-previous:gh-pages
   ```

2. Start the workflow by hand from `main`, with the highest published tag that has its files and `mode: publish-flatpak`. It signs the new version on top of the restored repository and pushes `gh-pages` again. The release itself is not touched. It is the only mode that runs while `gh-pages` is below the highest release. It does not wait for CI (`ci-gate` skips the check, since the CI run of an old commit may be gone): it signs the tag's commit again without a new CI check.

A refused `repo/config` (exit 2 in `prepare-flatpak` or `check-flatpak`) means someone changed the unsigned file on `gh-pages`: treat it as an incident, restore from `gh-pages-previous` the same way.

Bootstrap only if both branches are gone. Then run `publish-flatpak` for the highest published tag that has its files (any other tag is refused, exit 3) with `bootstrap_pages` ticked. `release` with `bootstrap_pages` is only for the very first release: it is refused (exit 5) while a published stable release with its files exists. It creates `gh-pages` from nothing, with the pinned key, and refuses to run if `gh-pages` exists. Users keep their remote: the files and the key are the same. Their next update starts a new history, which `flatpak update` takes as a plain update.

## Lost signing key

Treat it as an incident, not as a release.

| Case | What it means |
| :--- | :--- |
| Backup exists | Put the key back in the environment secret. Nothing else changes. |
| Key lost, no backup | Nothing can be signed with the published key, and the pipeline refuses any other (exit 4). |
| Key leaked | Remove the secret from the environment first, then proceed as for a lost key. Whoever has it can sign commits clients accept. |

With a new key the Flatpak repository is a new remote, because clients trust only the key they were given. The pipeline does not support that case today: it needs a change of `FLATPAK_KEY_FPR` and of the identity rules in `release.conf` and the scripts, in a reviewed pull request. Then:

1. Publish a notice (README, the release page, an issue) that says the old remote is dead.
2. Give users the new commands: remove the old remote, add the new `.flatpakrepo`, install again (see [installation.md](installation.md#flatpak)). User data in `~/.var/app/io.github.the_beper.PaletoModkit` is not touched.
3. Keep the release files (tarball, AppImage, bundle) as they are: their checksums do not depend on the repository key.

## Re-running

| Button | Use it when |
| :--- | :--- |
| Re-run failed jobs | A job failed for a cause outside the code (network, runner, timeout), or `attest` or `publish` stopped halfway. The artifacts of the same run are reused, so it is the same build. |
| Re-run all jobs | The remote changed since the signing: `gh-pages` moved ("run all jobs again", exit 5), or a run stayed behind another one. Everything is built, verified and signed again; it needs a new approval. |

Rules:

- `publish` runs one at a time (`release-publish` group). GitHub keeps only one pending run per group. When a third publication queues while one runs and one waits, the waiting one is cancelled. Its release stays a draft and `gh-pages` is untouched. Re-run it after the others have finished.
- `attest` can run again on its own: it signs the same hashes, a second attestation of a file does no harm, and it publishes nothing.
- Do not re-run a run made before this workflow (for example the one of v1.5.1). It uses an old workflow, and the repository-level secret is gone, so it cannot sign. If it somehow could, it would fail on the downgrade rules anyway.
- To build a published tag again, do not re-run it: a complete release is a no-op, and a different build of the same tag is refused (exit 3). Release a higher version.

## Partial failures

| State | Exit | What to do |
| :--- | :--- | :--- |
| `validate` fails on a version, date or submodule | 2 | Fix the file on `main`. The tag is wrong: if it was never published, delete it (the tag ruleset blocks this, so lift it for the moment) and tag again; else release a higher version. |
| `validate` says the tag is not on `main` | 2 | Merge to `main`, tag the merge commit. |
| A pin in `release.conf` is empty or malformed | 2 | Fix the pin ([Bumping pins](#bumping-pins)). |
| `ci-gate` fails | 2, 3 or 5 | Nothing was signed or published. 3: CI on the tagged commit failed or was cancelled; fix it and push, then delete the tag and tag the new commit as in the `validate` row above, or release a higher version. 2: no CI run exists for the commit on `main` (was it pushed there?). 5: CI was still running at the deadline, or GitHub could not be read; re-run the job when CI has ended. |
| A build job fails | - | Nothing later runs, the remote is unchanged. Re-run failed jobs, or fix and release a higher version. |
| `verify` fails (missing file, checksum, converter missing from the tarball) | 2 | The build is wrong, not the pipeline. Fix, release a higher version. |
| `check-signing-env` fails | 3 or 5 | 3: the environment is missing, has no required reviewer or does not limit deployments to selected branches and tags; fix it under Settings, Environments ([One-time setup](#one-time-setup)), then re-run failed jobs. 5: GitHub could not be read; check the job's token permissions (`contents: read`, `actions: read`), then re-run. Nothing was signed. |
| `sign-flatpak` not approved, or rejected | - | Nothing was published. Re-run the job and approve. |
| `check-flatpak` fails in `--check-prepared` (the pin of the preparation, mode, config, refs, names or entries of the archive, parents, bindings, metadata keys, sizes, objects, dates or checksums differ from `gh-pages` or the manifest; a skip that `gh-pages` does not confirm) | 2, 3 or 5 | The prepared repository is wrong. Nothing was signed, and the approval was never asked for. Re-run all jobs; if it repeats, release a higher version. |
| `sign-flatpak` fails in `--unpack` | 2 | The artifact is not what `check-flatpak` and `prepare-flatpak` pinned (a hash, the record, a member of the tar, a commit or ref that `flatpak-prepared.txt` does not name, config). Nothing was signed. Re-run all jobs; if it repeats, treat it as an incident. |
| `sign-flatpak` fails because a head moved | 2 | The repository changed between the unpack and the signing (`not the commit that was checked`). Nothing was published. Re-run all jobs. |
| `finish-flatpak` fails (signature, content, config, summary keys, parents or static delta do not verify) | 2 or 4 | Do not publish. Re-run all jobs; if it repeats, treat it as an incident. |
| `attest` fails | 2 or - | A release file or a record is not what the jobs before it pinned (a hash, a missing file), or the attestation could not be made. Nothing was published. Re-run failed jobs: `publish` then runs after it. If it repeats with the same hashes, treat it as an incident. |
| `sign-flatpak` fails on the key | 4 | The secret is empty or is not the pinned key. Put the right one in the environment, re-run failed jobs. |
| Draft partly uploaded | 1 or 5 | Re-run `publish`: it deletes wrong or incomplete assets and uploads the missing ones. |
| `publish` says a file has no valid build attestation | 4 | The draft stays and `gh-pages` is untouched. Re-run `attest`, then `publish`. The attestations may need a moment to become readable (inferred, not seen). If it fails again, the file is not the one the attest job signed: do not publish, treat it as an incident. |
| `gh-pages` changed since signing | 5 | Someone else wrote to it. Check why, then Re-run all jobs. Nothing was written. |
| Tag moved on the remote | 5 | A tag must never move. Find out who moved it; release a higher version. |
| Several releases for one tag | 5 | Delete the extra ones by hand (keep the right draft or the published one), re-run. |
| Pages wait timed out (the site does not serve this tag's `release.txt` or the pushed `repo/summary`) | 5 | The push worked but the site is slow or serves older files. The draft stays. Re-run `publish`. |
| Pages ahead of the release (gh-pages at the tag, draft missing or another build) | 5 | Do not push again. If the draft is missing and the build is the right one, re-run the original run's `publish`. Else the repository serves a build with no release: release a higher version. |
| Published but mismatched with the record | 3 | Do not re-run. Release a higher version. |
| `publish` says the signing job skipped a tag that `gh-pages` does not have | 5 | The record of the skip is not true; nothing was published. Re-run all jobs. |
| `validate` or `publish` says `gh-pages` is below the published release | 5 | Restore it ([Broken gh-pages](#broken-gh-pages)). |
| Publication cancelled while pending | - | The release is a draft. Re-run after the other runs finish. |

## How users get updates

`flatpak update` (or the software center) pulls the new commit from the remote and checks its signature and the signed summary. The new commit has the old one as its parent.

Each stable release after the first publication has one static delta, from the previous release's app commit to the new one. A client on the published head downloads it (about 3 MB for a release that changes the two Rust binaries, against about 21 MB of changed objects; measured on v1.5.1 to v1.6.0). A client on any older commit finds no delta from its commit and downloads the objects that changed (compressed files, not the ones it has). The first install downloads everything.

A delta carries the signature of its commit, so it is made after signing, by `finish-flatpak`, which never holds the key. The signed summary is not changed: it says `indexed-deltas`, so a client reads the unsigned index (`delta-indexes/`) and the superblock of the delta, and checks the signature of the commit inside it. Whoever can write to `gh-pages` can therefore break updates (inferred: the client falls back to objects or fails), but not forge one. `check-flatpak` deletes the deltas, indexes and summary files of the earlier releases and the summary is rebuilt each release: a client downloads the new subsummary whole (a few KB; inferred). `publish` accepts exactly that one delta and its index, with the superblock hash of `flatpak-signed.txt`, and no other.

`gh-pages` is replaced by one commit each release, so OSTree objects do not pile up in git history. Old OSTree commits are pruned to a depth of 3.

## The size of the repository and of `gh-pages`

Measured on v1.7.0 (2026-11-01) with pack experiments on the checkout:

| Part of the pack | Weight |
| :--- | :--- |
| `main` | 7 MB |
| `gh-pages` alone (with `main`) | 108 MB |
| `gh-pages` and `gh-pages-previous` together (with `main`) | 129 MB |

`gh-pages` is the store itself: a first install downloads about the same volume, and a release adds only the objects that changed (a ~3 MB delta for a release that changes the two Rust binaries, above). The extra weight beyond the live store is the rotation snapshot of [Broken gh-pages](#broken-gh-pages) (mostly byte-identical with `gh-pages`, 21 MB more in the pack) and, on a checkout that is a release or more old, specimen stores that no branch references any more (about 32 MB on the v1.7.0 checkout, older than the squash of the branch): `git reflog expire --expire-unreachable=now --all && git gc --prune=now` on the host drops those.

`publish` checks the size before anything is pushed: a `gh-pages` commit whose working tree weighs more than `PAGES_MB` (MB, default 150) is refused with exit 2. The working tree is what the site serves and what every clone carries, and the store grows by the objects a release touches, so a run that fails this check means something moved into the store that should not be there (usually a blob made by the build and exported with the repository): see what made the commit with `git ls-tree -r -l origin/gh-pages`, fix the cause, and sign and publish again. The budget is not a target: the store of v1.7.0 weighs about 102 MB.

## Bumping pins

All are bumped by hand, in a pull request, and then tried with `build-only` (see [Cutting a release](#cutting-a-release)). Actions are pinned to commit SHAs and updated by Dependabot.

| Pin | Where | Re-check |
| :--- | :--- | :--- |
| Runtime branch | `FLATPAK_RUNTIME` in `release.conf`, `runtime-version` in the manifest, the `freedesktop-<branch>` tag of `FLATPAK_IMAGE` | Change `FLATPAK_RUNTIME` and `runtime-version`, then the image tag and the three commits below. `validate.sh`, `build-flatpak.sh` and `pins-test.sh` refuse a mismatch. |
| Build image (digest) | `FLATPAK_IMAGE` in `release.conf` | `skopeo inspect --format '{{.Digest}}' docker://ghcr.io/flathub-infra/flatpak-github-actions:freedesktop-<FLATPAK_RUNTIME>` |
| Flathub SDK, Rust and .NET extensions | `SDK_COMMIT`, `RUST_EXT_COMMIT`, `DOTNET_EXT_COMMIT` | `flatpak remote-info --user --show-commit flathub org.freedesktop.Sdk//<FLATPAK_RUNTIME>` (use a throwaway `FLATPAK_USER_DIR`; the same for the `rust-stable` and `dotnet10` extension ids) |
| appimagetool | `APPIMAGETOOL_URL`, `APPIMAGETOOL_SHA256` | Download into an empty folder, run `sha256sum`; compare with the `digest` of `gh api repos/AppImage/appimagetool/releases/tags/<tag> --jq '.assets[] \| [.name,.digest]'` |
| AppImage runtime | `APPIMAGE_RUNTIME_URL`, `APPIMAGE_RUNTIME_SHA256` | The same, for `AppImage/type2-runtime`. appimagetool 1.9 or later fetches its own runtime unless given one, so it is pinned too. |
| Rust | `channel` in `rust-toolchain.toml` | Must equal the rustc of the `rust-stable` extension at `RUST_EXT_COMMIT`, so change `channel` and the commit in the same pull request. `build-flatpak.sh` stops when they differ and prints the extension's rustc. |
| .NET SDK | `DOTNET_VERSION` in `release.yml` | The same with `DOTNET_EXT_COMMIT` |

An empty or malformed hash or commit makes `validate.sh` stop with exit 2. `fetch-pinned.sh` stops with exit 2 when a download does not match its hash, and runs nothing it did not check. The Flatpak build updates the SDK to the pinned commits and checks them with `flatpak info --show-commit`. The Flatpak id (`io.github.the_beper.PaletoModkit`), the app branch `master` and the key fingerprint are not pins: do not change them.

## Testing the pipeline locally

| Test | Needs | Checks |
| :--- | :--- | :--- |
| `tarball-test.sh` | GNU tar, gzip | The tarball packing is deterministic. |
| `clean-dist-test.sh` | none | `build-release.sh` removes only what it makes from `dist/`. |
| `check-env-test.sh` | `jq` | The pre-flight check of the signing environment, on saved API answers and a stub of `gh`. |
| `pins-test.sh` | none | Runtime branch and sandbox permissions agree across `release.conf`, the manifest and the allowlist; `sign-flatpak` and `publish` need `ci-gate`; `publish` needs `attest`; `attest` has only attestation permissions; `rust-toolchain.toml` pins a full Rust version. Altered copies must fail. |
| `smoke-test-test.sh` | none | `smoke-test.sh` passes a good install tree and fails on each defect, with fake programs. |
| `simulate.sh`, `repo-test.sh` | `flatpak`, `ostree`, `gpg` (and `git`, `jq`, `tar`, `curl` for the first) | The whole pipeline, and signing with the real flatpak client. |

A test prints `SKIP` and exits 77 when a tool is missing. They use throwaway keys and folders, no network and no GitHub, and never touch your real Flatpak installation or home. In the simulation `RELEASE_SIM=1` makes the scripts refuse a remote, repository or site on GitHub.

```bash
sh build/release/tarball-test.sh     # the tarball packing is deterministic
sh build/clean-dist-test.sh          # the release build leaves foreign files in dist/ alone
sh build/release/check-env-test.sh   # the pre-flight check of the signing environment
sh build/smoke-test-test.sh          # the smoke test of the built programs, on fake programs
sh build/release/pins-test.sh        # runtime branch, sandbox permissions, Rust pin, CI gate and attest wiring
sh build/release/simulate.sh         # the whole pipeline against a local remote and a stub of gh
sh build/release/simulate.sh -l      # list the scenarios
sh build/release/simulate.sh <name>  # one scenario
sh build/flatpak/repo-test.sh        # signing, install, update and tampering with the real flatpak client
```

On a host without `ostree`, or with other versions of it and `flatpak` than the runner's, run `simulate.sh` and `repo-test.sh` in the image of `build/release/Containerfile` (Ubuntu 24.04 with the runner's packages, and dash as `sh`). The repository is mounted read-only; for `repo-test.sh`, replace `simulate.sh` in the last argument:

```bash
podman build -t paleto-release-test build/release
podman run --rm --security-opt label=disable -v "$PWD:/src:ro" -w /src paleto-release-test sh build/release/simulate.sh
```

`KEEP=1` keeps the scratch folder and `VERBOSE=1` prints the log of a failed scenario. The simulation uses synthetic build output, so it does not prove the container build or the real appimagetool. The repository test does not prove the build with the Flathub SDK, runtime dependencies, the HTTP serving of GitHub Pages (a local `http.server` stands in) or the software center. `build-only` runs on a real runner are the proof for the builds.
