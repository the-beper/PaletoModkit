#!/bin/sh
# Shared functions of the release scripts (sourced, never run): errors, release.conf, versions, the remote
# repository, the GitHub CLI wrappers and the checks of OSTree repositories and archives.
# Exit codes of every release script: 0 ok or nothing to do; 1 usage or internal error; 2 validation (format,
# mismatch, missing file, checksum, structure); 3 policy refusal (downgrade, same tag with another commit or
# content, Flatpak identity change); 4 signing (secret missing, wrong key, gpg or ostree failure, a release file without a
# valid build attestation); 5 remote conflict or unreadable remote (lease lost, gh-pages missing, tag moved, several releases
# for one tag, Pages ahead of the release, gh-pages below the published release, GitHub answer missing or malformed).
#   BUILD         the absolute build/ folder, set by the sourcing script from its own location (required, never read from the environment)
#   RELEASE_CONF  the pins file (default: $BUILD/release/release.conf)
#   REMOTE        git URL of the repository (default: https://github.com/$GITHUB_REPOSITORY.git)
#   GH_REPO, GH_TOKEN  for the gh wrappers; the token never goes in a URL, a git config or a command line
#   RELEASE_SIM=1 (set by build/release/simulate.sh) refuses a REMOTE, repository or site on GitHub, or a
#                 gh that is not the test stub, so a test can never touch the real repository
# This file is not executable: every script starts with
#   BUILD=$(cd "$(dirname "$0")/.." && pwd); . "$BUILD/release/lib.sh"
# (without the /.. in build/ itself, with it one folder down).

PROG=$(basename "$0")
[ -n "${BUILD:-}" ] || { echo "$PROG: lib.sh needs BUILD, the absolute build/ folder, set by the script that sources it" >&2; exit 1; }
RELEASE_CONF=${RELEASE_CONF:-$BUILD/release/release.conf}

die() {
    code=$1
    shift
    echo "$PROG: $*" >&2
    exit "$code"
}

# conf KEY: the value in release.conf (parsed, never sourced).
conf() { sed -n "s/^$1=//p" "$RELEASE_CONF" | head -n1; }

# one_line VALUE: succeeds unless the value has a newline or a carriage return (grep works line by line, so a
# multi-line value could pass a pattern check on one of its lines).
LF=$(printf '\n_')
LF=${LF%_}
CR=$(printf '\r')
one_line() {
    case $1 in
        *"$LF"* | *"$CR"*) return 1 ;;
    esac
    return 0
}

is_hex() { one_line "$1" && printf '%s\n' "$1" | grep -Eq "^[0-9a-fA-F]{$2}\$"; }

# conf_hex KEY LENGTH: the value, or exit 2 when empty or not hex.
conf_hex() {
    v=$(conf "$1")
    [ -n "$v" ] || die 2 "$1 is empty in $RELEASE_CONF"
    is_hex "$v" "$2" || die 2 "$1 in $RELEASE_CONF is not a $2 digit hex value"
    printf '%s\n' "$v"
}

# Refuses anything that could reach the real repository when a test is running.
sim_guard() {
    [ -n "${RELEASE_SIM:-}" ] || return 0
    case ${REMOTE:-} in file://* | /*) ;; *) die 1 "RELEASE_SIM: REMOTE must be a local path or file:// URL" ;; esac
    case "${REMOTE:-}${GH_REPO:-}${GITHUB_REPOSITORY:-}${SITE_URL:-}" in
        *github.com* | *github.io* | *the-beper*) die 1 "RELEASE_SIM: a real repository or site was given" ;;
    esac
    case $(conf SITE_URL) in file://*) ;; *) die 1 "RELEASE_SIM: SITE_URL in the test conf must be a file:// URL" ;; esac
    [ "$(command -v gh)" = "${RELEASE_SIM_GH:-}" ] || die 1 "RELEASE_SIM: gh is not the test stub"
}

# release_init: call once after sourcing; sets REMOTE and the conf values used everywhere.
release_init() {
    [ -f "$RELEASE_CONF" ] || die 1 "$RELEASE_CONF not found"
    if [ -z "${REMOTE:-}" ]; then
        REMOTE=https://github.com/${GITHUB_REPOSITORY:-}.git
        [ -n "${GITHUB_REPOSITORY:-}" ] || die 1 "set REMOTE or GITHUB_REPOSITORY"
    fi
    GH_REPO=${GH_REPO:-${GITHUB_REPOSITORY:-}}
    export GH_REPO
    APP_ID=$(conf APP_ID)
    BRANCH=$(conf FLATPAK_BRANCH)
    [ -n "$APP_ID" ] && [ -n "$BRANCH" ] || die 2 "APP_ID or FLATPAK_BRANCH is empty in $RELEASE_CONF"
    APP_REF=app/$APP_ID/x86_64/$BRANCH
    DEBUG_REF=runtime/$APP_ID.Debug/x86_64/$BRANCH
    sim_guard
}

# ---- versions -------------------------------------------------------------------------------------------------

semver_valid() { one_line "$1" && printf '%s\n' "$1" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.[1-9][0-9]*)?$'; }
is_rc() { case $1 in *-rc.*) return 0 ;; *) return 1 ;; esac; }

# semver_key TAG: "major minor patch stable rc", the order key (a release candidate is below its release).
semver_key() {
    v=${1#v}
    if is_rc "$v"; then
        core=${v%-rc.*}
        rc=${v##*-rc.}
        st=0
    else
        core=$v
        rc=0
        st=1
    fi
    oldifs=$IFS
    IFS=.
    # shellcheck disable=SC2086
    set -- $core
    IFS=$oldifs
    printf '%s %s %s %s %s\n' "$1" "$2" "$3" "$st" "$rc"
}

# semver_cmp A B: -1, 0 or 1. The components are compared as digit strings (shorter is smaller, then
# lexicographic): awk numbers are doubles and are equal above 2^53.
semver_cmp() {
    { semver_key "$1"; semver_key "$2"; } | awk 'function cmp(x, y) {
            if (length(x) != length(y)) return (length(x) < length(y)) ? -1 : 1
            if (x == y) return 0
            return (x < y) ? -1 : 1
        }
        NR == 1 { for (i = 1; i <= 5; i++) a[i] = $i "" }
        NR == 2 { for (i = 1; i <= 5; i++) { c = cmp(a[i], $i ""); if (c != 0) { print c; exit } } print 0 }'
}

# ---- artifacts of a workflow run -------------------------------------------------------------------------------
# A file that goes from one job to another is a run artifact, which a compromised job can replace (it can read the token of the
# run). The hash of the file is a job output of the job that made it, which no other job can change; the job that uses the file
# gets the hash in the environment (MANIFEST_SHA256, SIGNED_SHA256) and checks it before it reads anything.
# job_output NAME VALUE: sets a job output when run by GitHub Actions, else nothing.
job_output() { [ -z "${GITHUB_OUTPUT:-}" ] || echo "$1=$2" >> "$GITHUB_OUTPUT"; }
# check_pinned FILE SHA256 WHAT: exit 2 unless SHA256 is a hash (an empty one is a job that pinned nothing) and FILE has it.
check_pinned() {
    is_hex "$2" 64 || die 2 "$3: the job that made it pinned no SHA-256 (it is empty or not a hash): nothing is trusted"
    [ "$(sha256_of "$1")" = "$(printf '%s' "$2" | tr 'A-F' 'a-f')" ] || die 2 "$3 is not the file the job that made it pinned"
}
# check_run_records MANIFEST SIGNED: the two records are the files that the jobs that made them pinned.
check_run_records() {
    check_pinned "$1" "${MANIFEST_SHA256:-}" release-manifest.txt
    check_pinned "$2" "${SIGNED_SHA256:-}" flatpak-signed.txt
}

# ---- small files ----------------------------------------------------------------------------------------------

# kv_get FILE KEY
kv_get() { sed -n "s/^$2=//p" "$1" | head -n1; }

sha256_of() { sha256sum "$1" | cut -d' ' -f1; }

# xml_first_release FILE: version and date of the first <release> of a metainfo, "version date type".
xml_first_release() {
    awk '/<release / && !done { v = $0; sub(/.*version="/, "", v); sub(/".*/, "", v); d = $0; sub(/.*date="/, "", d); sub(/".*/, "", d)
        t = ($0 ~ /type="development"/) ? "development" : "stable"; print v, d, t; done = 1 }' "$1"
}

# ---- Flatpak runtime and permissions --------------------------------------------------------------------------

# conf_runtime: FLATPAK_RUNTIME of release.conf, or exit 2 when it is empty or not a branch like 26.08.
conf_runtime() {
    cr=$(conf FLATPAK_RUNTIME)
    [ -n "$cr" ] || die 2 "FLATPAK_RUNTIME is empty in $RELEASE_CONF"
    one_line "$cr" && printf '%s\n' "$cr" | grep -Eq '^[0-9]+\.[0-9]+$' || die 2 "FLATPAK_RUNTIME in $RELEASE_CONF is not a runtime branch like 26.08: $cr"
    printf '%s\n' "$cr"
}

# check_runtime_pins MANIFEST: the runtime-version of the manifest and the freedesktop-<branch> tag of FLATPAK_IMAGE are
# FLATPAK_RUNTIME, or exit 2. The manifest cannot read release.conf, so this is what keeps them together.
check_runtime_pins() {
    crp_want=$(conf_runtime)
    [ -f "$1" ] || die 2 "$1 is missing"
    crp_lines=$(grep -c '^runtime-version:' "$1" || true)
    [ "$crp_lines" = 1 ] || die 2 "$1 has $crp_lines runtime-version lines, not one"
    crp_have=$(sed -n 's/^runtime-version: *//p' "$1" | tr -d "'\"")
    [ "$crp_have" = "$crp_want" ] || die 2 "$1 has runtime-version ${crp_have:-none}, FLATPAK_RUNTIME in $RELEASE_CONF is $crp_want"
    crp_tag=$(conf FLATPAK_IMAGE)
    crp_tag=${crp_tag%@*}
    crp_tag=${crp_tag##*:}
    [ "$crp_tag" = "freedesktop-$crp_want" ] || die 2 "FLATPAK_IMAGE in $RELEASE_CONF has the tag ${crp_tag:-none}, not freedesktop-$crp_want"
}

# allowed_permissions FILE: the entries of the permission allowlist (build/flatpak/permissions.txt: finish-args, comment lines
# start with #), sorted. Exit 2 for a line that is not a finish-arg or an entry listed twice.
allowed_permissions() {
    [ -f "$1" ] || die 2 "$1 is missing"
    ap=$(grep -v -e '^#' -e '^$' "$1" | LC_ALL=C sort || true)
    if [ -n "$ap" ] && printf '%s\n' "$ap" | grep -qv '^--[a-z-]*=[^ ]'; then die 2 "$1 has a line that is not a finish-arg"; fi
    if [ -n "$ap" ] && [ -n "$(printf '%s\n' "$ap" | uniq -d)" ]; then die 2 "$1 lists an entry twice"; fi
    printf '%s\n' "$ap"
}

# manifest_permissions MANIFEST: the finish-args of the manifest, sorted. A line that is not a plain "- --arg" entry or a comment
# is listed with a ? in front, which no allowlist entry has, and so is a top-level line that is not a plain key: a quoted or
# spaced key ("finish-args":) would be another finish-args to flatpak-builder.
manifest_permissions() {
    awk '$0 == "finish-args:" { on = 1; next }
        /^finish-args:/ { print "?" $0; next }
        /^[^ #]/ && $0 !~ /^[a-z][a-z0-9-]*:( |$)/ { print "?" $0; on = 0; next }
        on && /^[^ #]/ { on = 0 }
        on && /^ *#/ { next }
        on && /^ *- / { sub(/^ *- /, ""); print; next }
        on && NF { print "?" $0 }' "$1" | LC_ALL=C sort
}

# metadata_permissions < METADATA: what a Flatpak metadata file grants, as the finish-args that make it, sorted. [Application],
# [Build] and [Extension ...] grant nothing; every other line (an unknown key or section, a comment, a key with spaces around
# it) is listed with a ? in front, so that it matches no allowlist entry: what this does not understand, it refuses. GKeyFile,
# which flatpak reads it with, skips white space at the start of a line, so an indented line is refused in every section: an
# indented header would open a section that this would take for part of the one before.
metadata_permissions() {
    awk 'BEGIN { c["shared"] = "--share="; c["sockets"] = "--socket="; c["devices"] = "--device="; c["features"] = "--allow="; c["filesystems"] = "--filesystem=" }
        NF == 0 { next }
        /^[^A-Za-z0-9_#[]/ { print "?" $0; next }
        /^\[/ { if ($0 !~ /^\[[^][]+\]$/) { print "?" $0; next } sec = substr($0, 2, length($0) - 2); next }
        sec == "Application" || sec == "Build" || sec ~ /^Extension / { next }
        {
            k = $0; sub(/=.*/, "", k)
            v = $0; sub(/^[^=]*=/, "", v)
            if (sec == "Context" && (k in c)) { n = split(v, a, ";"); for (i = 1; i <= n; i++) if (a[i] != "") print c[k] a[i]; next }
            if (sec == "Session Bus Policy" && v ~ /^(see|talk|own)$/) { print "--" v "-name=" k; next }
            if (sec == "System Bus Policy" && v ~ /^(see|talk|own)$/) { print "--system-" v "-name=" k; next }
            if (sec == "Environment" && k != "") { print "--env=" k "=" v; next }
            print "?[" sec "] " $0
        }' | LC_ALL=C sort
}

# check_commit_permissions REPO REF ALLOWLIST: /metadata of the commit and its xa.metadata key (what a client reads before it
# installs) grant exactly what the allowlist lists, or exit 2.
check_commit_permissions() {
    ccp_want=$(allowed_permissions "$3")
    ccp_file=$(ostree --repo="$1" cat "$2" /metadata) || die 2 "$1: $2 has no /metadata"
    ccp_xa=$(ostree --repo="$1" show --print-metadata-key=xa.metadata "$2") || die 2 "$1: $2 has no xa.metadata"
    # xa.metadata is printed as a GVariant string: quotes around it and \n for a line break. Any other escape is not understood.
    ccp_xa=$(printf '%s\n' "$ccp_xa" | sed -e "s/^'//" -e "s/'\$//" -e 's/\\n/\n/g')
    case $ccp_xa in *\\*) die 2 "$1: xa.metadata of $2 has an escape this check does not understand" ;; esac
    for ccp_text in "$ccp_file" "$ccp_xa"; do
        ccp_got=$(printf '%s\n' "$ccp_text" | metadata_permissions)
        [ "$ccp_got" = "$ccp_want" ] || die 2 "$1: the permissions of $2 are not the allowlist's, differing: $(printf '%s\n%s\n' "$ccp_want" "$ccp_got" | LC_ALL=C sort | uniq -u | tr '\n' ' ')"
    done
}

# ---- git remote -----------------------------------------------------------------------------------------------

# Push (and fetch) with the token handed over by a credential helper that reads the environment: it is in no
# URL, no config file and no command line.
git_auth() {
    # shellcheck disable=SC2016
    git -c credential.helper= -c 'credential.helper=!f() { test "$1" = get && printf "username=x-access-token\npassword=%s\n" "$GH_TOKEN"; }; f' "$@"
}

# remote_head BRANCH: the commit of a branch of the remote, empty if it does not exist; exit 5 if the remote is unreachable.
remote_head() {
    out=$(git ls-remote "$REMOTE" "refs/heads/$1") || die 5 "cannot reach $REMOTE"
    printf '%s\n' "$out" | awk '{ print $1; exit }'
}

# remote_tag TAG: the commit a tag of the remote points to (peeled), empty if it does not exist.
remote_tag() {
    out=$(git ls-remote "$REMOTE" "refs/tags/$1" "refs/tags/$1^{}") || die 5 "cannot reach $REMOTE"
    peeled=$(printf '%s\n' "$out" | awk '$2 ~ /\^\{\}$/ { print $1 }')
    [ -n "$peeled" ] || peeled=$(printf '%s\n' "$out" | awk '{ print $1; exit }')
    printf '%s\n' "$peeled"
}

# pages_state DIR: the state of gh-pages without downloading its blobs but release.txt, in DIR: head, prev
# (SHAs, empty when the branch does not exist) and record (release.txt, or for the first versions, which have
# none, what the subject "Flatpak repository for vX.Y.Z" says; format=0).
pages_state() {
    rm -rf "$1"
    mkdir -p "$1"
    head=$(remote_head gh-pages)
    prev=$(remote_head gh-pages-previous)
    printf '%s\n' "$head" > "$1/head"
    printf '%s\n' "$prev" > "$1/prev"
    : > "$1/record"
    [ -n "$head" ] || return 0
    g=$1/git
    git init -q --bare "$g"
    git -C "$g" remote add origin "$REMOTE"
    git -C "$g" config remote.origin.promisor true
    git -C "$g" config remote.origin.partialclonefilter blob:none
    git -C "$g" fetch -q --depth 1 --filter=blob:none origin refs/heads/gh-pages || die 5 "cannot fetch gh-pages"
    head=$(git -C "$g" rev-parse FETCH_HEAD)
    printf '%s\n' "$head" > "$1/head"
    if git -C "$g" cat-file -e FETCH_HEAD:release.txt 2> /dev/null; then
        [ "$(git -C "$g" cat-file -t FETCH_HEAD:release.txt)" = blob ] || die 5 "release.txt of gh-pages is not a plain file"
        git -C "$g" show FETCH_HEAD:release.txt > "$1/record" || die 5 "cannot read release.txt of gh-pages"
    else
        subject=$(git -C "$g" log -1 --format=%s FETCH_HEAD)
        t=${subject#Flatpak repository for }
        if [ "$t" != "$subject" ] && semver_valid "$t"; then
            printf 'format=0\ntag=%s\nversion=%s\n' "$t" "${t#v}" > "$1/record"
        fi
    fi
    rm -rf "$g"
}

# ---- GitHub CLI (the only place gh is called) -----------------------------------------------------------------

# gh_releases: id, tag, draft, prerelease of every release (drafts included with a write token), tab separated.
gh_releases() {
    gh api --paginate "repos/$GH_REPO/releases?per_page=100" --jq '.[] | [.id, .tag_name, .draft, .prerelease] | @tsv'
}
# gh_wait_release KIND ARG: the list of releases is a few seconds behind a create, a delete or an edit, so every
# change is waited for in the list (RELEASE_POLL seconds apart, up to RELEASE_WAIT; 3 and 60) before it is used.
# KIND: listed (a release of tag ARG is listed), gone (the release with id ARG is not), published (the release of
# tag ARG is not a draft). Prints the matching rows of the last list; fails when the time is up.
gh_wait_release() {
    waited=0
    while :; do
        all=$(gh_releases) || die 5 "cannot list the releases of $GH_REPO"
        case $1 in
            listed) hit=$(printf '%s\n' "$all" | awk -F '\t' -v t="$2" '$2 == t') ;;
            gone) hit=$(printf '%s\n' "$all" | awk -F '\t' -v i="$2" '$1 == i') ;;
            published) hit=$(printf '%s\n' "$all" | awk -F '\t' -v t="$2" '$2 == t && $3 == "false"') ;;
            *) die 1 "gh_wait_release: unknown kind $1" ;;
        esac
        if [ "$1" = gone ]; then
            [ -z "$hit" ] && return 0
        elif [ -n "$hit" ]; then
            printf '%s\n' "$hit"
            return 0
        fi
        [ "$waited" -lt "${RELEASE_WAIT:-60}" ] || return 1
        sleep "${RELEASE_POLL:-3}"
        waited=$((waited + ${RELEASE_POLL:-3}))
    done
}
# gh_ci_run SHA: id, status and conclusion ("-" while there is none) of the newest run of ci.yml that is the push of SHA to main,
# tab separated; nothing when there is none. The query filters on the same fields, but a run counts only if it says them itself:
# a pull request run of the same commit is not the push to main.
gh_ci_run() {
    is_hex "$1" 40 || die 1 "gh_ci_run: $1 is not a commit"
    gh api "repos/$GH_REPO/actions/workflows/ci.yml/runs?head_sha=$1&event=push&branch=main&per_page=100" \
        --jq '[.workflow_runs[] | select(.head_sha == "'"$1"'" and .event == "push" and .head_branch == "main" and .path == ".github/workflows/ci.yml")] | sort_by(.id) | last // empty | [.id, .status, (.conclusion // "-")] | @tsv'
}
# gh_assets ID: asset id, name, size, state, digest, tab separated.
gh_assets() {
    gh api --paginate "repos/$GH_REPO/releases/$1/assets?per_page=100" --jq '.[] | [.id, .name, .size, .state, .digest] | @tsv'
}
# gh_create TAG PRERELEASE(0|1) NOTES_FILE
gh_create() {
    if [ "$2" = 1 ]; then
        gh release create "$1" --draft --verify-tag --notes-file "$3" --title "$1" --prerelease
    else
        gh release create "$1" --draft --verify-tag --notes-file "$3" --title "$1"
    fi
}
# gh_upload TAG FILE...
gh_upload() {
    t=$1
    shift
    gh release upload "$t" "$@" --clobber
}
# gh_attest_verify FILE SOURCE_DIGEST SOURCE_REF: FILE has a build attestation of this repository, made by release.yml at that commit and
# ref (the commit and ref of the run that attested it: the tag for a tag push, main for a manual run). --cert-identity is an exact
# match of the signing workflow and its ref; --signer-workflow would be a prefix match.
gh_attest_verify() {
    gh attestation verify "$1" --repo "$GH_REPO" --cert-identity "https://github.com/$GH_REPO/.github/workflows/release.yml@$3" --source-digest "$2" --source-ref "$3"
}
gh_delete_asset() { gh api -X DELETE "repos/$GH_REPO/releases/assets/$1"; }
gh_delete_release() { gh api -X DELETE "repos/$GH_REPO/releases/$1"; }
# gh_publish TAG PRERELEASE(0|1)
gh_publish() {
    if [ "$2" = 1 ]; then
        gh release edit "$1" --draft=false --prerelease --latest=false
    else
        gh release edit "$1" --draft=false --latest
    fi
}

# ---- the decision: may this tag be released? --------------------------------------------------------------------

# release_state DIR: reads the remote and writes, in DIR: pages/ (pages_state), releases.tsv. Sets PG_HEAD,
# PG_PREV, PG_TAG, PG_VER, PG_COMMIT, PG_SUMS from the record.
release_state() {
    pages_state "$1/pages"
    gh_releases > "$1/releases.tsv" || die 5 "cannot list the releases of $GH_REPO"
    # shellcheck disable=SC2034
    PG_HEAD=$(cat "$1/pages/head")
    # shellcheck disable=SC2034
    PG_PREV=$(cat "$1/pages/prev")
    PG_TAG=$(kv_get "$1/pages/record" tag)
    PG_VER=$(kv_get "$1/pages/record" version)
    PG_COMMIT=$(kv_get "$1/pages/record" source_commit)
    # shellcheck disable=SC2034
    PG_SUMS=$(kv_get "$1/pages/record" sums_sha256)
    # A record that cannot be read must not silently lift the limits.
    if [ -n "$PG_HEAD" ] && [ -z "$PG_TAG" ]; then
        die 5 "gh-pages says no version: release.txt is missing or has no tag, and the subject is not 'Flatpak repository for vX.Y.Z'"
    fi
    if [ -n "$PG_TAG" ]; then
        semver_valid "$PG_TAG" || die 5 "gh-pages has an invalid tag in release.txt: $PG_TAG"
        [ "v$PG_VER" = "$PG_TAG" ] || die 5 "gh-pages release.txt: version $PG_VER does not match tag $PG_TAG"
    fi
}

# release_plan DIR TAG COMMIT MODE: after release_state, exits 3 or 5 on a refusal, else prints "publish" or
# "noop" (MODE release or publish-flatpak). The rules are in docs/release.md.
release_plan() {
    d=$1 t=$2 c=$3 mode=$4
    n=$(awk -F '\t' -v t="$t" '$2 == t' "$d/releases.tsv" | wc -l)
    [ "$n" -le 1 ] || die 5 "$n releases exist for $t"
    pub_id=$(awk -F '\t' -v t="$t" '$2 == t && $3 == "false" { print $1 }' "$d/releases.tsv")
    complete=0
    if [ -n "$pub_id" ]; then
        if assets_complete "$pub_id"; then complete=1; fi
    fi
    # A release published without the files is usually one made by hand on the web page; an immutable release
    # can never get them, and the tag cannot move: only the next version can be released.
    incomplete="the release $t is published but incomplete (made by hand? push only the tag: the workflow makes the release); this tag can no longer be released, cut the next version (docs/release.md)"
    if is_rc "$t"; then
        [ "$mode" = release ] || die 3 "a release candidate is not published to the Flatpak repository"
        others=$(awk -F '\t' -v t="$t" '$2 != t && $3 == "false" { print $2 }' "$d/releases.tsv")
        for x in $others $PG_TAG; do
            semver_valid "$x" || continue
            [ "$(semver_cmp "$t" "$x")" = 1 ] || die 3 "$t is not above the published $x"
        done
        if [ -n "$pub_id" ]; then
            [ "$complete" = 1 ] || die 3 "$incomplete"
            echo noop
        else
            echo publish
        fi
        return 0
    fi
    # Stable tags: not below any published stable release or the Pages version.
    highest=
    # shellcheck disable=SC2013
    for x in $(awk -F '\t' '$3 == "false" && $4 == "false" { print $2 }' "$d/releases.tsv"); do
        semver_valid "$x" || continue
        is_rc "$x" && continue
        if [ -z "$highest" ] || [ "$(semver_cmp "$x" "$highest")" = 1 ]; then highest=$x; fi
    done
    # (publish-flatpak repairs the highest release that has its files, which may be below one made by hand: see below)
    if [ "$mode" = release ] && [ -n "$highest" ] && [ "$(semver_cmp "$t" "$highest")" = -1 ]; then die 3 "$t is older than the published $highest"; fi
    pages_cmp=
    if [ -n "$PG_TAG" ]; then
        pages_cmp=$(semver_cmp "$t" "$PG_TAG")
        [ "$pages_cmp" != -1 ] || die 3 "$t is older than $PG_TAG, which gh-pages has"
        if [ "$pages_cmp" = 0 ] && [ "$PG_COMMIT" != "$c" ]; then
            die 3 "$t is already on gh-pages for the commit ${PG_COMMIT:-unknown}, not $c"
        fi
    fi
    if [ "$mode" = publish-flatpak ]; then
        [ -n "$pub_id" ] || die 3 "publish-flatpak needs the published release of $t"
        # It restores gh-pages (also from nothing, with bootstrap) from the highest release that has its files, and from no other: a
        # release made by hand has no SHA256SUMS to record and is not the one the next version builds on.
        anchor=$(anchor_release "$d")
        [ "$anchor" = "$t" ] || die 3 "$t is not the highest published release with all its files (${anchor:-none})"
        if [ "$pages_cmp" = 0 ]; then echo noop; else echo publish; fi
        return 0
    fi
    if [ -n "$pub_id" ]; then
        [ "$complete" = 1 ] || die 3 "$incomplete"
        [ "$pages_cmp" = 0 ] || die 3 "$t is published but not matched by gh-pages: use publish-flatpak"
        echo noop
    else
        # A gh-pages below the highest published stable release with its files is one that was rolled back (a release is published
        # only after its Pages): signed and valid, but old. A new version must not be built on it, nor on a new chain when gh-pages
        # is gone (a first publication has no such release). A release without the files (made by hand) is no proof: it was never
        # on Pages, and whoever can make one can also push gh-pages, so it must not lift the check. The repair is publish-flatpak
        # (above), which has no such release to build.
        anchor=$(anchor_release "$d")
        if [ -n "$anchor" ]; then
            [ -n "$PG_HEAD" ] || die 5 "gh-pages does not exist, but $anchor is published: a new repository would not continue it. Restore gh-pages, or publish-flatpak for $anchor with bootstrap (docs/release.md, Broken gh-pages)"
            [ "$(semver_cmp "$PG_TAG" "$anchor")" != -1 ] || die 5 "gh-pages has $PG_TAG, but $anchor is published: gh-pages was rolled back or not updated. Restore it first: publish-flatpak for $anchor (docs/release.md, Broken gh-pages)"
        fi
        echo publish
    fi
}

# anchor_release DIR: the highest published stable release that has all its files (the ones the workflow makes), empty if none.
anchor_release() {
    ar_left=$(awk -F '\t' '$3 == "false" && $4 == "false" && $2 ~ /^v[0-9A-Za-z.+-]+$/ { print $1 ":" $2 }' "$1/releases.tsv")
    while [ -n "$ar_left" ]; do
        ar_best=""
        for ar_x in $ar_left; do
            ar_t=${ar_x#*:}
            semver_valid "$ar_t" || continue
            ! is_rc "$ar_t" || continue
            if [ -z "$ar_best" ] || [ "$(semver_cmp "$ar_t" "${ar_best#*:}")" = 1 ]; then ar_best=$ar_x; fi
        done
        [ -n "$ar_best" ] || return 0
        if assets_complete "${ar_best%%:*}"; then
            echo "${ar_best#*:}"
            return 0
        fi
        ar_left=$(printf '%s\n' $ar_left | grep -vxF "$ar_best" || true)
    done
}

# assets_complete RELEASE_ID: the release has exactly SHA256SUMS and RELEASE_FILES, all uploaded.
assets_complete() {
    # shellcheck disable=SC2046
    want=$(printf '%s\n' SHA256SUMS $(conf RELEASE_FILES) | LC_ALL=C sort)
    have=$(gh_assets "$1" | awk -F '\t' '$4 == "uploaded" { print $2 }' | LC_ALL=C sort)
    [ "$want" = "$have" ]
}

# ---- archives and OSTree repositories ------------------------------------------------------------------------

# reproducible_tar PARENT NAME OUT EPOCH: OUT.tar.gz holding PARENT/NAME, the same bytes for the same contents
# whatever the file times, owners, umask or directory order of the machine: sorted names, every mtime EPOCH,
# owner 0:0, modes normalised (644/755, no group or other write), no gzip name or time. Needs GNU tar (--sort).
reproducible_tar() {
    LC_ALL=C tar --sort=name --format=gnu --mtime="@$4" --owner=0 --group=0 --numeric-owner --mode='u+rw,go+rX,go-w' -C "$1" -cf "$3.tmp" "$2" || return 1
    gzip -n -9 -c "$3.tmp" > "$3" || return 1
    rm -f "$3.tmp"
}

# tar_safe TAR PREFIX: exit 2 unless every member of the archive is a regular file or a
# directory inside PREFIX/ (no absolute path, no empty, . or .. component, no link or device) and no name occurs twice (tar -x keeps
# the last copy, tar -xO prints all of them, so a hash of the second would not be the file that is unpacked).
tar_safe() {
    ts=$(mktemp -d "${TMPDIR:-/tmp}/tar-safe.XXXXXX")
    tar -tf "$1" > "$ts/names" 2> /dev/null || { rm -rf "$ts"; die 2 "$1 is not a readable archive"; }
    tar -tvf "$1" 2> /dev/null | cut -c1 > "$ts/types"
    bad=$(grep -Ev "^$2(/|\$)" "$ts/names" | head -n1 || true)
    badpath=$(grep -E '(^|/)\.\.(/|$)|^/|//|(^|/)\.(/|$)' "$ts/names" | head -n1 || true)
    badtype=$(grep -v '^[-d]$' "$ts/types" | head -n1 || true)
    dup=$(sed -e 's|^\./||' -e 's|/$||' "$ts/names" | LC_ALL=C sort | uniq -d | head -n1)
    lines=$(wc -l < "$ts/names")
    lines2=$(wc -l < "$ts/types")
    rm -rf "$ts"
    [ -z "$bad" ] || die 2 "$1: member outside $2/: $bad"
    [ -z "$badpath" ] || die 2 "$1: unsafe path: $badpath"
    [ -z "$badtype" ] || die 2 "$1: a member is not a regular file or a directory"
    [ -z "$dup" ] || die 2 "$1: the member $dup is in the archive twice"
    [ "$lines" = "$lines2" ] || die 2 "$1: unreadable listing"
}

# check_repo_tar TAR [deltas]: the member names of a repo/ archive are those of an honest OSTree repository (flatpak 1.14.6, ostree
# 2024.5): only the characters of hex object names, ref names and base64 delta names; only these entries at the top of repo/
# (deltas and delta-indexes only with "deltas": the unsigned build and the prepared repository may have them, the signed one only
# once --finish has made its delta, see check_signed_deltas); and no file in refs/ but the heads of the four refs (none under refs/mirrors or refs/remotes). Exit 2 otherwise. Not for
# the Linux tarball, whose file names are the app's.
check_repo_tar() {
    crt=$(tar -tf "$1" 2> /dev/null) || die 2 "$1 is not a readable archive"
    crt_bad=$(printf '%s\n' "$crt" | LC_ALL=C grep -v '^[A-Za-z0-9._+/-]*$' | head -n1 | tr -c 'A-Za-z0-9._+/\n-' '?' || true)
    [ -z "$crt_bad" ] || die 2 "$1: a member name has characters that an OSTree repository does not use: $crt_bad"
    crt_ok="config objects refs state tmp extensions .lock summary summary.sig summary.idx summary.idx.sig summaries"
    if [ "${2:-}" = deltas ]; then crt_ok="$crt_ok deltas delta-indexes"; fi
    crt_extra=$(printf '%s\n' "$crt" | awk -F/ '$2 != "" { print $2 }' | LC_ALL=C sort -u | unknown_keys "$crt_ok" | tr '\n' ' ')
    [ -z "$crt_extra" ] || die 2 "$1: entries at the top of repo/ that an OSTree repository of this release does not have: $crt_extra"
    crt_extra=$(printf '%s\n' "$crt" | awk '/^repo\/refs\// && !/\/$/' | unknown_keys "repo/refs/heads/$APP_REF repo/refs/heads/$DEBUG_REF repo/refs/heads/appstream/x86_64 repo/refs/heads/appstream2/x86_64" | tr '\n' ' ')
    [ -z "$crt_extra" ] || die 2 "$1: files in refs/ that are not the heads of the four refs: $crt_extra"
}

# extract_repo_tar TAR DIR [deltas]: unpacks a repo/ archive after tar_safe and check_repo_tar.
extract_repo_tar() {
    tar_safe "$1" repo
    check_repo_tar "$1" "${3:-}"
    mkdir -p "$2"
    tar -C "$2" --no-same-owner --no-same-permissions -xf "$1" || die 2 "cannot unpack $1"
    [ -d "$2/repo/objects" ] || die 2 "$1 holds no OSTree repository"
}

# delta_b64 HEX: a commit as OSTree writes it in the path of a static delta (base64, no padding, "/" as "_").
delta_b64() { python3 -I -c 'import base64, sys; print(base64.b64encode(bytes.fromhex(sys.argv[1])).decode().rstrip("=").replace("/", "_"))' "$1"; }

# delta_dir FROM TO, delta_index TO: where a repository keeps the static delta between two commits, and the index of the deltas to TO.
delta_dir() { dd_f=$(delta_b64 "$1") && dd_t=$(delta_b64 "$2") && printf 'deltas/%s/%s-%s\n' "$(printf '%s' "$dd_f" | cut -c1-2)" "$(printf '%s' "$dd_f" | cut -c3-)" "$dd_t"; }
delta_index() { di_t=$(delta_b64 "$1") && printf 'delta-indexes/%s/%s.index\n' "$(printf '%s' "$di_t" | cut -c1-2)" "$(printf '%s' "$di_t" | cut -c3-)"; }

# check_deltas REPO [FROM TO SHA]: the static deltas of REPO are none (no FROM) or exactly one, FROM to TO, with its one index and no
# other file or folder under deltas/ and delta-indexes/: the folder holds the superblock, whose SHA-256 is SHA, and numbered parts.
# Reads names and one hash; it parses nothing (--finish tries the delta with ostree).
check_deltas() {
    cd_have=$(cd "$1" && find deltas delta-indexes -printf '%y %p\n' 2> /dev/null | LC_ALL=C sort)
    if [ -z "${2:-}" ]; then
        [ -z "$cd_have" ] || die 2 "$1: static deltas in a repository that has none"
        return 0
    fi
    is_hex "$2" 64 && is_hex "$3" 64 && is_hex "$4" 64 || die 2 "check_deltas: not a commit or a hash"
    cd_dir=$(delta_dir "$2" "$3") && cd_idx=$(delta_index "$3") || die 2 "$1: cannot name the static delta"
    cd_extra=$(printf '%s\n' "$cd_have" | awk -v d="$cd_dir" -v i="$cd_idx" '
        function up(p) { sub(/\/[^\/]*$/, "", p); return p }
        BEGIN { ok["d deltas"] = ok["d delta-indexes"] = ok["d " up(d)] = ok["d " d] = ok["d " up(i)] = ok["f " i] = 1 }
        !($0 in ok) && !(index($0, "f " d "/") == 1 && substr($0, length(d) + 4) ~ /^(superblock|[0-9]+)$/) { print; exit }')
    [ -z "$cd_extra" ] || die 2 "$1: a static delta file or folder that is not the one from $2 to $3: ${cd_extra#* }"
    printf '%s\n' "$cd_have" | grep -qxF "f $cd_idx" || die 2 "$1: the index of the static delta to $3 is missing"
    [ -f "$1/$cd_dir/superblock" ] && [ ! -L "$1/$cd_dir/superblock" ] || die 2 "$1: the static delta from $2 to $3 has no superblock"
    [ "$(sha256_of "$1/$cd_dir/superblock")" = "$4" ] || die 2 "$1: the superblock of the static delta is not the recorded one"
}

# check_signed_deltas REPO RECORD: REPO has the static deltas that RECORD (flatpak-signed.txt of --finish) says: for a site, the one
# from the published app commit to the new one, with the recorded SHA-256 of its superblock; for any other mode, none.
check_signed_deltas() {
    csd_sha=$(kv_get "$2" delta_superblock_sha256)
    if [ "$(kv_get "$2" mode)" = site ]; then
        is_hex "$csd_sha" 64 || die 2 "$2: a release for gh-pages has no delta_superblock_sha256"
        check_deltas "$1" "$(kv_get "$2" base_app_commit)" "$(kv_get "$2" app_commit)" "$csd_sha"
    else
        [ -z "$csd_sha" ] || die 2 "$2: only a release for gh-pages has a static delta"
        check_deltas "$1"
    fi
}

# repo_refs REPO: the refs of an OSTree repository, one per line, sorted.
repo_refs() { ostree --repo="$1" refs | LC_ALL=C sort; }

# check_refs REPO: only the app, its Debug extension and the appstream refs, the first two always there.
check_refs() {
    refs=$(repo_refs "$1")
    printf '%s\n' "$refs" | grep -qx "$APP_REF" || die 2 "$1: ref $APP_REF is missing"
    printf '%s\n' "$refs" | grep -qx "$DEBUG_REF" || die 2 "$1: ref $DEBUG_REF is missing"
    extra=$(printf '%s\n' "$refs" | grep -vxF -e "$APP_REF" -e "$DEBUG_REF" -e appstream/x86_64 -e appstream2/x86_64 || true)
    [ -z "$extra" ] || die 2 "$1: unexpected refs: $extra"
}

# check_commit_content REPO VERSION: the app commit holds a metainfo with VERSION on top and metadata of the app.
check_commit_content() {
    top=$(ostree --repo="$1" cat "$APP_REF" "/files/share/metainfo/$APP_ID.metainfo.xml" 2> /dev/null | awk '/<release / && !d { v = $0; sub(/.*version="/, "", v); sub(/".*/, "", v); print v; d = 1 }') || true
    [ "$top" = "$2" ] || die 2 "$1: the metainfo of the app commit has ${top:-no release} on top, not $2"
    name=$(ostree --repo="$1" cat "$APP_REF" /metadata 2> /dev/null | sed -n 's/^name=//p' | head -n1) || true
    [ "$name" = "$APP_ID" ] || die 2 "$1: the app metadata names ${name:-nothing}, not $APP_ID"
    dname=$(ostree --repo="$1" cat "$DEBUG_REF" /metadata 2> /dev/null | sed -n 's/^name=//p' | head -n1) || true
    [ "$dname" = "$APP_ID.Debug" ] || die 2 "$1: the Debug metadata names ${dname:-nothing}"
    xa=$(ostree --repo="$1" show --print-metadata-key=xa.metadata "$APP_REF" 2> /dev/null | sed 's/\\n/\n/g' | sed -n 's/^.*name=//p' | head -n1) || true
    [ "$xa" = "$APP_ID" ] || die 2 "$1: xa.metadata names ${xa:-nothing}, not $APP_ID"
}

# check_unsigned_repo REPO VERSION: what the build job hands over: sound, only the expected refs, no signature.
check_unsigned_repo() {
    ostree --repo="$1" fsck > /dev/null 2>&1 || die 2 "$1: ostree fsck failed"
    check_refs "$1"
    for r in "$APP_REF" "$DEBUG_REF"; do
        s=$(ostree --repo="$1" show --print-detached-metadata-key=ostree.gpgsigs "$r" 2> /dev/null || true)
        [ -z "$s" ] || die 2 "$1: $r is already signed"
    done
    check_commit_content "$1" "$2"
}

# repo_config: the config of every repository of the release, to the byte: what "ostree init --mode=archive-z2" and flatpak
# build-update-repo write, and what the published repository has. The file is not signed, but every ostree and flatpak call
# reads it, and flatpak build-update-repo copies [flatpak] redirect-url, gpg-keys and title from it into the summary that
# the key signs: it is refused, never rewritten.
repo_config() { printf '[core]\nrepo_version=1\nmode=archive-z2\nindexed-deltas=true\n'; }

# check_repo_config REPO: succeeds if the config of REPO is a plain file with exactly the bytes of repo_config.
check_repo_config() { [ -f "$1/config" ] && [ ! -L "$1/config" ] && repo_config | cmp -s - "$1/config"; }

# The metadata keys of an honest run (flatpak 1.14.6, ostree 2024.5): exactly these on the new app and Debug commits of
# build-commit-from and on the appstream commits of build-update-repo; for the summary of build-update-repo the allowed
# ones (static deltas are listed only when there are some). New versions of flatpak add keys (xa.title, xa.redirect-url,
# xa.gpg-keys, ...): a fixed list fails closed.
# shellcheck disable=SC2034
APP_KEYS="ostree.collection-binding ostree.ref-binding xa.download-size xa.from_commit xa.installed-size xa.metadata xa.ref"
# shellcheck disable=SC2034
APPSTREAM_KEYS="ostree.collection-binding ostree.ref-binding"
# shellcheck disable=SC2034
SUMMARY_KEYS="ostree.summary.mode ostree.summary.tombstone-commits ostree.summary.indexed-deltas ostree.summary.last-modified ostree.static-deltas xa.cache-version xa.cache xa.sparse-cache"

# commit_keys REPO COMMIT, summary_keys REPO: the metadata keys, one per line (a key with a newline in it is listed as two
# lines, which no list below allows).
commit_keys() { ostree --repo="$1" show --list-metadata-keys "$2"; }
summary_keys() { ostree --repo="$1" summary --list-metadata-keys; }

# unknown_keys "KEY..." < LIST: the lines of LIST that are not one of the KEYs.
unknown_keys() { awk -v ok="$1" 'BEGIN { n = split(ok, a, " "); for (i = 1; i <= n; i++) known[a[i]] = 1 } !($0 in known)'; }

# keys_are "KEY..." < LIST: the lines of LIST, sorted, are exactly the KEYs (duplicates count).
keys_are() { [ "$(LC_ALL=C sort)" = "$(printf '%s\n' "$1" | tr ' ' '\n' | LC_ALL=C sort)" ]; }

# xa_sum REPO REF: SHA-256 of the printed xa.ref, xa.metadata and xa.installed-size of the head commit of a ref. flatpak
# build-commit-from keeps these as the build made them (it adds xa.from_commit, the commit of the build), so the sum of the
# new commit is the one of the unsigned build. Not xa.download-size: build-commit-from keeps the objects the published
# repository holds already and takes the sizes of their compressed bytes, which another build image may have written
# differently (see download_size).
xa_sum() {
    for xs_k in xa.ref xa.metadata xa.installed-size; do
        printf '%s=' "$xs_k"
        ostree --repo="$1" show --print-metadata-key="$xs_k" "$2" 2> /dev/null || echo none
    done | sha256sum | cut -d' ' -f1
}

# tree_objects REPO COMMIT: a line "CONTENT_SIZE FILEZ_SIZE CHECKSUM PATH" for every entry of the tree of COMMIT that is not a
# directory (a file that occurs twice is listed twice): its size as content and the size on disk of its .filez object. REPO
# must be an archive repository; fails with a message if it is not, if an object is missing or if a line of the listing is
# not an entry.
tree_objects() {
    to_ls=$(ostree --repo="$1" ls -R -C "$2" 2> /dev/null) || { echo "tree_objects: cannot list $2 in $1" >&2; return 1; }
    { (cd "$1/objects" 2> /dev/null && find . -mindepth 2 -maxdepth 2 -type f -name '*.filez' -printf 'size %P %s\n') || true; printf '%s\n' "$to_ls" | sed 's/^/entry /'; } | awk '
        $1 == "size" { n = $2; sub(/\//, "", n); sub(/\.filez$/, "", n); if (length(n) == 64 && n !~ /[^0-9a-f]/ && substr($2, 3, 1) == "/") size[n] = $3; next }
        $2 ~ /^d/ { next }
        $2 !~ /^[-l][0-7]+$/ || length($6) != 64 || $6 ~ /[^0-9a-f]/ { print "tree_objects: unreadable entry: " $0 > "/dev/stderr"; bad = 1; exit }
        !($6 in size) { print "tree_objects: no .filez object for " $6 " (not an archive repository, or an object is missing)" > "/dev/stderr"; bad = 1; exit }
        { p = $0; for (i = 1; i <= 6; i++) sub(/^ *[^ ]+/, "", p); sub(/^ +/, "", p); print $5, size[$6], $6, p }
        END { if (bad) exit 1 }'
}

# download_size REPO COMMIT: the xa.download-size that flatpak (1.14.6) writes for COMMIT, from the objects of REPO: the sizes
# on disk of the .filez file of every entry of the tree that is not a directory, each entry counted (a file that occurs twice
# counts twice). Fails like tree_objects.
download_size() {
    ds_t=$(tree_objects "$1" "$2") || return 1
    printf '%s\n' "$ds_t" | awk '{ total += $2 } END { printf "%.0f\n", total }'
}

# object_bound REPO COMMIT: succeeds if the .filez of every entry of the tree of COMMIT that is not a directory is at most its
# content size + content size / 256 + 1024 bytes, plus the length of the target of a symbolic link: deflate adds 0.03 % at worst
# and the header a few dozen bytes (the real objects of v1.9.5 are at most 39 bytes over their content).
# Otherwise prints the first entry that is bigger, with both sizes, and fails. Stored or empty deflate blocks and other padding
# change no checksum, and clients download them (xa.download-size counts them, so that check does not see them).
object_bound() {
    ob_t=$(tree_objects "$1" "$2") || return 1
    printf '%s\n' "$ob_t" | awk 'NF >= 4 {
        max = $1 + int($1 / 256) + 1024
        target = $0; if (sub(/^.* -> /, "", target)) max += length(target)
        if ($2 > max) { printf "%s (%s): %s bytes compressed for %s bytes of content, at most %.0f\n", $4, $3, $2, $1, max; bad = 1; exit }
    } END { exit (bad ? 1 : 0) }'
}

# objects_kept REPO BASE: every object file that REPO and BASE both have, at the same path under objects/, is byte for byte the
# same. Otherwise prints the first path that is not (relative to the repository) and fails. flatpak build-commit-from and
# build-update-repo add objects and prune some but never rewrite one they find, so an honest preparation of a published
# repository passes; an object only one of them has is not compared.
objects_kept() {
    [ -d "$1/objects" ] && [ -d "$2/objects" ] || return 1
    ok_t=$(mktemp -d "${TMPDIR:-/tmp}/objects-kept.XXXXXX") || return 1
    # find on its own, so that a directory it cannot read fails the check instead of hiding its objects
    if (cd "$1" && find objects -type f) > "$ok_t/a.found" && (cd "$2" && find objects -type f) > "$ok_t/b.found" \
        && LC_ALL=C sort "$ok_t/a.found" > "$ok_t/a" && LC_ALL=C sort "$ok_t/b.found" > "$ok_t/b" && LC_ALL=C comm -12 "$ok_t/a" "$ok_t/b" > "$ok_t/both"; then
        ok_bad=""
        while IFS= read -r ok_f; do
            cmp -s "$1/$ok_f" "$2/$ok_f" || { ok_bad=$ok_f; break; }
        done < "$ok_t/both"
    else
        ok_bad="(cannot list the objects)"
    fi
    rm -rf "$ok_t"
    [ -z "$ok_bad" ] || { printf '%s\n' "$ok_bad"; return 1; }
}

# commit_time REPO COMMIT: the date of a commit, in seconds since 1970; fails if there is none.
commit_time() {
    ct=$(ostree --repo="$1" show "$2" | sed -n 's/^Date: *//p' | head -n1)
    [ -n "$ct" ] && date -u -d "$ct" +%s
}

# chain_ok REPO COMMIT BASE: COMMIT is BASE (published already) or its parent is BASE (BASE empty: it has no parent).
chain_ok() {
    [ -z "$3" ] || [ "$2" != "$3" ] || return 0
    cp_par=$(ostree --repo="$1" rev-parse "$2^" 2> /dev/null) || cp_par=""
    [ "$cp_par" = "$3" ]
}

# content_sum REPO REF: the content checksum of the head commit of a ref (the same for a commit and its signed copy).
content_sum() { ostree --repo="$1" log "$2" | sed -n 's/^ContentChecksum: *//p' | head -n1; }

# summary_refs REPO: the refs listed in the summary, sorted.
summary_refs() { ostree --repo="$1" summary --view 2> /dev/null | sed -n 's/^\* //p' | LC_ALL=C sort; }

# verify_signed_repo REPO PUBKEY SCRATCH VERSION: pulls the repository like a client that has only the public key
# (commits and summary must be signed by it) and checks refs and content. Prints nothing; exits 2 on a failure.
verify_signed_repo() {
    rm -rf "$3/chk"
    mkdir -p "$3"
    ostree --repo="$3/chk" init --mode=archive || die 2 "cannot create a scratch repository"
    ostree --repo="$3/chk" remote add --set=gpg-verify=true --set=gpg-verify-summary=true --gpg-import="$2" chk "file://$1" ||
        die 2 "cannot import the public key"
    check_refs "$1"
    want=$(repo_refs "$1")
    [ "$(summary_refs "$1")" = "$want" ] || die 2 "$1: the summary lists other refs than the repository"
    # shellcheck disable=SC2086
    ostree --repo="$3/chk" pull --untrusted chk $want > "$3/pull.log" 2>&1 || {
        sed 's/^/    /' "$3/pull.log" >&2
        die 2 "$1: the signed repository does not verify with the public key"
    }
    ostree --repo="$3/chk" fsck > /dev/null 2>&1 || die 2 "$1: ostree fsck failed after the pull"
    for r in $want; do
        ostree --repo="$3/chk" rev-parse "$r" > /dev/null || die 2 "$1: $r was not pulled"
        [ "$(ostree --repo="$3/chk" rev-parse "$r")" = "$(ostree --repo="$1" rev-parse "$r")" ] || die 2 "$1: $r differs after the pull"
        # The pull (depth 0) fetched and verified the head commit of the ref only: check that the head has a signature.
        s=$(ostree --repo="$1" show --print-detached-metadata-key=ostree.gpgsigs "$r" 2> /dev/null || true)
        [ -n "$s" ] || die 2 "$1: $r has no signature"
    done
    check_commit_content "$3/chk" "$4"
}

# pubkey_fpr FILE: the fingerprint of the key in a public key file, upper case; empty unless the file holds
# exactly one public primary key and nothing secret (a second key in a file meant to hold one is an error for
# the caller, which compares the result with the pinned fingerprint).
pubkey_fpr() {
    h=$(mktemp -d "${TMPDIR:-/tmp}/pubfpr.XXXXXX")
    chmod 700 "$h"
    f=$(gpg --homedir "$h" --batch --quiet --show-keys --with-colons "$1" 2> /dev/null |
        awk -F: '/^pub:/ { n++; w = 1; next } /^(sec|ssb):/ { bad = 1 } /^fpr:/ && w { f = $10; w = 0 } END { if (n == 1 && !bad && f != "") print f }') || true
    gpgconf --homedir "$h" --kill all > /dev/null 2>&1 || true
    rm -rf "$h"
    printf '%s\n' "$f" | tr 'a-f' 'A-F'
}

# repo_key_file REPOFILE OUT: writes the key of a .flatpakrepo (GPGKey, base64) to OUT.
repo_key_file() {
    k=$(sed -n 's/^GPGKey=//p' "$1" | head -n1)
    [ -n "$k" ] || die 2 "no GPGKey in $1"
    printf '%s' "$k" | base64 -d > "$2" 2> /dev/null || die 2 "the key in $1 is not valid base64"
}
