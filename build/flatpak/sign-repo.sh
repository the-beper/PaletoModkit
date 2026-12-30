#!/bin/sh
# Signs the Flatpak repository, in steps that run in different jobs of the release workflow, so that the code that
# parses untrusted data (the build output, gh-pages) never runs where the key is. The key comes in
# FLATPAK_GPG_PRIVATE_KEY, in the environment of the --sign step only: never an argument, never a file outside a
# private temporary keyring that is deleted on exit.
#   sign-repo.sh --prepare --tag vX.Y.Z --commit SHA --manifest release-manifest.txt --unsigned flatpak-unsigned-repo.tar \
#                   (--site DIR [--bootstrap] | --fresh) --work DIR --out DIR      job prepare-flatpak, NO secret
#       Everything that reads untrusted data: the unsigned repository against the manifest and its structure, the
#       published repository (build/release/pages.sh fetch DIR) verified like a client does with the pinned
#       public key, the version rules, the base commits; then the new, UNSIGNED commits are added to a copy of
#       the published repository (parent chain) and its summary and appstream data are generated and old commits
#       pruned. Writes to --out: flatpak-prepared-repo.tar and flatpak-prepared.txt (what it is, the base, the
#       hash of the tar). --site: the tag must be above the published version (the same commit
#       again: nothing is signed, skip=1); --bootstrap: the first publication, DIR of --site is empty; --fresh: a
#       repository of its own (release candidates, tests). Refuses to run with the secret in the environment.
#   sign-repo.sh --check-prepared --tag vX.Y.Z --commit SHA --manifest release-manifest.txt --in DIR --work DIR --out DIR
#                   (--site DIR [--bootstrap] | --fresh) [--check-remote]
#                                                         job check-flatpak, NO secret (refuses to run with it)
#       DIR of --in is the --out of --prepare, which is no proof of anything (another job made it), and the --site is gh-pages
#       fetched again by this job (build/release/pages.sh fetch), so the base does not come from the preparation
#       either. Checks the hash of the tar against its description, that it is for this tag and commit, that its mode is
#       the one of the flags, and (--check-remote) that gh-pages is still at the base the preparation had; a skip=1 in the
#       description is believed only if this gh-pages has this tag and commit (exit 5), else it ends here; verifies the
#       published repository like --prepare does; unpacks the tar (member names, top-level entries and files of refs/ as
#       an honest repository has them, see check_repo_tar); checks its refs and its config (exactly the expected
#       one, see repo_config); deletes the old summary files and static deltas; compares the content checksums of the app and Debug commits
#       with release-manifest.txt, which the verify job made from the build output on its own; and checks every head that is
#       not the published one (the new commits): parent, ref binding, exactly the metadata keys of an honest run, xa.ref,
#       xa.metadata and xa.installed-size as the verified build had them, xa.download-size as the sum of the objects of the
#       repository (download_size), no object of the new commit bigger than its content allows (object_bound), subject and body,
#       no detached metadata, date; that the other heads are byte for byte the published ones; and that every object file that
#       gh-pages has too is byte for byte the published one (objects_kept; not with --fresh, which has no published repository).
#       A release candidate goes with --fresh and a stable release never does.
#       Everything the key will ever read is checked here. Writes to --out, for the signing job: flatpak-checked-repo.tar (the
#       checked repository, tarred by this job from a plain tree), signlist (the refs and commits that --sign may sign: the new
#       heads, as they are now), prepared.txt (the description of the preparation), base.txt (the mode, gh-pages and the published
#       heads that were checked) and flatpak-check-result.txt, which holds the hash of each of them (with skip=1 only prepared.txt
#       and the record). The hash of the record goes to GITHUB_OUTPUT as checked_sha256.
#   sign-repo.sh --unpack --tag vX.Y.Z --commit SHA --in DIR --work DIR     job sign-flatpak, first, NO secret (refuses to run with it)
#       DIR of --in is the --out of --check-prepared, a run artifact that a compromised job can replace. Reads nothing with ostree,
#       gpg, flatpak or git and uses no network. Exit 2 before it reads anything else unless the hash of
#       flatpak-check-result.txt is CHECKED_SHA256 (the job output of check-flatpak; empty is no pin) and the one of prepared.txt
#       is PREPARED_SHA256 (the job output of prepare-flatpak: the check job cannot change what the key signs); then: the record
#       is for this tag and commit, the tar and signlist have the hashes it records, signlist has only lines of a known ref and a
#       commit and each is the commit prepared.txt names, the tar has only config, objects (named as an archive repository names
#       them), refs and an empty tmp (no summary, state or lock), every head prepared.txt names is a commit object whose SHA-256
#       is its id and is the ref in the tar, no other ref is, the detached metadata files (.commitmeta, .commitmeta2) are exactly
#       those prepared.txt lists with their hashes, a commit to sign has none of its own; then the tar is unpacked into an empty
#       --work (extract_repo_tar: no link, no static delta) and its config is the expected one. This is a step of its own: the secret is in the environment
#       of the --sign step, where the children of the shell can read it.
#   sign-repo.sh --sign --tag vX.Y.Z --commit SHA --work DIR --out DIR     job sign-flatpak, the secret, and only it
#       DIR of --work is the one of --unpack. Imports the key into a private keyring in memory (/dev/shm), checks
#       that it is the pinned one, signs the commits of the list (ostree gpg-sign) and the summary and its index,
#       removes the keyring. Writes to --out flatpak-sign-result-repo.tar, flatpak-pubkey.gpg (exported from the
#       keyring) and flatpak-sign-result.txt. Nothing is unpacked, made or generated here: no commit, no appstream data, no
#       static delta. The residual surface, with the key at hand: ostree reading the commit objects to sign them and flatpak
#       build-update-repo reading the commit metadata of the refs to write the summary: no file of the app is read, parsed or
#       interpreted, and what it does read was checked by --check-prepared (config, commit metadata) or deleted (the old
#       summary files, deltas) before, on another machine.
#       NO STATIC DELTAS here: a delta embeds the signature of its commit, so it can only be made after the signing, and
#       making it with the key present would read every content object of the build with the key at hand. --finish makes it,
#       without the key (the signed summary says indexed-deltas, so it needs no change and no second signature).
#   sign-repo.sh --finish --tag vX.Y.Z --commit SHA --manifest release-manifest.txt --in DIR --checked DIR --work DIR --out DIR
#                                                              job finish-flatpak, NO secret, another machine
#       DIR of --in is the --out of --sign, DIR of --checked the --out of --check-prepared. Verifies the signed repository with
#       the public key only (the one exported from the signing keyring), that its config is the expected one and its summary has
#       only the expected keys, that it is the prepared one plus signatures, that every ref continues the published head of
#       base.txt (the record of the check job, not the description of the preparation or anything the signing job says), and
#       that its content is the verified build's. With a published head (site mode) it then makes the static delta from the
#       published app commit to the new one (app ref only; ostree static-delta generate and reindex) and tries it like a
#       client with only the public key: in a scratch repository it pulls the published commit, then the new one with static
#       deltas required, and the result must be fsck-clean and the verified build; the summary files and every other name of the
#       repository must be unchanged and the one delta and its one index the only ones (check_deltas). A first publication
#       and a repository of its own have none. Makes the bundle and writes to --out: flatpak-signed-repo.tar,
#       PaletoModkit-x86_64.flatpak, flatpak-pubkey.gpg, flatpak-signed.txt (with delta_superblock_sha256, empty without a delta;
#       with skip=1 only that file, when --prepare found the tag published).
#   sign-repo.sh --cleanup [--work DIR]   stops gpg agents and removes the temporary keyrings and the work
#                                            folder (run it in an "if: always()" step)
# Every file that goes from one job to the next is a run artifact, which a compromised job can replace, so each hop has a pin, the
# hash of a record that the job that made it wrote to GITHUB_OUTPUT (the environment variables below hold the pins, and a file is
# refused with exit 2, before it is read, if its pin is empty or differs). MANIFEST_SHA256: release-manifest.txt (verify), checked by
# --check-prepared and --finish. CHECKED_SHA256: flatpak-check-result.txt (check-flatpak), checked by --unpack and --finish; the record
# holds the hash of every other file of the --out of --check-prepared, and --finish checks prepared.txt and base.txt against it.
# RESULT_SHA256: flatpak-sign-result.txt (sign-flatpak, holds the hashes of the signed repository and the public key), checked by
# --finish. PREPARED_SHA256: flatpak-prepared.txt (prepare-flatpak, the description of the preparation, with the id of every head), checked by
# --check-prepared, --unpack and --finish. --finish writes signed_sha256 (the hash of flatpak-signed.txt) to GITHUB_OUTPUT for the publish job.
# The key must be the one of FLATPAK_KEY_FPR in release.conf and, with --site, the published one: no rotation.
# Temporary files go to $RUNNER_TEMP (else $TMPDIR, else /tmp). Exit codes: see lib.sh (4: signing).
set -eu
BUILD=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=/dev/null
. "$BUILD/release/lib.sh"
umask 077
{ set +x; } 2> /dev/null
TMPBASE=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
# Seconds a new commit may be dated ahead of this job's clock (clock skew): a signed commit from the future would block updates (inferred).
COMMIT_FUTURE_MARGIN=3600

[ $# -ge 1 ] || die 1 "usage: see the header of $0"
CMD=$1
shift
TAG="" COMMIT="" MANIFEST="" UNSIGNED="" SITE="" OUT="" IN="" CHK="" WORK="" BOOTSTRAP=0 FRESH=0 CHECK_REMOTE=0
while [ $# -gt 0 ]; do
    case $1 in
        --tag) TAG=${2:?}; shift 2 ;;
        --commit) COMMIT=${2:?}; shift 2 ;;
        --manifest) MANIFEST=${2:?}; shift 2 ;;
        --unsigned) UNSIGNED=${2:?}; shift 2 ;;
        --site) SITE=${2:?}; shift 2 ;;
        --bootstrap) BOOTSTRAP=1; shift ;;
        --fresh) FRESH=1; shift ;;
        --check-remote) CHECK_REMOTE=1; shift ;;
        --work) WORK=${2:?}; shift 2 ;;
        --in) IN=${2:?}; shift 2 ;;
        --checked) CHK=${2:?}; shift 2 ;;
        --out) OUT=${2:?}; shift 2 ;;
        *) die 1 "unknown argument $1" ;;
    esac
done
case $WORK in
    / | . | ..) die 1 "--work $WORK is not a work folder" ;;
esac
case $OUT in
    / | . | ..) die 1 "--out $OUT is not an output folder" ;;
esac

if [ "$CMD" = --cleanup ]; then
    for d in /dev/shm/paleto-gnupg.* "$TMPBASE"/gnupg.*; do
        [ -d "$d" ] || continue
        gpgconf --homedir "$d" --kill all > /dev/null 2>&1 || true
        rm -rf "$d"
    done
    [ -z "$WORK" ] || rm -rf "$WORK"
    exit 0
fi

[ -n "$WORK" ] || die 1 "--work is needed"
release_init
# --unpack reads nothing with these tools and must run without them
if [ "$CMD" != --unpack ]; then
    for c in flatpak ostree gpg; do command -v "$c" > /dev/null || die 1 "$c is needed"; done
fi
FPR=$(conf_hex FLATPAK_KEY_FPR 40 | tr 'a-f' 'A-F')
unset GNUPGHOME

# ---- the secret is in the environment of --sign and of nothing else ---------------------------------------------
case $CMD in
--prepare | --check-prepared | --unpack | --finish)
    [ -z "${FLATPAK_GPG_PRIVATE_KEY:-}" ] || die 1 "FLATPAK_GPG_PRIVATE_KEY is set: $CMD reads untrusted data and must run without the secret"
    ;;
esac

# ---- the published repository: --prepare and --check-prepared each read their own copy of gh-pages -------------------
check_site_flags() {
    [ -n "$SITE" ] || [ "$FRESH" = 1 ] || die 1 "give --site DIR or --fresh"
    [ -z "$SITE" ] || [ "$FRESH" = 0 ] || die 1 "--site and --fresh exclude each other"
    [ "$BOOTSTRAP" = 0 ] || [ -n "$SITE" ] || die 1 "--bootstrap goes with --site"
}

# site_state: what the flags and the fetched gh-pages say: MODE (fresh, bootstrap or site), BASE_PAGES, BASE_PREV and, for a
# site, PG_TAG and PG_COMMIT of the published version. Checks the files, not the signatures (site_verify).
site_state() {
    BASE_PAGES="" BASE_PREV="" PG_TAG="" PG_COMMIT="" MODE=fresh
    [ -n "$SITE" ] || return 0
    SITE=${SITE%/}
    [ -d "$SITE" ] && [ -f "$SITE.base" ] || die 2 "$SITE is not the output of pages.sh fetch"
    link=$(find "$SITE" -type l | head -n1)
    [ -z "$link" ] || die 2 "$SITE holds a symbolic link ($link)"
    BASE_PAGES=$(kv_get "$SITE.base" gh_pages)
    BASE_PREV=$(kv_get "$SITE.base" gh_pages_previous)
    if [ -z "$BASE_PAGES" ]; then
        [ "$BOOTSTRAP" = 1 ] || die 5 "gh-pages does not exist: --bootstrap is for the very first publication"
        MODE=bootstrap
    else
        [ "$BOOTSTRAP" = 0 ] || die 5 "gh-pages exists: --bootstrap is only for the very first publication"
        MODE=site
        if [ -L "$SITE/release.txt" ] || { [ -e "$SITE/release.txt" ] && [ ! -f "$SITE/release.txt" ]; }; then
            die 5 "release.txt of gh-pages is not a plain file"
        fi
        if [ -f "$SITE/release.txt" ]; then
            PG_TAG=$(kv_get "$SITE/release.txt" tag)
            PG_COMMIT=$(kv_get "$SITE/release.txt" source_commit)
        else
            subject=$(kv_get "$SITE.base" subject)
            PG_TAG=${subject#Flatpak repository for }
            PG_COMMIT=""
        fi
        semver_valid "$PG_TAG" || die 5 "cannot tell which version gh-pages has (tag '$PG_TAG')"
        [ -d "$SITE/repo/objects" ] || die 2 "$SITE has no OSTree repository"
        check_repo_config "$SITE/repo" || die 2 "the config of the published repository is not the expected one (docs/release.md, Broken gh-pages)"
    fi
}

# site_verify: for a site, the published repository must verify like a client does it, with exactly the pinned key, and be the
# one the record says. Sets BASE_APP and BASE_DEBUG and writes the published heads to $WORK/base.heads ("head REF COMMIT").
site_verify() {
    repo_key_file "$SITE/paleto-modkit.flatpakrepo" "$WORK/published.gpg"
    [ "$(pubkey_fpr "$WORK/published.gpg")" = "$FPR" ] || die 3 "the published key file does not hold exactly the key $FPR: a new key is not a release, see docs/release.md"
    verify_signed_repo "$SITE/repo" "$WORK/published.gpg" "$WORK/pg" "${PG_TAG#v}"
    BASE_APP=$(ostree --repo="$SITE/repo" rev-parse "$APP_REF")
    BASE_DEBUG=$(ostree --repo="$SITE/repo" rev-parse "$DEBUG_REF")
    if [ -f "$SITE/release.txt" ]; then
        [ "$BASE_APP" = "$(kv_get "$SITE/release.txt" ostree_app_commit)" ] || die 5 "the published app commit is not the one release.txt records"
        [ "$BASE_DEBUG" = "$(kv_get "$SITE/release.txt" ostree_debug_commit)" ] || die 5 "the published Debug commit is not the one release.txt records"
    fi
    : > "$WORK/base.heads"
    for ref in "$APP_REF" "$DEBUG_REF" appstream/x86_64 appstream2/x86_64; do
        repo_refs "$SITE/repo" | grep -qxF "$ref" || continue
        echo "head $ref $(ostree --repo="$SITE/repo" rev-parse "$ref")" >> "$WORK/base.heads"
    done
}

# ---- prepare ----------------------------------------------------------------------------------------------------
prepare() {
    [ -n "$TAG" ] && [ -n "$COMMIT" ] && [ -n "$MANIFEST" ] && [ -n "$UNSIGNED" ] && [ -n "$OUT" ] || die 1 "usage: see the header of $0"
    check_site_flags
    semver_valid "$TAG" || die 2 "$TAG is not a release tag"
    is_hex "$COMMIT" 40 || die 2 "$COMMIT is not a commit"
    VERSION=${TAG#v}
    if is_rc "$TAG" && [ -n "$SITE" ]; then die 3 "a release candidate never goes into the published repository: use --fresh"; fi
    rm -rf "$WORK" "$OUT"
    mkdir -p "$WORK" "$OUT"

    # What to sign: checked against what the verify job recorded.
    [ -f "$MANIFEST" ] && [ -f "$UNSIGNED" ] || die 2 "the manifest or the unsigned repository is missing"
    [ "$(kv_get "$MANIFEST" tag)" = "$TAG" ] && [ "$(kv_get "$MANIFEST" commit)" = "$COMMIT" ] || die 2 "the manifest is not for $TAG at $COMMIT"
    UNSIGNED_SHA=$(sha256_of "$UNSIGNED")
    [ "$UNSIGNED_SHA" = "$(kv_get "$MANIFEST" flatpak_unsigned_tar_sha256)" ] || die 2 "the unsigned repository is not the verified one"
    extract_repo_tar "$UNSIGNED" "$WORK/u" deltas
    check_unsigned_repo "$WORK/u/repo" "$VERSION"

    # The published state.
    BASE_APP="" BASE_DEBUG="" SKIP=0
    site_state
    if [ "$MODE" = site ]; then
        c=$(semver_cmp "$TAG" "$PG_TAG")
        if [ "$c" = -1 ]; then die 3 "$TAG is older than $PG_TAG, which is published"; fi
        if [ "$c" = 0 ]; then
            [ "$PG_COMMIT" = "$COMMIT" ] || die 3 "$TAG is published for the commit ${PG_COMMIT:-unknown}, not $COMMIT"
            SKIP=1
        else
            site_verify
        fi
    fi

    # The new commits, unsigned, on top of the published repository, with summary and appstream data.
    PREP_SHA="" PREP_APP="" PREP_DEBUG="" PREP_AS="" PREP_AS2="" PREP_META=""
    if [ "$SKIP" = 0 ]; then
        if [ "$MODE" = site ]; then
            cp -a "$SITE/repo" "$WORK/repo"
        else
            ostree --repo="$WORK/repo" init --mode=archive-z2 || die 2 "ostree init failed"
            repo_config > "$WORK/repo/config"
        fi
        flatpak build-commit-from --untrusted --src-repo="$WORK/u/repo" --no-update-summary \
            --subject="Paleto Modkit $VERSION ($TAG)" --body="source $COMMIT" "$WORK/repo" "$APP_REF" "$DEBUG_REF" > "$WORK/commit.log" 2>&1 || {
            sed 's/^/    /' "$WORK/commit.log" >&2
            die 2 "flatpak build-commit-from failed"
        }
        flatpak build-update-repo --prune --prune-depth=3 "$WORK/repo" > "$WORK/update.log" 2>&1 || {
            sed 's/^/    /' "$WORK/update.log" >&2
            die 2 "flatpak build-update-repo failed"
        }
        rm -rf "$WORK/repo/tmp"
        mkdir "$WORK/repo/tmp"
        PREP_META=$(commitmeta_dir "$WORK/repo")
        PREP_APP=$(ostree --repo="$WORK/repo" rev-parse "$APP_REF")
        PREP_DEBUG=$(ostree --repo="$WORK/repo" rev-parse "$DEBUG_REF")
        if repo_refs "$WORK/repo" | grep -qxF appstream/x86_64; then PREP_AS=$(ostree --repo="$WORK/repo" rev-parse appstream/x86_64); fi
        if repo_refs "$WORK/repo" | grep -qxF appstream2/x86_64; then PREP_AS2=$(ostree --repo="$WORK/repo" rev-parse appstream2/x86_64); fi
        if [ -n "$BASE_APP" ]; then
            [ "$(ostree --repo="$WORK/repo" rev-parse "$APP_REF^")" = "$BASE_APP" ] || die 2 "the new app commit does not continue the published one"
            [ "$(ostree --repo="$WORK/repo" rev-parse "$DEBUG_REF^")" = "$BASE_DEBUG" ] || die 2 "the new Debug commit does not continue the published one"
        fi
        [ "$(content_sum "$WORK/repo" "$APP_REF")" = "$(kv_get "$MANIFEST" flatpak_app_content)" ] || die 2 "the prepared app content is not the verified build"
        tar -C "$WORK" --owner=0 --group=0 --numeric-owner -cf "$OUT/flatpak-prepared-repo.tar" repo
        PREP_SHA=$(sha256_of "$OUT/flatpak-prepared-repo.tar")
    fi
    {
        echo "format=1"
        echo "tag=$TAG"
        echo "version=$VERSION"
        echo "commit=$COMMIT"
        echo "mode=$MODE"
        echo "skip=$SKIP"
        echo "base_gh_pages=$BASE_PAGES"
        echo "base_gh_pages_previous=$BASE_PREV"
        echo "base_app_commit=$BASE_APP"
        echo "base_debug_commit=$BASE_DEBUG"
        echo "unsigned_tar_sha256=$UNSIGNED_SHA"
        echo "prepared_tar_sha256=$PREP_SHA"
        echo "prepared_app_commit=$PREP_APP"
        echo "prepared_debug_commit=$PREP_DEBUG"
        echo "prepared_appstream_commit=$PREP_AS"
        echo "prepared_appstream2_commit=$PREP_AS2"
        printf '%s\n' "$PREP_META" | sed -n 's/^./commitmeta=&/p'
    } > "$OUT/flatpak-prepared.txt"
    job_output prepared_sha256 "$(sha256_of "$OUT/flatpak-prepared.txt")"
    if [ "$SKIP" = 1 ]; then echo "$TAG is already published for this commit: nothing to sign"; else echo "prepared $TAG ($MODE)"; fi
}

# base_head FILE REF: the published head of REF in a base record (flatpak-base.txt), empty if there is none.
base_head() { awk -v r="$2" '$1 == "head" && $2 == r { print $3; exit }' "$1"; }

# commitmeta_dir REPO: "objects/xx/yyyy.commitmeta[2] SHA-256" for every detached metadata file of REPO, sorted. flatpak build-update-repo
# parses the one of every head with the key at hand, so the description pins them all (ostree.gpgsigs of the published commits,
# xa.reachable and the sizes that flatpak writes), and --unpack accepts exactly this set.
commitmeta_dir() {
    (cd "$1" && find objects -type f \( -name '*.commitmeta' -o -name '*.commitmeta2' \) | LC_ALL=C sort | while read -r cm_f; do printf '%s %s\n' "$cm_f" "$(sha256_of "$cm_f")"; done)
}

# prepared_id FILE REF: the commit of REF that the description FILE names (empty if it names none)
prepared_id() {
    case $2 in
        "$APP_REF") pi_key=prepared_app_commit ;;
        "$DEBUG_REF") pi_key=prepared_debug_commit ;;
        appstream/x86_64) pi_key=prepared_appstream_commit ;;
        *) pi_key=prepared_appstream2_commit ;;
    esac
    kv_get "$1" "$pi_key"
}

# prepared_state FILE: reads the description of a prepared repository and checks it is for TAG and COMMIT
prepared_state() {
    P=$1
    [ -f "$P" ] || die 1 "$P is missing: run --prepare first"
    [ "$(kv_get "$P" format)" = 1 ] || die 2 "$P: unknown format"
    [ "$(kv_get "$P" tag)" = "$TAG" ] && [ "$(kv_get "$P" commit)" = "$COMMIT" ] || die 2 "$P is not for $TAG at $COMMIT"
    VERSION=$(kv_get "$P" version)
    [ "v$VERSION" = "$TAG" ] || die 2 "$P: version $VERSION is not $TAG"
    MODE=$(kv_get "$P" mode)
    SKIP=$(kv_get "$P" skip)
}

# ---- check-prepared: before the key exists, in a job of its own -----------------------------------------------------
# The prepared repository comes from another job: its description is no proof. What it holds is compared with the
# manifest of the verify job (which parsed the build output on its own) and with gh-pages as this job fetched it, and the
# refs and commits to sign are named. Everything the key will sign is checked here, so --sign parses nothing of the data,
# and the checked repository leaves this job as a tar of its own making, with a record whose hash is a job output.

# check_output: --out for the signing job and for --finish: the checked repository (tarred here, from the plain tree in $WORK, not the
# archive of the preparation), the sign list, the description and the base, and the record with the hash of each (all but the
# description and the record are absent on a skip). The tar must pass what --unpack will check of it.
check_output() {
    rm -rf "$OUT"
    mkdir -p "$OUT"
    co_tar="" co_base="" co_list=""
    cp "$WORK/prepared.txt" "$OUT/prepared.txt"
    if [ "$SKIP" = 0 ]; then
        # only what --unpack accepts: config, objects, refs and an empty tmp (ostree makes what else it needs)
        rm -rf "$WORK/repo/tmp" "$WORK/repo/state" "$WORK/repo/extensions" "$WORK/repo/.lock"
        mkdir "$WORK/repo/tmp"
        tar -C "$WORK" --owner=0 --group=0 --numeric-owner -cf "$OUT/flatpak-checked-repo.tar" repo
        tar_safe "$OUT/flatpak-checked-repo.tar" repo
        check_repo_tar "$OUT/flatpak-checked-repo.tar"
        check_signing_tar "$OUT/flatpak-checked-repo.tar"
        check_commitmeta "$OUT/flatpak-checked-repo.tar" "$WORK/prepared.txt"
        cp "$WORK/signlist" "$WORK/base.txt" "$OUT/"
        co_tar=$(sha256_of "$OUT/flatpak-checked-repo.tar")
        co_base=$(sha256_of "$OUT/base.txt")
        co_list=$(sha256_of "$OUT/signlist")
    fi
    {
        echo "format=1"
        echo "tag=$TAG"
        echo "version=$VERSION"
        echo "commit=$COMMIT"
        echo "mode=$MODE"
        echo "skip=$SKIP"
        echo "base_sha256=$co_base"
        echo "signlist_sha256=$co_list"
        echo "checked_tar_sha256=$co_tar"
    } > "$OUT/flatpak-check-result.txt"
    job_output checked_sha256 "$(sha256_of "$OUT/flatpak-check-result.txt")"
}

# check_new_commit REF COMMIT BASE [XA_SUM FROM_COMMIT]: a commit the key is about to sign (REPO is $WORK/repo, the published
# one $SITE/repo): it continues the published head of its ref, says it belongs to it, has exactly the metadata keys of an
# honest run and no detached metadata (the signature of --sign goes there), and is dated between the published head and a
# little after now. With XA_SUM and FROM_COMMIT (app and Debug, from the manifest of the verify job): xa.ref is the ref,
# xa.metadata and xa.installed-size are the build's (xa_sum), xa.from_commit is the build's commit, and xa.download-size is the
# sum of the objects in $WORK/repo (download_size), not the build's: build-commit-from keeps the objects that the published
# repository holds, which another build image may have compressed differently. Every object of the commit, with or without
# XA_SUM, is no bigger than its content allows (object_bound). The subject and body, which users see in
# "flatpak remote-info --log", are what --prepare passes to build-commit-from for app and Debug and what build-update-repo
# writes ("Update", no body) for the appstream commits. Not compared: the data of the appstream commits.
check_new_commit() {
    chain_ok "$WORK/repo" "$2" "$3" || die 2 "$1: the new commit $2 does not continue the published head ${3:-(there is none)}"
    [ "$(ostree --repo="$WORK/repo" show --print-metadata-key=ostree.ref-binding "$2" 2> /dev/null)" = "['$1']" ] || die 2 "$1: the new commit $2 is not bound to its own ref (ostree.ref-binding)"
    nc_col=$(ostree --repo="$WORK/repo" show --print-metadata-key=ostree.collection-binding "$2" 2> /dev/null || true)
    [ -z "$nc_col" ] || [ "$nc_col" = "''" ] || die 2 "$1: the new commit $2 is bound to a collection (ostree.collection-binding $nc_col)"
    [ ! -e "$WORK/repo/objects/$(printf '%s' "$2" | cut -c1-2)/$(printf '%s' "$2" | cut -c3-).commitmeta" ] || die 2 "$1: the new commit $2 has a detached metadata file (.commitmeta) already"
    nc_keys=$(commit_keys "$WORK/repo" "$2") || die 2 "$1: cannot read the metadata of $2"
    case $1 in appstream*) nc_want=$APPSTREAM_KEYS ;; *) nc_want=$APP_KEYS ;; esac
    printf '%s\n' "$nc_keys" | keys_are "$nc_want" || die 2 "$1: the new commit $2 has other metadata keys than $nc_want: $(printf '%s' "$nc_keys" | tr '\n' ' ')"
    if [ -n "${4:-}" ]; then
        [ "$(ostree --repo="$WORK/repo" show --print-metadata-key=xa.ref "$2" 2> /dev/null)" = "'$1'" ] || die 2 "$1: the new commit $2 has another xa.ref than its ref"
        [ "$(xa_sum "$WORK/repo" "$1")" = "$4" ] || die 2 "$1: xa.metadata or xa.installed-size of the new commit $2 are not the verified build's"
        nc_dl=$(download_size "$WORK/repo" "$2") || die 2 "$1: cannot work out the download size of the new commit $2"
        [ "$(ostree --repo="$WORK/repo" show --print-metadata-key=xa.download-size "$2" 2> /dev/null)" = "uint64 $nc_dl" ] || die 2 "$1: xa.download-size of the new commit $2 is not the $nc_dl bytes of its objects"
        [ "$(ostree --repo="$WORK/repo" show --print-metadata-key=xa.from_commit "$2" 2> /dev/null)" = "'$5'" ] || die 2 "$1: xa.from_commit of the new commit $2 is not the verified build's commit"
    fi
    nc_ob=$(object_bound "$WORK/repo" "$2") || die 2 "$1: an object of the new commit $2 is bigger than its content allows: ${nc_ob:-(cannot read the tree)}"
    nc_time=$(commit_time "$WORK/repo" "$2") || die 2 "$1: cannot read the date of $2"
    # (the part of "ostree show" after the header: the subject and the body, indented, then an empty line)
    ostree --repo="$WORK/repo" show "$2" 2> /dev/null | sed '1,/^$/d' > "$WORK/msg.got"
    case $1 in
        appstream*) printf '    Update\n\n' ;;
        *) printf '    Paleto Modkit %s (%s)\n\n    source %s\n\n' "$VERSION" "$TAG" "$COMMIT" ;;
    esac > "$WORK/msg.want"
    cmp -s "$WORK/msg.got" "$WORK/msg.want" || die 2 "$1: the subject or the body of the new commit $2 is not the expected one"
    [ "$nc_time" -le $((NOW + COMMIT_FUTURE_MARGIN)) ] || die 2 "$1: the new commit $2 is dated in the future"
    if [ -n "$3" ]; then
        nc_base=$(commit_time "$SITE/repo" "$3") || die 2 "$1: cannot read the date of the published $3"
        [ "$nc_time" -ge "$nc_base" ] || die 2 "$1: the new commit $2 is older than the published head $3"
    fi
}

check_prepared() {
    [ -n "$TAG" ] && [ -n "$COMMIT" ] && [ -n "$IN" ] && [ -n "$MANIFEST" ] && [ -n "$OUT" ] || die 1 "usage: see the header of $0"
    [ -f "$MANIFEST" ] || die 2 "$MANIFEST is missing"
    check_pinned "$MANIFEST" "${MANIFEST_SHA256:-}" "$MANIFEST"
    check_site_flags
    semver_valid "$TAG" || die 2 "$TAG is not a release tag"
    is_hex "$COMMIT" 40 || die 2 "$COMMIT is not a commit"
    # A release candidate has a repository of its own and a stable release never does (the sign job does not take the
    # validate job's word for which one this is).
    if is_rc "$TAG"; then [ "$FRESH" = 1 ] || die 3 "$TAG is a release candidate: it is checked with --fresh only"; else [ "$FRESH" = 0 ] || die 3 "$TAG is a stable release: --fresh is for release candidates"; fi
    [ -f "$IN/flatpak-prepared.txt" ] && [ ! -L "$IN/flatpak-prepared.txt" ] || die 2 "$IN/flatpak-prepared.txt is missing"
    check_pinned "$IN/flatpak-prepared.txt" "${PREPARED_SHA256:-}" "$IN/flatpak-prepared.txt"
    prepared_state "$IN/flatpak-prepared.txt"
    rm -rf "$WORK"
    mkdir -p "$WORK"
    cp "$IN/flatpak-prepared.txt" "$WORK/prepared.txt"
    if [ "$SKIP" = 1 ]; then
        # The preparation says the tag is published: gh-pages, as this job fetched it, must say it too.
        site_state
        [ "$MODE" = site ] && [ "$PG_TAG" = "$TAG" ] && [ "$PG_COMMIT" = "$COMMIT" ] || die 5 "the preparation says $TAG is on gh-pages for this commit, but gh-pages has ${PG_TAG:-no version} at ${PG_COMMIT:-an unknown commit}"
        check_output
        echo "nothing to sign"
        return 0
    fi
    [ -f "$MANIFEST" ] || die 2 "$MANIFEST is missing"
    [ "$(kv_get "$MANIFEST" tag)" = "$TAG" ] && [ "$(kv_get "$MANIFEST" commit)" = "$COMMIT" ] || die 2 "the manifest is not for $TAG at $COMMIT"
    [ "$(kv_get "$MANIFEST" flatpak_unsigned_tar_sha256)" = "$(kv_get "$IN/flatpak-prepared.txt" unsigned_tar_sha256)" ] || die 2 "the prepared repository does not come from the verified build"
    [ -f "$IN/flatpak-prepared-repo.tar" ] && [ ! -L "$IN/flatpak-prepared-repo.tar" ] || die 2 "$IN/flatpak-prepared-repo.tar is missing"
    [ "$(sha256_of "$IN/flatpak-prepared-repo.tar")" = "$(kv_get "$IN/flatpak-prepared.txt" prepared_tar_sha256)" ] || die 2 "the prepared repository is not the one that was described"
    # The mode and the base come from the flags and from gh-pages as fetched by this job, not from the description.
    prepared_mode=$MODE
    site_state
    [ "$MODE" = "$prepared_mode" ] || die 2 "the prepared repository was made for mode $prepared_mode, this run is $MODE"
    [ "$BASE_PAGES" = "$(kv_get "$IN/flatpak-prepared.txt" base_gh_pages)" ] || die 5 "gh-pages is not at the base the preparation had: run all jobs again"
    if [ "$CHECK_REMOTE" = 1 ] && [ "$MODE" != fresh ]; then
        [ "$(remote_head gh-pages)" = "$BASE_PAGES" ] || die 5 "gh-pages is not at the base the preparation had: run all jobs again"
    fi
    : > "$WORK/base.heads"
    if [ "$MODE" = site ]; then site_verify; fi
    extract_repo_tar "$IN/flatpak-prepared-repo.tar" "$WORK/x" deltas
    mv "$WORK/x/repo" "$WORK/repo"
    rm -rf "$WORK/x"
    check_refs "$WORK/repo"
    check_repo_config "$WORK/repo" || die 2 "the config of the prepared repository is not the expected one"
    # The signed summary is built from checked inputs only: not from the summary and the subsummaries of the preparation, and
    # not from static deltas (the summary would list a delta that leads to a commit with no signature in it, which clients
    # cannot use; those of the base lead to commits older than the heads, so nothing is lost).
    rm -rf "$WORK/repo/summary" "$WORK/repo/summary.sig" "$WORK/repo/summary.idx" "$WORK/repo/summary.idx.sig" "$WORK/repo/summaries" \
        "$WORK/repo/deltas" "$WORK/repo/delta-indexes" "$WORK/repo/tmp"
    mkdir "$WORK/repo/tmp"
    # The content, against the manifest of the verify job: independent of the job that prepared it.
    [ "$(content_sum "$WORK/repo" "$APP_REF")" = "$(kv_get "$MANIFEST" flatpak_app_content)" ] || die 2 "the prepared app content is not the verified build"
    [ "$(content_sum "$WORK/repo" "$DEBUG_REF")" = "$(kv_get "$MANIFEST" flatpak_debug_content)" ] || die 2 "the prepared Debug content is not the verified build"
    [ "$(ostree --repo="$WORK/repo" rev-parse "$APP_REF")" = "$(kv_get "$IN/flatpak-prepared.txt" prepared_app_commit)" ] || die 2 "the prepared app commit is not the described one"
    [ "$(ostree --repo="$WORK/repo" rev-parse "$DEBUG_REF")" = "$(kv_get "$IN/flatpak-prepared.txt" prepared_debug_commit)" ] || die 2 "the prepared Debug commit is not the described one"
    # An honest preparation keeps every object it finds in the published repository as it is (build-commit-from and build-update-repo
    # only add objects and prune some). The checksum of a .filez object is the one of its content, not of its compressed bytes,
    # so padding them changes nothing that the content checks above see, and clients would download it.
    if [ "$MODE" = site ]; then
        co_bad=$(objects_kept "$WORK/repo" "$SITE/repo") || die 2 "the object ${co_bad:-(none named)} of the prepared repository differs from the one on gh-pages"
    fi
    # The only commits the Sign step will sign: the heads of the four named refs that are not the published ones, as they are now.
    NOW=$(date +%s)
    : > "$WORK/signlist.new"
    for ref in "$APP_REF" "$DEBUG_REF" appstream/x86_64 appstream2/x86_64; do
        base=$(awk -v r="$ref" '$2 == r { print $3 }' "$WORK/base.heads")
        if ! repo_refs "$WORK/repo" | grep -qxF "$ref"; then
            [ -z "$base" ] || die 2 "$ref of the published repository is missing in the prepared one"
            [ -z "$(prepared_id "$WORK/prepared.txt" "$ref")" ] || die 2 "$ref is missing in the prepared repository, which the preparation described"
            continue
        fi
        new=$(ostree --repo="$WORK/repo" rev-parse "$ref")
        [ "$new" = "$(prepared_id "$WORK/prepared.txt" "$ref")" ] || die 2 "$ref is not the commit the preparation described"
        if [ "$new" = "$base" ]; then
            # The published head is signed already and stays so, but build-update-repo reads it with the key at hand.
            nc_obj=objects/$(printf '%s' "$new" | cut -c1-2)/$(printf '%s' "$new" | cut -c3-)
            for nc_ext in commit commitmeta; do
                if [ -e "$SITE/repo/$nc_obj.$nc_ext" ] || [ -e "$WORK/repo/$nc_obj.$nc_ext" ]; then
                    cmp -s "$SITE/repo/$nc_obj.$nc_ext" "$WORK/repo/$nc_obj.$nc_ext" || die 2 "$ref: the published head $new differs from gh-pages in the prepared repository (.$nc_ext)"
                fi
            done
            continue
        fi
        nc_xa="" nc_from=""
        case $ref in
            "$APP_REF") nc_xa=$(kv_get "$MANIFEST" flatpak_app_xa) nc_from=$(kv_get "$MANIFEST" flatpak_app_commit) ;;
            "$DEBUG_REF") nc_xa=$(kv_get "$MANIFEST" flatpak_debug_xa) nc_from=$(kv_get "$MANIFEST" flatpak_debug_commit) ;;
        esac
        case $ref in appstream*) ;; *) [ -n "$nc_xa" ] && [ -n "$nc_from" ] || die 2 "the manifest has no xa sum or commit of $ref" ;; esac
        check_new_commit "$ref" "$new" "$base" "$nc_xa" "$nc_from"
        echo "$ref $new" >> "$WORK/signlist.new"
    done
    [ "$(wc -l < "$WORK/signlist.new")" -ge 2 ] || die 2 "nothing to sign"
    mv "$WORK/signlist.new" "$WORK/signlist"
    {
        echo "format=1"
        echo "mode=$MODE"
        echo "base_gh_pages=$BASE_PAGES"
        echo "base_gh_pages_previous=$BASE_PREV"
        cat "$WORK/base.heads"
    } > "$WORK/base.txt"
    check_output
    echo "checked $TAG: $(wc -l < "$WORK/signlist") refs to sign"
}

# check_signing_tar TAR: the member names of the checked repository as the signing machine accepts them, which is less than
# check_repo_tar: only config, objects, refs and an empty tmp, objects named like the objects of an archive repository (the
# commit objects, trees and files, and the detached metadata of commits: commitmeta, and commitmeta2 that flatpak writes), no summary, subsummary, state or lock.
check_signing_tar() {
    cst=$(tar -tf "$1" | grep -Ev '^repo/$|^repo/(config|tmp/|objects/)$|^repo/refs(/.*)?$|^repo/objects/[0-9a-f]{2}/$|^repo/objects/[0-9a-f]{2}/[0-9a-f]{62}\.(commit|dirtree|dirmeta|filez|commitmeta2?)$' | head -n1 | tr -c 'A-Za-z0-9._+/\n-' '?' || true)
    [ -z "$cst" ] || die 2 "$1: a member that the signing job does not accept in a checked repository: $cst"
}

# check_commitmeta TAR PREPARED: the detached metadata files of TAR are those PREPARED lists, with the same hashes: no other, none missing.
check_commitmeta() {
    cm_want=$(sed -n 's/^commitmeta=//p' "$2" | LC_ALL=C sort)
    cm_got=$(tar -tf "$1" | sed -n 's|^repo/\(objects/[0-9a-f]\{2\}/[0-9a-f]\{62\}\.commitmeta2\{0,1\}\)$|\1|p' | LC_ALL=C sort |
        while read -r cm_f; do printf '%s %s\n' "$cm_f" "$(tar -xOf "$1" "repo/$cm_f" | sha256sum | cut -d' ' -f1)"; done)
    [ "$cm_got" = "$cm_want" ] || die 2 "$1: the detached metadata files (.commitmeta, .commitmeta2) are not the ones the preparation described"
}

# check_signing_content TAR LIST PREPARED: what the key will sign is what the preparation described, whatever the check job says.
# PREPARED is pinned by the job output of prepare-flatpak. Every head it names is a commit object whose SHA-256 is its id and is
# the ref in the tar, and the list names only those commits; a listed commit has no detached metadata yet.
check_signing_content() {
    csc_names=$(tar -tf "$1")
    check_commitmeta "$1" "$3"
    for csc_ref in "$APP_REF" "$DEBUG_REF" appstream/x86_64 appstream2/x86_64; do
        csc_id=$(prepared_id "$3" "$csc_ref")
        if [ -z "$csc_id" ]; then
            if printf '%s\n' "$csc_names" | grep -qxF "repo/refs/heads/$csc_ref"; then die 2 "$csc_ref: the tar has this ref, which the preparation did not describe"; fi
            continue
        fi
        is_hex "$csc_id" 64 || die 2 "$3: $csc_ref has no valid commit"
        csc_obj=repo/objects/$(printf '%s' "$csc_id" | cut -c1-2)/$(printf '%s' "$csc_id" | cut -c3-)
        [ "$(tar -xOf "$1" "$csc_obj.commit" 2> /dev/null | sha256sum | cut -d' ' -f1)" = "$csc_id" ] || die 2 "$csc_ref: the commit object in the tar is not the commit $csc_id the preparation described"
        [ "$(tar -xOf "$1" "repo/refs/heads/$csc_ref" 2> /dev/null)" = "$csc_id" ] || die 2 "$csc_ref: the ref in the tar is not the commit $csc_id the preparation described"
    done
    while read -r csc_ref csc_id; do
        [ "$csc_id" = "$(prepared_id "$3" "$csc_ref")" ] || die 2 "$csc_ref: the list names $csc_id, not the commit the preparation described"
        csc_obj=repo/objects/$(printf '%s' "$csc_id" | cut -c1-2)/$(printf '%s' "$csc_id" | cut -c3-)
        if printf '%s\n' "$csc_names" | grep -qxF "$csc_obj.commitmeta"; then die 2 "$csc_ref: the commit $csc_id to sign has detached metadata already"; fi
    done < "$2"
}

# recorded RECORD FILE KEY: exit 2 unless FILE is a plain file with the SHA-256 that RECORD (the record of the check job) has under KEY.
recorded() {
    [ -f "$2" ] && [ ! -L "$2" ] || die 2 "$2 is missing"
    [ "$(sha256_of "$2")" = "$(kv_get "$1" "$3")" ] || die 2 "$2 does not have the hash the check job recorded"
}

# ---- unpack: in the signing job, before the secret exists ---------------------------------------------------------------
# No ostree, gpg, flatpak or git here and no network: the files of another job are hashed, listed and unpacked, nothing else.
unpack() {
    [ -n "$TAG" ] && [ -n "$COMMIT" ] && [ -n "$IN" ] || die 1 "usage: see the header of $0"
    semver_valid "$TAG" || die 2 "$TAG is not a release tag"
    is_hex "$COMMIT" 40 || die 2 "$COMMIT is not a commit"
    CR=$IN/flatpak-check-result.txt
    [ -f "$CR" ] && [ ! -L "$CR" ] || die 2 "$CR is missing"
    check_pinned "$CR" "${CHECKED_SHA256:-}" "$CR"
    [ "$(kv_get "$CR" format)" = 1 ] || die 2 "$CR: unknown format"
    [ "$(kv_get "$CR" tag)" = "$TAG" ] && [ "$(kv_get "$CR" commit)" = "$COMMIT" ] || die 2 "$CR is not for $TAG at $COMMIT"
    # The description of the preparation, pinned by the job output of prepare-flatpak: the check job cannot change what it says.
    P=$IN/prepared.txt
    [ -f "$P" ] && [ ! -L "$P" ] || die 2 "$P is missing"
    check_pinned "$P" "${PREPARED_SHA256:-}" "$P"
    prepared_state "$P"
    [ "$SKIP" = "$(kv_get "$CR" skip)" ] || die 2 "$CR and $P do not agree on skip"
    if [ "$SKIP" = 0 ]; then
        recorded "$CR" "$IN/signlist" signlist_sha256
        recorded "$CR" "$IN/flatpak-checked-repo.tar" checked_tar_sha256
        # only the four refs, each at a commit: the list is read with the key at hand
        awk -v a="$APP_REF" -v d="$DEBUG_REF" 'NF != 2 || $2 !~ /^[0-9a-f]+$/ || length($2) != 64 || ($1 != a && $1 != d && $1 != "appstream/x86_64" && $1 != "appstream2/x86_64") { bad = 1 } END { exit bad + (NR < 2) }' "$IN/signlist" || die 2 "$IN/signlist is not a list of the refs of this release with their commits"
        tar_safe "$IN/flatpak-checked-repo.tar" repo
        check_signing_tar "$IN/flatpak-checked-repo.tar"
        check_signing_content "$IN/flatpak-checked-repo.tar" "$IN/signlist" "$P"
    fi
    rm -rf "$WORK"
    mkdir -p "$WORK"
    cp "$CR" "$WORK/flatpak-check-result.txt"
    if [ "$SKIP" = 1 ]; then
        echo "nothing to sign"
        return 0
    fi
    cp "$IN/signlist" "$WORK/signlist"
    extract_repo_tar "$IN/flatpak-checked-repo.tar" "$WORK/x"
    mv "$WORK/x/repo" "$WORK/repo"
    rmdir "$WORK/x"
    check_repo_config "$WORK/repo" || die 2 "the config of the checked repository is not the expected one"
    echo "unpacked $TAG: $(wc -l < "$WORK/signlist") refs to sign"
}

# ---- sign: the only step with the secret ------------------------------------------------------------------------
# The keyring lives in a tmpfs (memory), so that nothing of the key is left on a disk when the job ends.
sign() {
    [ -n "$TAG" ] && [ -n "$COMMIT" ] && [ -n "$OUT" ] || die 1 "usage: see the header of $0"
    semver_valid "$TAG" || die 2 "$TAG is not a release tag"
    is_hex "$COMMIT" 40 || die 2 "$COMMIT is not a commit"
    # The secret is moved into a variable of this shell and out of the environment first of all: no child process
    # (gpg, flatpak, ostree) inherits it. (The environment of this process itself cannot be cleared.)
    secret=${FLATPAK_GPG_PRIVATE_KEY:-}
    unset FLATPAK_GPG_PRIVATE_KEY
    [ -f "$WORK/flatpak-check-result.txt" ] || die 1 "$WORK is not the output of --unpack"
    [ "$(kv_get "$WORK/flatpak-check-result.txt" tag)" = "$TAG" ] && [ "$(kv_get "$WORK/flatpak-check-result.txt" commit)" = "$COMMIT" ] || die 2 "$WORK is not for $TAG at $COMMIT"
    SKIP=$(kv_get "$WORK/flatpak-check-result.txt" skip)
    mkdir -p "$OUT"
    if [ "$SKIP" = 1 ]; then
        # --finish reads nothing else of a skip, and still gets a record that is pinned
        {
            echo "format=1"
            echo "tag=$TAG"
            echo "commit=$COMMIT"
        } > "$OUT/flatpak-sign-result.txt"
        job_output result_sha256 "$(sha256_of "$OUT/flatpak-sign-result.txt")"
        echo "nothing to sign"
        return 0
    fi
    [ "$SKIP" = 0 ] && [ -f "$WORK/signlist" ] && [ -d "$WORK/repo/objects" ] || die 1 "$WORK is not the output of --unpack"
    [ -n "$secret" ] || die 4 "the secret FLATPAK_GPG_PRIVATE_KEY is empty or not set"

    shm=""
    if [ -d /dev/shm ] && [ -w /dev/shm ]; then shm=/dev/shm; fi
    if [ -n "$shm" ]; then
        KEYHOME=$(mktemp -d "$shm/paleto-gnupg.XXXXXX")
    else
        KEYHOME=$(mktemp -d "$TMPBASE/gnupg.XXXXXX")
    fi
    chmod 700 "$KEYHOME"
    trap 'gpgconf --homedir "$KEYHOME" --kill all > /dev/null 2>&1 || true; rm -rf "$KEYHOME"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    export GNUPGHOME="$KEYHOME"
    printf '%s\n' "$secret" | gpg --batch --quiet --import > "$KEYHOME/import.log" 2>&1 || {
        unset secret
        die 4 "the signing key cannot be imported"
    }
    unset secret
    have=$(gpg --batch --list-secret-keys --with-colons 2> /dev/null | awk -F: '/^sec/ { s = 1; n++; next } s && /^fpr/ { print $10; s = 0 } END { if (n != 1) print "count:" n + 0 }')
    [ "$have" = "$FPR" ] || die 4 "the signing key is $have, not $FPR"
    # The public key that goes into the bundle comes from this keyring: one key, the pinned one.
    gpg --batch --export "$FPR" > "$OUT/flatpak-pubkey.gpg" 2> /dev/null
    [ "$(pubkey_fpr "$OUT/flatpak-pubkey.gpg")" = "$FPR" ] || die 4 "the public key exported from the keyring is not exactly $FPR"
    # Sign the heads --check-prepared named, and nothing else (the new commits: it checked that they have no signature).
    while read -r ref want; do
        c=$(ostree --repo="$WORK/repo" rev-parse "$ref")
        [ "$c" = "$want" ] || die 2 "$ref is not the commit that was checked"
        ostree --repo="$WORK/repo" gpg-sign --gpg-homedir="$GNUPGHOME" "$c" "$FPR" > "$KEYHOME/gpgsign.log" 2>&1 || {
            sed 's/^/    /' "$KEYHOME/gpgsign.log" >&2
            die 4 "ostree gpg-sign failed for $ref"
        }
    done < "$WORK/signlist"
    # The summary and its index, signed. The appstream data is not regenerated and there are no static deltas (see the
    # header).
    flatpak build-update-repo --no-update-appstream --gpg-sign="$FPR" --gpg-homedir="$GNUPGHOME" "$WORK/repo" > "$KEYHOME/update.log" 2>&1 || {
        sed 's/^/    /' "$KEYHOME/update.log" >&2
        die 4 "flatpak build-update-repo (summary signature) failed"
    }
    rm -rf "$WORK/repo/tmp"
    mkdir "$WORK/repo/tmp"
    tar -C "$WORK" --owner=0 --group=0 --numeric-owner -cf "$OUT/flatpak-sign-result-repo.tar" repo
    {
        echo "format=1"
        echo "tag=$TAG"
        echo "commit=$COMMIT"
        echo "signed_tar_sha256=$(sha256_of "$OUT/flatpak-sign-result-repo.tar")"
        echo "pubkey_sha256=$(sha256_of "$OUT/flatpak-pubkey.gpg")"
        echo "key_fpr=$FPR"
    } > "$OUT/flatpak-sign-result.txt"
    job_output result_sha256 "$(sha256_of "$OUT/flatpak-sign-result.txt")"
    echo "signed $TAG"
}

# ---- finish -----------------------------------------------------------------------------------------------------

# repo_state REPO: what a static delta must not change: every name in REPO but the deltas, their indexes, tmp and the lock, and the
# hashes of the summary files.
repo_state() {
    (cd "$1" && find . \( -path ./deltas -o -path ./delta-indexes -o -path ./tmp -o -path ./.lock \) -prune -o -print | LC_ALL=C sort
        find summary summary.sig summary.idx summary.idx.sig summaries -type f -exec sha256sum {} + 2> /dev/null | LC_ALL=C sort -k2)
}

# make_delta: the static delta from the published app commit (BASE_APP) to the new one (APP_COMMIT) in the signed repository $WORK/repo,
# app ref only, and its index; sets DELTA_SHA to the SHA-256 of its superblock. The signed summary is not touched: it says
# indexed-deltas, so a client reads the index, which is not signed, and the commit and its signature in the superblock. Then the
# delta is tried like a client does with the public key only: in a scratch repository, the published commit is pulled and the new one
# is pulled with static deltas required, and it must be the verified build.
make_delta() {
    md_state=$(repo_state "$WORK/repo")
    ostree --repo="$WORK/repo" static-delta generate --from="$BASE_APP" --to="$APP_COMMIT" > "$WORK/delta.log" 2>&1 &&
        ostree --repo="$WORK/repo" static-delta reindex >> "$WORK/delta.log" 2>&1 || {
        sed 's/^/    /' "$WORK/delta.log" >&2
        die 4 "ostree static-delta generate or reindex failed"
    }
    rm -rf "$WORK/repo/tmp"
    mkdir "$WORK/repo/tmp"
    DELTA_SHA=$(sha256_of "$WORK/repo/$(delta_dir "$BASE_APP" "$APP_COMMIT")/superblock") || die 4 "the static delta has no superblock"
    check_deltas "$WORK/repo" "$BASE_APP" "$APP_COMMIT" "$DELTA_SHA"
    [ "$(repo_state "$WORK/repo")" = "$md_state" ] || die 4 "making the static delta changed the repository, summary files included"
    md_dt=$WORK/deltatest
    rm -rf "$md_dt"
    # (a bare-user repository: an archive one cannot take a delta)
    ostree --repo="$md_dt" init --mode=bare-user || die 4 "cannot create a scratch repository"
    ostree --repo="$md_dt" remote add --set=gpg-verify=true --set=gpg-verify-summary=true --gpg-import="$IN/flatpak-pubkey.gpg" chk "file://$WORK/repo" ||
        die 4 "cannot import the public key"
    ostree --repo="$md_dt" pull --untrusted chk "$APP_REF@$BASE_APP" > "$WORK/deltatest.log" 2>&1 &&
        ostree --repo="$md_dt" pull --untrusted --require-static-deltas chk "$APP_REF" >> "$WORK/deltatest.log" 2>&1 || {
        sed 's/^/    /' "$WORK/deltatest.log" >&2
        die 4 "the static delta does not take a client on the published commit to the new one"
    }
    [ "$(ostree --repo="$md_dt" rev-parse "$APP_REF")" = "$APP_COMMIT" ] || die 4 "the static delta leads to another commit"
    ostree --repo="$md_dt" fsck > /dev/null 2>&1 || die 4 "ostree fsck failed after the static delta"
    [ "$(content_sum "$md_dt" "$APP_REF")" = "$(kv_get "$MANIFEST" flatpak_app_content)" ] || die 4 "the content after the static delta is not the verified build"
    rm -rf "$md_dt"
}

finish() {
    [ -n "$TAG" ] && [ -n "$COMMIT" ] && [ -n "$MANIFEST" ] && [ -n "$IN" ] && [ -n "$CHK" ] && [ -n "$OUT" ] || die 1 "usage: see the header of $0"
    [ -f "$MANIFEST" ] || die 2 "$MANIFEST is missing"
    check_pinned "$MANIFEST" "${MANIFEST_SHA256:-}" "$MANIFEST"
    # The artifact of the check job: its record is the one the job pinned, and the record has the hash of every other file. The
    # description and the base are read from it, not from the artifact of the signing job, which holds the signed repository only.
    CR=$CHK/flatpak-check-result.txt
    [ -f "$CR" ] && [ ! -L "$CR" ] || die 2 "$CR is missing"
    check_pinned "$CR" "${CHECKED_SHA256:-}" "$CR"
    [ "$(kv_get "$CR" format)" = 1 ] || die 2 "$CR: unknown format"
    [ "$(kv_get "$CR" tag)" = "$TAG" ] && [ "$(kv_get "$CR" commit)" = "$COMMIT" ] || die 2 "$CR is not for $TAG at $COMMIT"
    P=$CHK/prepared.txt
    [ -f "$P" ] && [ ! -L "$P" ] || die 2 "$P is missing"
    check_pinned "$P" "${PREPARED_SHA256:-}" "$P"
    prepared_state "$P"
    [ "$SKIP" = "$(kv_get "$CR" skip)" ] || die 2 "$CR and $P do not agree on skip"
    # The artifact of the sign job: its record is the one the job pinned, and the record has the hash of every other file.
    R=$IN/flatpak-sign-result.txt
    [ -f "$R" ] && [ ! -L "$R" ] || die 2 "$R is missing"
    check_pinned "$R" "${RESULT_SHA256:-}" "$R"
    mkdir -p "$OUT"
    if [ "$SKIP" = 1 ]; then
        {
            echo "format=1"
            echo "tag=$TAG"
            echo "version=$VERSION"
            echo "commit=$COMMIT"
            echo "skip=1"
        } > "$OUT/flatpak-signed.txt"
        job_output signed_sha256 "$(sha256_of "$OUT/flatpak-signed.txt")"
        echo "$TAG is already published for this commit: nothing was signed"
        return 0
    fi
    [ -f "$MANIFEST" ] || die 2 "$MANIFEST is missing"
    [ "$(kv_get "$MANIFEST" tag)" = "$TAG" ] && [ "$(kv_get "$MANIFEST" commit)" = "$COMMIT" ] || die 2 "the manifest is not for $TAG at $COMMIT"
    [ "$(kv_get "$MANIFEST" flatpak_unsigned_tar_sha256)" = "$(kv_get "$P" unsigned_tar_sha256)" ] || die 2 "the prepared repository does not come from the verified build"
    for f in flatpak-sign-result-repo.tar flatpak-pubkey.gpg flatpak-sign-result.txt; do
        [ -f "$IN/$f" ] && [ ! -L "$IN/$f" ] || die 2 "$IN/$f is missing"
    done
    [ "$(kv_get "$R" tag)" = "$TAG" ] && [ "$(kv_get "$R" commit)" = "$COMMIT" ] || die 2 "$R is not for $TAG at $COMMIT"
    [ "$(sha256_of "$IN/flatpak-sign-result-repo.tar")" = "$(kv_get "$R" signed_tar_sha256)" ] || die 2 "the signed repository is not the one that was described"
    [ "$(sha256_of "$IN/flatpak-pubkey.gpg")" = "$(kv_get "$R" pubkey_sha256)" ] || die 2 "flatpak-pubkey.gpg does not have the hash the signing job recorded"
    rm -rf "$WORK"
    mkdir -p "$WORK"
    # The record of the check job: the mode and the published heads it checked, not what the preparation said.
    B=$CHK/base.txt
    recorded "$CR" "$B" base_sha256
    [ "$(kv_get "$B" format)" = 1 ] || die 2 "$B: unknown format"
    MODE=$(kv_get "$B" mode)
    case $MODE in fresh | bootstrap | site) ;; *) die 2 "$B: unknown mode $MODE" ;; esac
    for ref in "$APP_REF" "$DEBUG_REF" appstream/x86_64 appstream2/x86_64; do
        b=$(base_head "$B" "$ref")
        [ -z "$b" ] || is_hex "$b" 64 || die 2 "$B: $ref has no valid commit"
    done
    BASE_APP=$(base_head "$B" "$APP_REF")
    BASE_DEBUG=$(base_head "$B" "$DEBUG_REF")
    [ "$MODE" != site ] || { [ -n "$BASE_APP" ] && [ -n "$BASE_DEBUG" ]; } || die 4 "$B: gh-pages without the app and Debug heads"
    extract_repo_tar "$IN/flatpak-sign-result-repo.tar" "$WORK/x"
    mv "$WORK/x/repo" "$WORK/repo"
    rm -rf "$WORK/x"
    check_repo_config "$WORK/repo" || die 4 "the config of the signed repository is not the expected one"
    # Verified like a client does it, with the public key only.
    [ "$(pubkey_fpr "$IN/flatpak-pubkey.gpg")" = "$FPR" ] || die 4 "the public key is not exactly $FPR"
    (verify_signed_repo "$WORK/repo" "$IN/flatpak-pubkey.gpg" "$WORK/new" "$VERSION") || die 4 "the signed repository does not verify"
    # The summary says nothing a client would act on besides the refs: no title, redirect, key or collection.
    keys=$(summary_keys "$WORK/repo") || die 4 "cannot read the metadata of the summary"
    bad=$(printf '%s\n' "$keys" | unknown_keys "$SUMMARY_KEYS" | tr '\n' ' ')
    [ -z "$bad" ] || die 4 "the summary has metadata keys that are not expected: $bad"
    APP_COMMIT=$(ostree --repo="$WORK/repo" rev-parse "$APP_REF")
    DEBUG_COMMIT=$(ostree --repo="$WORK/repo" rev-parse "$DEBUG_REF")
    # Signing only added signatures: the commits are the prepared ones.
    [ "$APP_COMMIT" = "$(kv_get "$P" prepared_app_commit)" ] || die 4 "the signed app commit is not the prepared one"
    [ "$DEBUG_COMMIT" = "$(kv_get "$P" prepared_debug_commit)" ] || die 4 "the signed Debug commit is not the prepared one"
    for ref in appstream/x86_64 appstream2/x86_64; do
        if repo_refs "$WORK/repo" | grep -qxF "$ref"; then pw=$(ostree --repo="$WORK/repo" rev-parse "$ref"); else pw=""; fi
        [ "$pw" = "$(prepared_id "$P" "$ref")" ] || die 4 "the signed $ref is not the prepared one"
    done
    # Every ref continues the published head of the record (or is it, or has no parent when there is none).
    for ref in "$APP_REF" "$DEBUG_REF" appstream/x86_64 appstream2/x86_64; do
        b=$(base_head "$B" "$ref")
        if repo_refs "$WORK/repo" | grep -qxF "$ref"; then
            chain_ok "$WORK/repo" "$(ostree --repo="$WORK/repo" rev-parse "$ref")" "$b" || die 4 "$ref does not continue the published one"
        elif [ -n "$b" ]; then
            die 4 "$ref of the published repository is missing in the signed one"
        fi
    done
    [ "$(content_sum "$WORK/repo" "$APP_REF")" = "$(kv_get "$MANIFEST" flatpak_app_content)" ] || die 4 "the signed app content is not the verified build"
    [ "$(content_sum "$WORK/repo" "$DEBUG_REF")" = "$(kv_get "$MANIFEST" flatpak_debug_content)" ] || die 4 "the signed Debug content is not the verified build"
    # With a published head to continue (site) a client on it updates by a delta; the first publication and a repository of its own have none.
    DELTA_SHA=""
    if [ "$MODE" = site ]; then make_delta; fi

    flatpak build-bundle --gpg-keys="$IN/flatpak-pubkey.gpg" "$WORK/repo" "$OUT/PaletoModkit-x86_64.flatpak" "$APP_ID" "$BRANCH" \
        --runtime-repo=https://flathub.org/repo/flathub.flatpakrepo > "$WORK/bundle.log" 2>&1 || {
        sed 's/^/    /' "$WORK/bundle.log" >&2
        die 4 "flatpak build-bundle failed"
    }
    tar -C "$WORK" --owner=0 --group=0 --numeric-owner -cf "$OUT/flatpak-signed-repo.tar" repo
    cp "$IN/flatpak-pubkey.gpg" "$OUT/flatpak-pubkey.gpg"
    {
        echo "format=1"
        echo "tag=$TAG"
        echo "version=$VERSION"
        echo "commit=$COMMIT"
        echo "mode=$MODE"
        echo "skip=0"
        echo "base_gh_pages=$(kv_get "$B" base_gh_pages)"
        echo "base_gh_pages_previous=$(kv_get "$B" base_gh_pages_previous)"
        echo "base_app_commit=$BASE_APP"
        echo "base_debug_commit=$BASE_DEBUG"
        echo "app_commit=$APP_COMMIT"
        echo "debug_commit=$DEBUG_COMMIT"
        echo "summary_sha256=$(sha256_of "$WORK/repo/summary")"
        echo "delta_superblock_sha256=$DELTA_SHA"
        echo "bundle_sha256=$(sha256_of "$OUT/PaletoModkit-x86_64.flatpak")"
        echo "bundle_size=$(stat -c %s "$OUT/PaletoModkit-x86_64.flatpak")"
        echo "repo_tar_sha256=$(sha256_of "$OUT/flatpak-signed-repo.tar")"
        echo "pubkey_sha256=$(sha256_of "$IN/flatpak-pubkey.gpg")"
        echo "unsigned_tar_sha256=$(kv_get "$P" unsigned_tar_sha256)"
        echo "key_fpr=$FPR"
    } > "$OUT/flatpak-signed.txt"
    job_output signed_sha256 "$(sha256_of "$OUT/flatpak-signed.txt")"
    echo "signed $TAG: app commit $APP_COMMIT"
}

case $CMD in
--prepare) prepare ;;
--check-prepared) check_prepared ;;
--unpack) unpack ;;
--sign) sign ;;
--finish) finish ;;
*) die 1 "unknown command $CMD (--prepare, --check-prepared, --unpack, --sign, --finish, --cleanup)" ;;
esac
