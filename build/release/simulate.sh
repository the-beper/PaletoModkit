#!/bin/sh
# Simulates the release pipeline (the jobs of .github/workflows/release.yml) with the real scripts of
# build/, a throwaway git remote, the gh stub, and throwaway signing keys: no network, no GitHub, and nothing
# of the real home or Flatpak installation. Prints "PASS name" or "FAIL name: why" per scenario.
#   sh build/release/simulate.sh [scenario...]     (no argument: all of them; -l lists them)
#   SIM_BASE=dir   where the scratch tree goes (default $TMPDIR or /tmp; a disk is kinder than a tmpfs)
#   KEEP=1         keep the scratch tree; VERBOSE=1 print the logs of a failed scenario
# Needs flatpak, ostree, gpg, git, jq, tar, curl; exits 77 (skipped) if one is missing. Exit 1 if a scenario fails.
# What it cannot do: run the container builds (podman) and the real appimagetool: the build outputs are
# synthetic, structurally valid files (lib-fixture.sh); the scripts that check them are the real ones.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
BUILD=$(cd "$HERE/.." && pwd)
for t in flatpak ostree gpg git jq tar curl base64; do
    command -v "$t" > /dev/null || { echo "SKIP: $t is needed"; exit 77; }
done
# shellcheck source=/dev/null
. "$HERE/testdata/lib-fixture.sh"

SIM=$(mktemp -d "${SIM_BASE:-${TMPDIR:-/tmp}}/rs.XXXXXX")
cleanup() {
    for h in "$SIM"/rt/*/gnupg.* "$SIM"/keys/*.home; do
        [ -d "$h" ] && gpgconf --homedir "$h" --kill all > /dev/null 2>&1 || true
    done
    if [ "${KEEP:-}" = 1 ]; then echo "kept $SIM"; else rm -rf "$SIM"; fi
}
trap cleanup EXIT
fx_env "$SIM"
LIVE=$SIM/live
TPL=$SIM/tpl
KEYS=$SIM/keys
CW=$SIM/cw.git
BIN=$SIM/bin
mkdir -p "$KEYS" "$BIN" "$SIM/rt" "$SIM/tools"
chmod 700 "$KEYS"
ln -s "$HERE/testdata/fake-gh" "$BIN/gh"
PATH=$BIN:$PATH
APP_ID=io.github.the_beper.PaletoModkit
APP_REF=app/$APP_ID/x86_64/master

# Everything below talks to a local remote and the stub; the scripts check it again (RELEASE_SIM).
unset GITHUB_TOKEN GH_ENTERPRISE_TOKEN
GH_TOKEN=sim-token-not-a-secret
GH_REPO=sim/paleto
GITHUB_REPOSITORY=sim/paleto
REMOTE=file://$LIVE/origin.git
GH_STUB_DIR=$LIVE/stub
GH_STUB_REMOTE=$REMOTE
RELEASE_SIM=1
RELEASE_SIM_GH=$BIN/gh
export GH_TOKEN GH_REPO GITHUB_REPOSITORY REMOTE GH_STUB_DIR GH_STUB_REMOTE RELEASE_SIM RELEASE_SIM_GH PATH
case $REMOTE$GH_REPO in *github.com* | *the-beper*) echo "the simulation must not point at GitHub" >&2; exit 1 ;; esac

kv() { sed -n "s/^$2=//p" "$1" | head -n1; }
in_dir() { (cd "$1" && shift && "$@"); }
# run LOG CMD...: runs, logs, sets RC; never fails
run() { RUNLOG=$1; shift; RC=0; "$@" > "$RUNLOG" 2>&1 || RC=$?; }

# ---- the world ------------------------------------------------------------------------------------------------

write_conf() { # FILE
    cat > "$1" <<CONF
APP_ID=io.github.the_beper.PaletoModkit
FLATPAK_BRANCH=master
SITE_URL=file://$LIVE/site
GITHUB_REPO=sim/paleto
FLATPAK_KEY_FPR=$FPR_K
FLATPAK_RUNTIME=26.08
FLATPAK_IMAGE=example.invalid/image:freedesktop-26.08@sha256:$(printf 'a%.0s' $(seq 64))
SDK_COMMIT=$(printf 'b%.0s' $(seq 64))
RUST_EXT_COMMIT=$(printf 'c%.0s' $(seq 64))
DOTNET_EXT_COMMIT=$(printf 'd%.0s' $(seq 64))
APPIMAGETOOL_URL=file://$SIM/tools/appimagetool
APPIMAGETOOL_SHA256=$(sha256sum "$SIM/tools/appimagetool" | cut -d' ' -f1)
APPIMAGE_RUNTIME_URL=file://$SIM/tools/runtime
APPIMAGE_RUNTIME_SHA256=$(sha256sum "$SIM/tools/runtime" | cut -d' ' -f1)
CODEWALKER_URL=file://$CW
RELEASE_FILES=PaletoModkit-x86_64.tar.gz PaletoModkit-x86_64.AppImage PaletoModkit-x86_64.AppImage.zsync PaletoModkit-x86_64.flatpak
CONF
}

install_hooks() {
    cat > "$LIVE/origin.git/hooks/pre-receive" <<HOOK
#!/bin/sh
while read -r old new ref; do
    if [ "\$ref" = refs/heads/gh-pages ] && [ -e "$LIVE/reject-once" ]; then
        rm -f "$LIVE/reject-once"
        echo "pre-receive: rejected on purpose" >&2
        exit 1
    fi
done
HOOK
    # The "Pages deployment": the site folder follows gh-pages, unless a test says it does not.
    cat > "$LIVE/origin.git/hooks/post-receive" <<HOOK
#!/bin/sh
[ ! -e "$LIVE/nodeploy" ] || exit 0
git rev-parse -q --verify refs/heads/gh-pages > /dev/null || exit 0
# A stale file: the named file of repo/ keeps the bytes it had (a CDN that still serves an older summary).
stale=""
[ ! -e "$LIVE/stale" ] || stale=\$(cat "$LIVE/stale")
if [ -n "\$stale" ] && [ -f "$LIVE/site/repo/\$stale" ]; then cp "$LIVE/site/repo/\$stale" "$LIVE/stale-keep"; else stale=""; fi
rm -rf "$LIVE/site"
mkdir -p "$LIVE/site"
git archive refs/heads/gh-pages | tar -x -C "$LIVE/site"
[ -z "\$stale" ] || cp "$LIVE/stale-keep" "$LIVE/site/repo/\$stale"
HOOK
    chmod +x "$LIVE/origin.git/hooks/pre-receive" "$LIVE/origin.git/hooks/post-receive"
}

checkout() { # DIR REF: a fresh clone at REF, with the submodule
    rm -rf "$1"
    git clone -q "$REMOTE" "$1"
    git -C "$1" checkout -q --detach "$2"
    git -C "$1" submodule update -q --init
}

# commit_release VERSION [MUTATOR]: a commit on main (or $ON_BRANCH) that makes the project VERSION.
commit_release() {
    w=$LIVE/work
    git -C "$w" fetch -q origin
    git -C "$w" checkout -q -B "${ON_BRANCH:-main}" "origin/${ON_BRANCH:-main}" 2> /dev/null || git -C "$w" checkout -q -B "${ON_BRANCH:-main}" origin/main
    fx_set_version "$w" "$1"
    echo "marker-$(fx_nonce)" > "$w/marker.txt"
    if [ -n "${2:-}" ]; then "$2" "$w"; fi
    git -C "$w" add -A
    git -C "$w" commit -q -m "Release $1"
    git -C "$w" push -q origin "HEAD:refs/heads/${ON_BRANCH:-main}"
}
tag_release() { # TAG [COMMIT]
    git -C "$LIVE/work" tag -f -a "$1" -m "$1" "${2:-HEAD}" > /dev/null
    git -C "$LIVE/work" push -q -f origin "refs/tags/$1"
}

# ---- the jobs ---------------------------------------------------------------------------------------------------

RC=0 PIPE_FAIL="" PIPE_PLAN="" RUNLOG=/dev/null
BOOTSTRAP=false
FAKE_FAIL=
FAKE_CWCONV=
SECRET_FILE=

job_validate() { # RUN TAG MODE [EVENT]
    d=$LIVE/runs/$1
    rm -rf "$d"
    mkdir -p "$d"
    event=${4:-push}
    checkout "$d/src" origin/main
    if git -C "$d/src" rev-parse -q --verify "refs/tags/$2^{commit}" > /dev/null; then git -C "$d/src" checkout -q --detach "refs/tags/$2"; fi
    if [ "$event" = push ]; then
        sha=$(git -C "$d/src" rev-parse HEAD)
        ref=refs/tags/$2
    else
        sha=$(git -C "$d/src" rev-parse origin/main)
        ref=refs/heads/main
    fi
    echo "$sha" > "$d/gh-sha"
    echo "$ref" > "$d/gh-ref"
    : > "$d/validate.out"
    run "$d/validate.log" in_dir "$d/src" env GITHUB_OUTPUT="$d/validate.out" GITHUB_SHA="$sha" GITHUB_REF="$ref" BOOTSTRAP="$BOOTSTRAP" \
        sh build/release/validate.sh --tag "$2" --mode "$3" --event "$event"
}

job_build() { # RUN
    d=$LIVE/runs/$1
    commit=$(kv "$d/validate.out" commit)
    checkout "$d/build" "$commit"
    run "$d/check-head.log" in_dir "$d/build" sh build/release/validate.sh --check-head "$commit"
    [ "$RC" = 0 ] || return 0
    RC=0
    if [ "$(kv "$d/validate.out" build_linux)" = true ]; then
        [ "${FAKE_FAIL:-}" != linux ] || { RC=1; echo "the Linux build failed" > "$d/build-linux.log"; return 0; }
        fx_linux "$d/build" "$d/linux" "${FAKE_CWCONV:-}"
    fi
    [ "${FAKE_FAIL:-}" != flatpak ] || { RC=1; echo "the Flatpak build failed" > "$d/build-flatpak.log"; return 0; }
    fx_flatpak "$d/build" "$d/fp"
}

job_verify() { # RUN
    d=$LIVE/runs/$1
    linux=""
    [ ! -d "$d/linux" ] || linux=$d/linux
    : > "$d/verify.gho"
    run "$d/verify.log" in_dir "$d/build" env GITHUB_OUTPUT="$d/verify.gho" sh build/release/verify.sh builds --tag "$(kv "$d/validate.out" tag)" --commit "$(kv "$d/validate.out" commit)" \
        ${linux:+--linux "$linux"} --flatpak "$d/fp" --out "$d/verified"
    # the job output: the later jobs check the manifest they download against it
    MANIFEST_SHA256=$(kv "$d/verify.gho" manifest_sha256)
    export MANIFEST_SHA256
}

# The signing, as four jobs on four machines (own RUNNER_TEMP each): they share only the files of the run artifacts (prepared, checked,
# signres) and the hashes of the job outputs (verify.gho, check.gho, sign.gho). SECRET_FILE says which key the sign job has.
sign_ctx() { # RUN: d, tag, commit, m and the arguments of the jobs
    d=$LIVE/runs/$1
    tag=$(kv "$d/validate.out" tag)
    commit=$(kv "$d/validate.out" commit)
    sign_args="--tag $tag --commit $commit"
    m=$d/verified/release-manifest.txt
    boot=""
    [ "$BOOTSTRAP" != true ] || boot=--bootstrap
}

# job_prepare RUN: no secret
job_prepare() {
    sign_ctx "$1"
    rt=$SIM/rt/$1
    rm -rf "$rt" "$d/prepared"
    mkdir -p "$rt"
    case $tag in
        *-rc.*) site="--fresh" ;;
        *)
            run "$d/pages.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/pages.sh fetch "$rt/pages" $boot
            [ "$RC" = 0 ] || return 0
            site="--site $rt/pages $boot"
            ;;
    esac
    : > "$d/prepare.gho"
    # shellcheck disable=SC2086
    run "$d/sign-prepare.log" in_dir "$d/build" env RUNNER_TEMP="$rt" GITHUB_OUTPUT="$d/prepare.gho" sh build/flatpak/sign-repo.sh --prepare $sign_args --manifest "$m" \
        --unsigned "$d/fp/flatpak-unsigned-repo.tar" $site --work "$rt/prepwork" --out "$d/prepared"
    # PREPARED_HOOK DIR: a function that edits the output of --prepare, as a compromised prepare job would (which also pins what it wrote)
    if [ "$RC" = 0 ] && [ -n "${PREPARED_HOOK:-}" ]; then
        "$PREPARED_HOOK" "$d/prepared"
        echo "prepared_sha256=$(sha256sum "$d/prepared/flatpak-prepared.txt" | cut -d' ' -f1)" > "$d/prepare.gho"
    fi
}

# job_check RUN: gh-pages fetched again (stable), everything checked before the key; no secret
job_check() {
    sign_ctx "$1"
    ct=$SIM/rt/$1-check
    rm -rf "$ct" "$d/checked"
    mkdir -p "$ct"
    : > "$d/check.gho"
    case $tag in
        *-rc.*) csite="--fresh" ;;
        *)
            run "$d/pages2.log" in_dir "$d/build" env RUNNER_TEMP="$ct" sh build/release/pages.sh fetch "$ct/pages" $boot
            [ "$RC" = 0 ] || return 0
            csite="--site $ct/pages $boot"
            ;;
    esac
    # shellcheck disable=SC2086
    run "$d/sign-check.log" in_dir "$d/build" env RUNNER_TEMP="$ct" MANIFEST_SHA256="$(kv "$d/verify.gho" manifest_sha256)" PREPARED_SHA256="$(kv "$d/prepare.gho" prepared_sha256)" GITHUB_OUTPUT="$d/check.gho" \
        sh build/flatpak/sign-repo.sh --check-prepared $sign_args --manifest "$m" --in "$d/prepared" --work "$ct/checkwork" --out "$d/checked" $csite --check-remote
}

# job_sign RUN: the artifact of the check job, unpacked without the key (step 1), then signed (the Sign step)
job_sign() {
    sign_ctx "$1"
    st=$SIM/rt/$1-sign
    rm -rf "$st" "$d/signres"
    mkdir -p "$st"
    : > "$d/sign.gho"
    secret=$(cat "${SECRET_FILE:-$KEYS/K.sec}")
    run "$d/sign-unpack.log" in_dir "$d/build" env RUNNER_TEMP="$st" CHECKED_SHA256="$(kv "$d/check.gho" checked_sha256)" PREPARED_SHA256="$(kv "$d/prepare.gho" prepared_sha256)" \
        sh build/flatpak/sign-repo.sh --unpack $sign_args --in "$d/checked" --work "$st/signwork"
    if [ "$RC" = 0 ]; then
        run "$d/sign-sign.log" in_dir "$d/build" env RUNNER_TEMP="$st" GITHUB_OUTPUT="$d/sign.gho" FLATPAK_GPG_PRIVATE_KEY="$secret" \
            sh build/flatpak/sign-repo.sh --sign $sign_args --work "$st/signwork" --out "$d/signres"
    fi
    sj=$RC
    in_dir "$d/build" env RUNNER_TEMP="$st" sh build/flatpak/sign-repo.sh --cleanup --work "$st/signwork" > "$d/cleanup.log" 2>&1 || true
    RC=$sj
}

# job_finish RUN: no secret, another machine
job_finish() {
    sign_ctx "$1"
    ft=$SIM/rt/$1-fin
    rm -rf "$ft"
    mkdir -p "$ft"
    : > "$d/finish.gho"
    run "$d/sign-finish.log" in_dir "$d/build" env RUNNER_TEMP="$ft" MANIFEST_SHA256="$(kv "$d/verify.gho" manifest_sha256)" CHECKED_SHA256="$(kv "$d/check.gho" checked_sha256)" PREPARED_SHA256="$(kv "$d/prepare.gho" prepared_sha256)" \
        RESULT_SHA256="$(kv "$d/sign.gho" result_sha256)" GITHUB_OUTPUT="$d/finish.gho" \
        sh build/flatpak/sign-repo.sh --finish $sign_args --manifest "$m" --in "$d/signres" --checked "$d/checked" --work "$ft/finwork" --out "$d/signed"
}

# signing_jobs RUN: prepare, check, sign, finish and attest in order, stopping at the first that fails (SIGN_FAIL names it); sign.log has the logs of the first four
SIGN_FAIL=""
signing_jobs() {
    SIGN_FAIL=""
    rm -f "$LIVE/runs/$1"/sign-*.log
    for j in prepare check sign finish attest; do
        "job_$j" "$1"
        [ "$RC" = 0 ] || { SIGN_FAIL=$j; break; }
    done
    cat "$LIVE/runs/$1"/sign-prepare.log "$LIVE/runs/$1"/sign-check.log "$LIVE/runs/$1"/sign-unpack.log "$LIVE/runs/$1"/sign-sign.log "$LIVE/runs/$1"/sign-finish.log > "$LIVE/runs/$1/sign.log" 2> /dev/null || true
}

# stage_in RUN DIR: the artifacts of the earlier jobs in one folder, as the attest and publish jobs download them
stage_in() {
    d=$LIVE/runs/$1
    rm -rf "$2"
    mkdir -p "$2"
    [ ! -d "$d/linux" ] || cp "$d"/linux/PaletoModkit-x86_64.* "$2/"
    cp "$d/verified/release-manifest.txt" "$2/"
    cp "$d"/signed/* "$2/"
}

# job_attest RUN: the files that the records pin, checked and then signed (a line of the stub per file, as the action would sign them).
# ATTEST_NONE=1 signs nothing, ATTEST_DROP=NAME leaves that file out, ATTEST_REF=REF signs for another ref than the run's.
job_attest() {
    d=$LIVE/runs/$1
    RC=0
    [ "$(kv "$d/validate.out" build_linux)" = true ] || return 0
    rm -rf "$d/attest"
    stage_in "$1" "$d/in-attest"
    : > "$d/attest.gho"
    run "$d/attest.log" in_dir "$d/build" env RUNNER_TEMP="$SIM/rt/$1" MANIFEST_SHA256="$(kv "$d/verify.gho" manifest_sha256)" SIGNED_SHA256="$(kv "$d/finish.gho" signed_sha256)" GITHUB_OUTPUT="$d/attest.gho" \
        sh build/release/verify.sh files --tag "$(kv "$d/validate.out" tag)" --commit "$(kv "$d/validate.out" commit)" --in "$d/in-attest" --out "$d/attest"
    [ "$RC" = 0 ] || return 0
    [ -z "${ATTEST_NONE:-}" ] || return 0
    [ "$(kv "$d/attest.gho" attest_count)" = "$(find "$d/attest" -type f | wc -l)" ] || { RC=1; echo "attest_count is not the number of files" >> "$d/attest.log"; return 0; }
    for f in "$d"/attest/*; do
        [ -f "$f" ] || continue
        [ "$(basename "$f")" != "${ATTEST_DROP:-}" ] || continue
        echo "$(sha256sum "$f" | cut -d' ' -f1) $(cat "$d/gh-sha") ${ATTEST_REF:-$(cat "$d/gh-ref")}" >> "$GH_STUB_DIR/attestations"
    done
}

job_publish() { # RUN MODE
    d=$LIVE/runs/$1
    mode=${2:-release}
    stage_in "$1" "$d/in"
    boot=""
    [ "$BOOTSTRAP" != true ] || boot=--bootstrap
    run "$d/publish.log" in_dir "$d/build" env RUNNER_TEMP="$SIM/rt/$1" MANIFEST_SHA256="$(kv "$d/verify.gho" manifest_sha256)" SIGNED_SHA256="$(kv "$d/finish.gho" signed_sha256)" PAGES_WAIT=3 PAGES_POLL=1 ATTEST_POLL=0 RELEASE_WAIT=6 RELEASE_POLL=1 GITHUB_RUN_ID="$1" GITHUB_RUN_ATTEMPT=1 \
        GITHUB_SHA="$(cat "$d/gh-sha")" GITHUB_REF="$(cat "$d/gh-ref")" \
        sh build/release/publish.sh --mode "$mode" --tag "$(kv "$d/validate.out" tag)" --commit "$(kv "$d/validate.out" commit)" --in "$d/in" $boot
}

# pipeline RUN TAG MODE [EVENT [UNTIL]]: the jobs in order, stopping at the first that fails (like "needs").
# Sets RC and PIPE_FAIL (the job that failed, empty if none), PIPE_PLAN.
pipeline() {
    n=$1 tag=$2 mode=$3 event=${4:-push} until=${5:-publish}
    PIPE_FAIL="" PIPE_PLAN=""
    job_validate "$n" "$tag" "$mode" "$event"
    [ "$RC" = 0 ] || { PIPE_FAIL=validate; return 0; }
    PIPE_PLAN=$(kv "$LIVE/runs/$n/validate.out" plan)
    [ "$PIPE_PLAN" != noop ] || return 0
    [ "$until" != validate ] || return 0
    job_build "$n"
    [ "$RC" = 0 ] || { PIPE_FAIL=build; return 0; }
    job_verify "$n"
    [ "$RC" = 0 ] || { PIPE_FAIL=verify; return 0; }
    [ "$(kv "$LIVE/runs/$n/validate.out" publish)" = true ] || return 0
    [ "$until" != verify ] || return 0
    signing_jobs "$n"
    [ "$RC" = 0 ] || { PIPE_FAIL=$SIGN_FAIL; return 0; }
    [ "$until" != sign ] || return 0
    job_publish "$n" "$mode"
    [ "$RC" = 0 ] || { PIPE_FAIL=publish; return 0; }
}

# ---- assertions and state ---------------------------------------------------------------------------------------

fail() { echo "$*" >> "$FAILFILE"; }
assert_eq() { [ "$2" = "$3" ] || fail "$1: expected '$2', got '$3'"; }
assert_rc() { assert_eq "$1 exit code" "$2" "$RC"; }
assert_file() { [ -e "$2" ] || fail "$1: $2 is missing"; }
assert_log() { # LOGFILE PATTERN
    grep -q -- "$2" "$1" 2> /dev/null || fail "the log $(basename "$1") does not say '$2'"
}
# the id of the release of a tag in the stub
stub_rel() { for x in "$GH_STUB_DIR"/rel/*; do [ -d "$x" ] && [ "$(cat "$x/tag")" = "$1" ] && basename "$x"; done; return 0; }
stub_field() { cat "$GH_STUB_DIR/rel/$(stub_rel "$1")/$2" 2> /dev/null || echo none; }
stub_assets() { find "$GH_STUB_DIR/rel/$(stub_rel "$1")/assets" -type f -not -name '*.meta' 2> /dev/null | wc -l; }
# a picture of everything a publish could change
snapshot() {
    git ls-remote "$REMOTE"
    (cd "$GH_STUB_DIR" 2> /dev/null && find . -type f -not -name log | LC_ALL=C sort | xargs -r sha256sum)
    (cd "$LIVE/site" 2> /dev/null && find . -type f -not -path './repo/*' | LC_ALL=C sort | xargs -r sha256sum)
}
pages_count() { git -C "$LIVE/origin.git" rev-list --count refs/heads/gh-pages; }
record() { git -C "$LIVE/origin.git" show "$1:release.txt" 2> /dev/null; }
leftover_gnupg() { { find "$SIM/rt" -maxdepth 2 -name 'gnupg.*' 2> /dev/null; find /dev/shm -maxdepth 1 -name 'paleto-gnupg.*' -user "$(id -u)" 2> /dev/null; } | wc -l; }

# ---- scenarios --------------------------------------------------------------------------------------------------

sc_valid_stable() {
    before=$(git -C "$LIVE/origin.git" rev-parse gh-pages)
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release
    assert_rc "pipeline" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    assert_eq "the release is a draft" false "$(stub_field v1.6.0 draft)"
    assert_eq "the release assets (4 files and SHA256SUMS)" 5 "$(stub_assets v1.6.0)"
    assert_eq "latest release" v1.6.0 "$(cat "$GH_STUB_DIR/latest")"
    # the notes are the list of the metainfo release, not the merged pull requests
    assert_eq "release notes" "$(printf '%s\n\n%s\n\n%s' "## What's Changed" "- A change of \`paleto\`." "**Full Changelog**: https://github.com/$GH_REPO/compare/v1.0.0...v1.6.0")" "$(stub_field v1.6.0 notes)"
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
    assert_eq "gh-pages version" 1.6.0 "$(kv "$LIVE/site/release.txt" version)"
    assert_eq "gh-pages commits" 1 "$(pages_count)"
    assert_eq "gh-pages-previous is the old gh-pages" "$before" "$(git -C "$LIVE/origin.git" rev-parse gh-pages-previous)"
    prev_app=$(record gh-pages-previous | sed -n 's/^ostree_app_commit=//p')
    assert_eq "app commit parent" "$prev_app" "$(ostree --repo="$LIVE/site/repo" rev-parse "$APP_REF^")"
    assert_eq "app commit" "$(kv "$LIVE/site/release.txt" ostree_app_commit)" "$(ostree --repo="$LIVE/site/repo" rev-parse "$APP_REF")"
    cmp -s "$TPL/site/paleto-modkit.flatpakrepo" "$LIVE/site/paleto-modkit.flatpakrepo" || fail "the .flatpakrepo changed"
    cmp -s "$TPL/site/paleto-modkit.flatpakref" "$LIVE/site/paleto-modkit.flatpakref" || fail ".flatpakref changed"
    # the release assets are exactly the verified files
    assert_eq "SHA256SUMS lines" 4 "$(wc -l < "$GH_STUB_DIR/rel/$(stub_rel v1.6.0)/assets/SHA256SUMS")"
    (cd "$GH_STUB_DIR/rel/$(stub_rel v1.6.0)/assets" && sha256sum --strict -c SHA256SUMS > /dev/null) || fail "SHA256SUMS does not check against the release assets"
}

sc_invalid_tag() {
    for t in v1.6 v01.6.0 v1.6.0-beta.1 1.6.0 v1.6.0-rc.0 v1.6.0-rc.01; do
        job_validate 1 "$t" release
        assert_rc "validate $t" 2
        assert_log "$LIVE/runs/1/validate.log" "not a release tag"
    done
}

mut_cargo() { sed -i 's/^version = "1.6.0"/version = "1.5.1"/' "$1/Cargo.toml"; }
mut_lock() { sed -i '/^name = "paleto-gui"/{n;s/version = "1.6.0"/version = "1.5.1"/}' "$1/Cargo.lock"; }
mut_metainfo() { fx_metainfo "$1/data/$APP_ID.metainfo.xml" "$APP_ID" 1.5.1 2026-10-29; }
mut_date() { sed -i 's|date="2026-10-29"|date="29/10/2026"|' "$1/data/$APP_ID.metainfo.xml"; }
mut_submodule() { git -C "$1" config -f .gitmodules submodule.third_party/codewalker.url https://example.invalid/CodeWalker.git; }
mut_extra_submodule() { git -C "$1" config -f .gitmodules submodule.extra.path extra; git -C "$1" config -f .gitmodules submodule.extra.url "file://$CW"; }
mut_rc_type() { sed -i 's/ type="development"//' "$1/data/$APP_ID.metainfo.xml"; }
mut_stable_dev() { sed -i 's/date="2026-10-29"/date="2026-10-29" type="development"/' "$1/data/$APP_ID.metainfo.xml"; }
mut_pin() { sed -i 's/^SDK_COMMIT=.*/SDK_COMMIT=/' "$1/build/release/release.conf"; }
mut_identity() { sed -i 's/^APP_ID=.*/APP_ID=io.github.other.App/' "$1/build/release/release.conf"; }
mutated() { # NAME TAG MUTATOR
    commit_release "${2#v}" "$3"
    tag_release "$2"
    job_validate 1 "$2" release
    assert_rc "$1: validate" "${4:-2}"
}
sc_mismatch_cargo() { mutated cargo v1.6.0 mut_cargo; }
sc_mismatch_lock() { mutated lock v1.6.0 mut_lock; }
sc_mismatch_metainfo() { mutated metainfo v1.6.0 mut_metainfo; }
sc_mismatch_date() { mutated date v1.6.0 mut_date; }
sc_mismatch_submodule() { mutated submodule v1.6.0 mut_submodule; }
sc_mismatch_extra_submodule() { mutated "extra submodule" v1.6.0 mut_extra_submodule; }
sc_mismatch_rc_type() { mutated "rc without development type" v1.6.0-rc.1 mut_rc_type; }
sc_mismatch_stable_dev() { mutated "stable with development type" v1.6.0 mut_stable_dev; }
sc_empty_pin() { mutated "empty pin" v1.6.0 mut_pin; }
sc_identity_change() { mutated "identity change" v1.6.0 mut_identity 3; }

sc_prerelease() {
    before=$(git -C "$LIVE/origin.git" rev-parse gh-pages)
    commit_release 1.7.0-rc.1
    tag_release v1.7.0-rc.1
    pipeline 1 v1.7.0-rc.1 release
    assert_rc "pipeline" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    assert_eq "prerelease flag" true "$(stub_field v1.7.0-rc.1 prerelease)"
    assert_eq "draft flag" false "$(stub_field v1.7.0-rc.1 draft)"
    assert_eq "assets" 5 "$(stub_assets v1.7.0-rc.1)"
    assert_eq "gh-pages unchanged" "$before" "$(git -C "$LIVE/origin.git" rev-parse gh-pages)"
    assert_eq "no static delta is recorded for a release candidate" "" "$(kv "$LIVE/runs/1/signed/flatpak-signed.txt" delta_superblock_sha256)"
    assert_eq "no static delta in the repository of a release candidate" 0 "$(tar -tf "$LIVE/runs/1/signed/flatpak-signed-repo.tar" | grep -c 'delta')"
    assert_eq "latest unchanged" v1.5.1 "$(cat "$GH_STUB_DIR/latest")"
    # an rc cannot go to Pages
    job_validate 2 v1.7.0-rc.1 publish-flatpak
    assert_rc "publish-flatpak of an rc" 2
}

sc_main_moved() {
    commit_release 1.6.0
    tag_release v1.6.0
    tagged_marker=$(git -C "$LIVE/work" show v1.6.0:marker.txt)
    commit_release 1.6.1
    pipeline 1 v1.6.0 release
    assert_rc "pipeline" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    assert_eq "marker in the tarball" "$tagged_marker" "$(tar -xzOf "$d/linux/PaletoModkit-x86_64.tar.gz" paleto-modkit-1.6.0/MARKER)"
    assert_eq "manifest version" 1.6.0 "$(kv "$d/verified/release-manifest.txt" version)"
    assert_eq "release.txt version" 1.6.0 "$(kv "$LIVE/site/release.txt" version)"
}

sc_tag_not_on_main() {
    ON_BRANCH=side
    git -C "$LIVE/work" checkout -q -B side origin/main
    git -C "$LIVE/work" push -q origin side
    commit_release 1.6.0
    tag_release v1.6.0
    job_validate 1 v1.6.0 release
    assert_rc "validate" 2
    assert_log "$LIVE/runs/1/validate.log" "not on main"
    # a dry run (build-only) does not need main
    job_validate 2 v1.6.0 build-only workflow_dispatch
    assert_rc "validate build-only" 0
}

sc_build_failure() {
    commit_release 1.6.0
    tag_release v1.6.0
    snapshot > "$SIM/snap.before"
    FAKE_FAIL=linux
    pipeline 1 v1.6.0 release
    FAKE_FAIL=
    assert_eq "failed job" build "$PIPE_FAIL"
    [ "$RC" != 0 ] || fail "the build did not fail"
    [ ! -d "$LIVE/runs/1/verified" ] || fail "verify ran after a failed build"
    [ ! -d "$LIVE/runs/1/signed" ] || fail "signing ran after a failed build"
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "the remote changed"
}

sc_converter_failure() {
    commit_release 1.6.0
    tag_release v1.6.0
    FAKE_CWCONV=nocwconv
    pipeline 1 v1.6.0 release
    FAKE_CWCONV=
    assert_eq "failed job" verify "$PIPE_FAIL"
    assert_rc "verify" 2
    assert_log "$LIVE/runs/1/verify.log" "paleto-cwconv"
}

sc_missing_zsync() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push validate
    job_build 1
    rm "$LIVE/runs/1/linux/PaletoModkit-x86_64.AppImage.zsync"
    job_verify 1
    assert_rc "verify" 2
    assert_log "$LIVE/runs/1/verify.log" "zsync"
}

sc_zsync_length() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push validate
    job_build 1
    sed -i 's/^Length: .*/Length: 1/' "$LIVE/runs/1/linux/PaletoModkit-x86_64.AppImage.zsync"
    job_verify 1
    assert_rc "verify" 2
    assert_log "$LIVE/runs/1/verify.log" "Length"
}

sc_flipped_appimage() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push sign
    assert_eq "failed job" "" "$PIPE_FAIL"
    snapshot > "$SIM/snap.before"
    f=$LIVE/runs/1/linux/PaletoModkit-x86_64.AppImage
    printf 'X' | dd of="$f" bs=1 seek=100 conv=notrunc 2> /dev/null
    job_publish 1 release
    assert_rc "publish" 2
    assert_log "$LIVE/runs/1/publish.log" "AppImage is not the verified build"
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "the remote changed"
}

sc_tool_pin() {
    # fetch-pinned.sh by itself
    printf 'tool' > "$SIM/tools/x"
    good=$(sha256sum "$SIM/tools/x" | cut -d' ' -f1)
    bad=$(printf 'e%.0s' $(seq 64))
    run "$SIM/fp.log" sh "$BUILD/fetch-pinned.sh" "file://$SIM/tools/x" "$bad" "$SIM/dl/tool" executable
    assert_rc "fetch with a wrong hash" 2
    [ ! -e "$SIM/dl/tool" ] && [ ! -e "$SIM/dl/tool.part" ] || fail "an unverified file was left behind"
    run "$SIM/fp.log" sh "$BUILD/fetch-pinned.sh" "file://$SIM/tools/x" "$good" "$SIM/dl/tool" executable
    assert_rc "fetch with the right hash" 0
    [ -x "$SIM/dl/tool" ] || fail "the verified tool is not executable"
    # a cached file that no longer matches is replaced, a bad one is refused
    echo tampered > "$SIM/dl/tool"
    run "$SIM/fp.log" sh "$BUILD/fetch-pinned.sh" "file://$SIM/tools/x" "$good" "$SIM/dl/tool" executable
    assert_rc "fetch over a tampered cache" 0
    assert_eq "cache restored" tool "$(cat "$SIM/dl/tool")"
    run "$SIM/fp.log" sh "$BUILD/fetch-pinned.sh" "http://example.invalid/x" "$good" "$SIM/dl/tool2"
    assert_rc "plain http" 1
    # build-release.sh: a bad pin stops it before anything is compiled or run
    [ "$(uname -m)" = x86_64 ] || { echo "skipped the build-release.sh part: not x86_64" >&2; return 0; }
    w=$SIM/br
    rm -rf "$w"
    git clone -q "$REMOTE" "$w"
    mkdir -p "$SIM/fakebin"
    printf '#!/bin/sh\ntouch "%s/cargo-ran"\nexit 99\n' "$SIM" > "$SIM/fakebin/cargo"
    printf '#!/bin/sh\nexit 0\n' > "$SIM/fakebin/zsyncmake"
    chmod +x "$SIM/fakebin/cargo" "$SIM/fakebin/zsyncmake"
    rm -f "$SIM/cargo-ran"
    sed "s/^APPIMAGETOOL_SHA256=.*/APPIMAGETOOL_SHA256=$bad/" "$w/build/release/release.conf" > "$SIM/bad.conf"
    run "$SIM/br.log" in_dir "$w" env RELEASE_CONF="$SIM/bad.conf" PATH="$SIM/fakebin:$PATH" sh build/build-release.sh
    assert_rc "build-release.sh with a wrong appimagetool hash" 2
    [ ! -e "$SIM/cargo-ran" ] || fail "the build ran with an unverified tool"
    [ ! -e "$w/target/tools/appimagetool-$bad" ] || fail "the unverified appimagetool is in place"
    sed "s/^APPIMAGE_RUNTIME_SHA256=.*/APPIMAGE_RUNTIME_SHA256=/" "$w/build/release/release.conf" > "$SIM/empty.conf"
    run "$SIM/br.log" in_dir "$w" env RELEASE_CONF="$SIM/empty.conf" PATH="$SIM/fakebin:$PATH" sh build/build-release.sh
    assert_rc "build-release.sh with an empty pin" 2
    run "$SIM/br.log" in_dir "$w" env EXPECT_VERSION=9.9.9 PATH="$SIM/fakebin:$PATH" sh build/build-release.sh
    assert_rc "build-release.sh with another version than Cargo.toml" 2
    # with the right pins it gets as far as the build (the fake cargo stops it)
    run "$SIM/br.log" in_dir "$w" env PATH="$SIM/fakebin:$PATH" sh build/build-release.sh
    assert_rc "build-release.sh with the right pins reaches cargo" 99
    [ -x "$w/target/tools/appimagetool-$(sha256sum "$SIM/tools/appimagetool" | cut -d' ' -f1)" ] || fail "the verified appimagetool is not in place"
}

sc_build_flatpak_script() {
    # a fake container engine: the script must be unsigned-only, pinned, and must not give the container a key
    w=$SIM/bf
    rm -rf "$w"
    git clone -q "$REMOTE" "$w"
    mkdir -p "$SIM/fakeeng"
    cat > "$SIM/fakeeng/podman" <<'ENGINE'
#!/bin/sh
case $1 in
    info) echo "${FAKE_ROOTLESS:-true}"; exit 0 ;;
    run) ;;
    *) exit 1 ;;
esac
echo "$*" > "$FAKE_LOG"
shift
work=""
while [ $# -gt 0 ]; do
    case $1 in
        -v) case $2 in *:/work) work=${2%:/work} ;; esac; shift 2 ;;
        *) shift ;;
    esac
done
cp -a "$FAKE_REPO/repo" "$work/repo"
printf 'sdk_commit=1\napp_commit=%s\n' "$(ostree --repo="$work/repo" rev-parse app/io.github.the_beper.PaletoModkit/x86_64/master)" > "$work/build-info.txt"
echo bundle > "$work/PaletoModkit-x86_64.flatpak"
ENGINE
    chmod +x "$SIM/fakeeng/podman"
    fx_unsigned_repo "$SIM/fakerepo" "$w/data/$APP_ID.metainfo.xml" "$APP_ID" "$w/build/release/release.conf"
    FAKE_LOG=$SIM/engine.log
    FAKE_REPO=$SIM/fakerepo
    export FAKE_LOG FAKE_REPO
    # shellcheck disable=SC2329
    bf() { in_dir "$w" env PATH="$SIM/fakeeng:$PATH" WORK="$SIM/bfwork" OUT="$SIM/bfout" "$@"; }
    run "$SIM/bf.log" bf GPG_KEY_ID=ABCD sh build/flatpak/build-flatpak.sh
    assert_rc "with GPG_KEY_ID" 1
    run "$SIM/bf.log" bf GNUPGHOME="$SIM/keys" sh build/flatpak/build-flatpak.sh
    assert_rc "with GNUPGHOME" 1
    run "$SIM/bf.log" bf FAKE_ROOTLESS=false sh build/flatpak/build-flatpak.sh
    assert_rc "rootful engine" 1
    run "$SIM/bf.log" bf EXPORT_REPO=1 BUNDLE=0 sh build/flatpak/build-flatpak.sh
    assert_rc "release build" 0
    assert_file "unsigned repository tar" "$SIM/bfout/flatpak-unsigned-repo.tar"
    assert_file "build description" "$SIM/bfout/flatpak-build.txt"
    [ ! -e "$SIM/bfout/PaletoModkit-x86_64.flatpak" ] || fail "BUNDLE=0 made a bundle"
    assert_eq "commit in flatpak-build.txt" "$(git -C "$w" rev-parse HEAD)" "$(kv "$SIM/bfout/flatpak-build.txt" commit)"
    assert_log "$SIM/engine.log" "--privileged"
    assert_log "$SIM/engine.log" "@sha256:"
    assert_log "$SIM/engine.log" "export FLATPAK_SYSTEM_DIR=/work/flatpak"
    # the smoke test runs in the finished build, on the Platform, with the version of Cargo.toml
    assert_log "$SIM/engine.log" "flatpak build --runtime /work/build sh -s /app \"\$APP_VERSION\" < build/smoke-test.sh"
    assert_log "$SIM/engine.log" "APP_VERSION=$(kv "$SIM/bfout/flatpak-build.txt" version)"
    if grep -q -i 'gnupg\|GPG' "$SIM/engine.log"; then fail "the container was given something about GPG"; fi
    # what a release verify makes of the exported repository
    run "$SIM/bf.log" in_dir "$w" sh build/release/verify.sh builds --tag v1.5.1 --commit "$(git -C "$w" rev-parse HEAD)" --flatpak "$SIM/bfout" --out "$SIM/bfverified"
    assert_rc "verify of the exported repository" 0
    # the default (local) build still leaves the bundle where build/flatpak/build-bg.sh expects it
    run "$SIM/bf.log" bf sh build/flatpak/build-flatpak.sh
    assert_rc "local build" 0
    assert_file "local bundle" "$SIM/bfout/PaletoModkit-x86_64.flatpak"
    # an empty SDK pin refuses a release build
    sed 's/^SDK_COMMIT=.*/SDK_COMMIT=/' "$w/build/release/release.conf" > "$SIM/nosdk.conf"
    run "$SIM/bf.log" bf RELEASE_CONF="$SIM/nosdk.conf" EXPORT_REPO=1 sh build/flatpak/build-flatpak.sh
    assert_rc "release build with an empty pin" 2
}

sc_sim_guard() {
    # the scripts refuse a real remote while RELEASE_SIM is set
    commit_release 1.6.0
    tag_release v1.6.0
    job_validate 1 v1.6.0 release
    assert_rc "baseline validate" 0
    d=$LIVE/runs/1
    run "$SIM/g.log" in_dir "$d/src" env REMOTE=https://github.com/the-beper/PaletoModkit.git GITHUB_OUTPUT=/dev/null sh build/release/validate.sh --tag v1.6.0 --mode release --event push
    assert_rc "github remote" 1
    run "$SIM/g.log" in_dir "$d/src" env GH_REPO=the-beper/PaletoModkit GITHUB_OUTPUT=/dev/null sh build/release/validate.sh --tag v1.6.0 --mode release --event push
    assert_rc "real repository name" 1
    run "$SIM/g.log" in_dir "$d/src" env PATH=/usr/bin:/bin GITHUB_OUTPUT=/dev/null sh build/release/validate.sh --tag v1.6.0 --mode release --event push
    assert_rc "no gh stub" 1
    printf '#!/bin/sh\nexit 0\n' > "$SIM/gh"
    chmod +x "$SIM/gh"
    run "$SIM/g.log" in_dir "$d/src" env GH_REPO=sim/x sh -c "PATH=$SIM:\$PATH; export PATH; sh build/release/validate.sh --tag v1.6.0 --mode release --event push"
    assert_rc "a gh that is not the stub" 1
    # and the stub itself refuses a real repository
    run "$SIM/g.log" env GH_REPO=the-beper/PaletoModkit gh api repos/the-beper/PaletoModkit/releases
    assert_rc "stub with the real repository" 1
}

sc_gpg_missing() {
    commit_release 1.6.0
    tag_release v1.6.0
    snapshot > "$SIM/snap.before"
    : > "$SIM/empty.sec"
    SECRET_FILE=$SIM/empty.sec
    pipeline 1 v1.6.0 release
    assert_eq "failed job" sign "$PIPE_FAIL"
    assert_rc "sign (empty secret)" 4
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "the remote changed"
}
sc_gpg_wrong_key() {
    commit_release 1.6.0
    tag_release v1.6.0
    SECRET_FILE=$KEYS/A.sec
    pipeline 1 v1.6.0 release
    assert_eq "failed job" sign "$PIPE_FAIL"
    assert_rc "sign (other key)" 4
    assert_log "$LIVE/runs/1/sign.log" "not $FPR_K"
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
    assert_eq "the real key is not in the log" 0 "$(grep -c 'BEGIN PGP' "$LIVE/runs/1/sign.log" || true)"
}
sc_gpg_corrupt() {
    commit_release 1.6.0
    tag_release v1.6.0
    head -c 200 "$KEYS/K.sec" > "$SIM/corrupt.sec"
    SECRET_FILE=$SIM/corrupt.sec
    pipeline 1 v1.6.0 release
    assert_eq "failed job" sign "$PIPE_FAIL"
    assert_rc "sign (corrupted secret)" 4
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
    assert_eq "work folders left" 0 "$(find "$SIM/rt" -maxdepth 2 -name 'flatpak-sign.*' 2> /dev/null | wc -l)"
}

sc_tampered_signed() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push sign
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    t=$SIM/tamper
    rm -rf "$t"
    mkdir -p "$t"
    tar -C "$t" -xf "$d/signed/flatpak-signed-repo.tar"
    # an object of the app commit: the file with the build id
    sum=$(ostree --repo="$t/repo" ls -C "$APP_REF" /files/share/build-id | awk '{ print $5 }')
    f=$t/repo/objects/$(printf '%s' "$sum" | cut -c1-2)/$(printf '%s' "$sum" | cut -c3-).filez
    [ -n "$f" ] || { fail "no file object to tamper with"; return 0; }
    [ -f "$f" ] || { fail "the object $f does not exist"; return 0; }
    chmod u+w "$f"
    printf Z | dd of="$f" bs=1 seek=$(($(stat -c %s "$f") - 3)) conv=notrunc 2> /dev/null
    tar -C "$t" -cf "$d/signed/flatpak-signed-repo.tar" repo
    snapshot > "$SIM/snap.before"
    job_publish 1 release
    assert_rc "publish with a changed signed tar" 2
    assert_log "$d/publish.log" "recorded hash"
    # an attacker who also fixes the recorded hash is stopped by the pin of flatpak-signed.txt (a job output)
    sed -i "s/^repo_tar_sha256=.*/repo_tar_sha256=$(sha256sum "$d/signed/flatpak-signed-repo.tar" | cut -d' ' -f1)/" "$d/signed/flatpak-signed.txt"
    job_publish 1 release
    assert_rc "publish with the recorded hash fixed in the file" 2
    assert_log "$d/publish.log" "pinned"
    # and, if he could change the pin as well, by the pull
    sed -i "s/^signed_sha256=.*/signed_sha256=$(sha256sum "$d/signed/flatpak-signed.txt" | cut -d' ' -f1)/" "$d/finish.gho"
    job_publish 1 release
    assert_rc "publish with the hash fixed" 2
    assert_log "$d/publish.log" "does not verify"
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "the remote changed"
}

sc_interrupted_upload() {
    commit_release 1.6.0
    tag_release v1.6.0
    before=$(git -C "$LIVE/origin.git" rev-parse gh-pages)
    echo upload:2 > "$GH_STUB_DIR/fail"
    pipeline 1 v1.6.0 release
    assert_eq "failed job" publish "$PIPE_FAIL"
    [ "$RC" != 0 ] || fail "the interrupted upload did not fail"
    assert_eq "still a draft" true "$(stub_field v1.6.0 draft)"
    assert_eq "gh-pages untouched" "$before" "$(git -C "$LIVE/origin.git" rev-parse gh-pages)"
    job_publish 1 release
    assert_rc "rerun of publish" 0
    assert_eq "assets" 5 "$(stub_assets v1.6.0)"
    assert_eq "draft" false "$(stub_field v1.6.0 draft)"
    assert_eq "gh-pages commits" 1 "$(pages_count)"
    assert_eq "one release" 1 "$(grep -lx v1.6.0 "$GH_STUB_DIR"/rel/*/tag | wc -l)"
}
# The list of releases is seconds behind a create and a delete: the job waits for it (run 1 gets as far as the
# upload, run 2 replaces that draft because it is another build) and ends with one published release.
sc_listing_lag() {
    commit_release 1.6.0
    tag_release v1.6.0
    echo 2 > "$GH_STUB_DIR/lag"
    echo upload:2 > "$GH_STUB_DIR/fail"
    pipeline 1 v1.6.0 release
    [ "$RC" != 0 ] || fail "the interrupted upload did not fail"
    [ ! -s "$GH_STUB_DIR/fail" ] || fail "run 1 did not get as far as the upload"
    pipeline 2 v1.6.0 release
    assert_rc "run 2" 0
    assert_log "$LIVE/runs/2/publish.log" 'replacing it'
    assert_eq "one release" 1 "$(grep -lx v1.6.0 "$GH_STUB_DIR"/rel/*/tag | wc -l)"
    assert_eq "draft" false "$(stub_field v1.6.0 draft)"
    assert_eq "assets" 5 "$(stub_assets v1.6.0)"
}
sc_interrupted_edit() {
    commit_release 1.6.0
    tag_release v1.6.0
    echo edit > "$GH_STUB_DIR/fail"
    pipeline 1 v1.6.0 release
    assert_eq "failed job" publish "$PIPE_FAIL"
    [ "$RC" != 0 ] || fail "the failed edit did not fail"
    assert_eq "gh-pages already at the tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
    assert_eq "still a draft" true "$(stub_field v1.6.0 draft)"
    job_publish 1 release
    assert_rc "rerun of publish" 0
    assert_eq "draft" false "$(stub_field v1.6.0 draft)"
    assert_eq "gh-pages commits" 1 "$(pages_count)"
}
sc_interrupted_push() {
    commit_release 1.6.0
    tag_release v1.6.0
    touch "$LIVE/reject-once"
    pipeline 1 v1.6.0 release
    assert_eq "failed job" publish "$PIPE_FAIL"
    assert_rc "publish (push rejected)" 5
    assert_eq "gh-pages still at the old tag" v1.5.1 "$(kv "$LIVE/site/release.txt" tag)"
    job_publish 1 release
    assert_rc "rerun of publish" 0
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
    assert_eq "gh-pages commits" 1 "$(pages_count)"
    assert_eq "draft" false "$(stub_field v1.6.0 draft)"
}
sc_pages_wait() {
    commit_release 1.6.0
    tag_release v1.6.0
    touch "$LIVE/nodeploy"
    pipeline 1 v1.6.0 release
    assert_eq "failed job" publish "$PIPE_FAIL"
    assert_rc "publish (Pages never deploys)" 5
    assert_eq "still a draft" true "$(stub_field v1.6.0 draft)"
    rm "$LIVE/nodeploy"
    git -C "$LIVE/origin.git" update-ref refs/heads/gh-pages "$(git -C "$LIVE/origin.git" rev-parse gh-pages)"
    rm -rf "$LIVE/site"
    mkdir -p "$LIVE/site"
    git -C "$LIVE/origin.git" archive refs/heads/gh-pages | tar -x -C "$LIVE/site"
    job_publish 1 release
    assert_rc "rerun of publish" 0
    assert_eq "draft" false "$(stub_field v1.6.0 draft)"
}

sc_rerun_same_tag() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release
    assert_rc "first run" 0
    snapshot > "$SIM/snap.before"
    pipeline 2 v1.6.0 release
    assert_rc "second run" 0
    assert_eq "plan" noop "$PIPE_PLAN"
    [ ! -d "$LIVE/runs/2/build" ] || fail "the second run built something"
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "refs or assets changed"
    # manual run of the same tag
    pipeline 3 v1.6.0 release workflow_dispatch
    assert_eq "plan (dispatch)" noop "$PIPE_PLAN"
}

sc_same_tag_new_content() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push sign
    assert_eq "run 1 failed job" "" "$PIPE_FAIL"
    pipeline 2 v1.6.0 release
    assert_rc "run 2" 0
    snapshot > "$SIM/snap.before"
    job_publish 1 release
    assert_rc "publish of the first run, after the second published" 3
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "the remote changed"
    # and a tag that points to a new commit with the same version
    git -C "$LIVE/work" commit -q --allow-empty -m "same version, other commit"
    git -C "$LIVE/work" push -q origin HEAD:main
    tag_release v1.6.0
    job_validate 3 v1.6.0 release
    assert_rc "validate of the moved tag" 3
}

sc_downgrade() {
    commit_release 1.5.2
    tag_release v1.5.2
    pipeline 1 v1.5.2 release push sign
    assert_eq "v1.5.2 before 1.6.0" "" "$PIPE_FAIL"
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 2 v1.6.0 release
    assert_rc "1.6.0" 0
    job_validate 3 v1.5.2 release
    assert_rc "validate v1.5.2 after 1.6.0" 3
    snapshot > "$SIM/snap.before"
    job_publish 1 release
    assert_rc "publish v1.5.2 after 1.6.0" 3
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "the remote changed"
    job_validate 4 v1.5.1 release workflow_dispatch
    assert_rc "dispatch of v1.5.1" 3
}

sc_concurrent() {
    commit_release 1.6.0
    tag_release v1.6.0
    commit_release 1.6.1
    tag_release v1.6.1
    pipeline 1 v1.6.0 release push sign
    assert_eq "run 1" "" "$PIPE_FAIL"
    pipeline 2 v1.6.1 release push sign
    assert_eq "run 2" "" "$PIPE_FAIL"
    job_publish 1 release
    assert_rc "publish 1.6.0" 0
    snapshot > "$SIM/snap.before"
    job_publish 2 release
    assert_rc "publish 1.6.1 on the old base" 5
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "the remote changed"
    pipeline 3 v1.6.1 release
    assert_rc "rerun of 1.6.1" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    assert_eq "pages tag" v1.6.1 "$(kv "$LIVE/site/release.txt" tag)"
    assert_eq "app parent is 1.6.0" "$(record gh-pages-previous | sed -n 's/^ostree_app_commit=//p')" "$(ostree --repo="$LIVE/site/repo" rev-parse "$APP_REF^")"
    assert_eq "gh-pages commits" 1 "$(pages_count)"
    pipeline 4 v1.6.0 release
    assert_rc "rerun of 1.6.0 after 1.6.1" 3
}

sc_gh_pages_missing() {
    git -C "$LIVE/origin.git" update-ref -d refs/heads/gh-pages
    git -C "$LIVE/origin.git" update-ref -d refs/heads/gh-pages-previous
    # the very first publication: no release yet
    rm -rf "$GH_STUB_DIR/rel"
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release
    assert_eq "failed job" validate "$PIPE_FAIL"
    assert_rc "validate without gh-pages" 5
    BOOTSTRAP=true
    pipeline 2 v1.6.0 release
    BOOTSTRAP=false
    assert_rc "bootstrap run" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
    assert_eq "gh-pages commits" 1 "$(pages_count)"
    # bootstrap with a gh-pages that exists is refused
    commit_release 1.6.1
    tag_release v1.6.1
    BOOTSTRAP=true
    pipeline 3 v1.6.1 release
    BOOTSTRAP=false
    assert_rc "bootstrap on an existing gh-pages" 5
    # both branches gone with a release published: a new version does not start a new chain, the highest release rebuilds gh-pages
    git -C "$LIVE/origin.git" update-ref -d refs/heads/gh-pages
    git -C "$LIVE/origin.git" update-ref -d refs/heads/gh-pages-previous
    BOOTSTRAP=true
    pipeline 4 v1.6.1 release
    assert_rc "bootstrap of a new version when 1.6.0 is published" 5
    assert_eq "failed job" validate "$PIPE_FAIL"
    assert_log "$LIVE/runs/4/validate.log" "v1.6.0 is published"
    pipeline 5 v1.6.0 publish-flatpak workflow_dispatch
    BOOTSTRAP=false
    assert_rc "bootstrap by publish-flatpak of the highest release" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
    assert_eq "gh-pages commits" 1 "$(pages_count)"
}

sc_another_writer() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push sign
    assert_eq "run 1" "" "$PIPE_FAIL"
    g=$SIM/other
    rm -rf "$g"
    git clone -q --branch gh-pages "$REMOTE" "$g"
    echo hello > "$g/other.txt"
    git -C "$g" add other.txt
    git -C "$g" commit -q -m "someone else"
    git -C "$g" push -q origin gh-pages
    snapshot > "$SIM/snap.before"
    job_publish 1 release
    assert_rc "publish after another writer" 5
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "something was written"
}

sc_tag_moved() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push sign
    assert_eq "run 1" "" "$PIPE_FAIL"
    git -C "$LIVE/work" commit -q --allow-empty -m "another commit"
    git -C "$LIVE/work" push -q origin HEAD:main
    tag_release v1.6.0
    snapshot > "$SIM/snap.before"
    job_publish 1 release
    assert_rc "publish after the tag moved" 5
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "something was written"
}

sc_legacy_record() {
    g=$SIM/legacy
    rm -rf "$g"
    git clone -q --branch gh-pages "$REMOTE" "$g"
    git -C "$g" rm -q release.txt
    git -C "$g" commit -q --amend -m "Flatpak repository for v1.5.1"
    git -C "$g" push -q -f origin gh-pages
    git -C "$LIVE/origin.git" show gh-pages:release.txt > /dev/null 2>&1 && fail "the legacy gh-pages still has release.txt"
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release
    assert_rc "pipeline over a legacy gh-pages" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
    assert_eq "gh-pages commits" 1 "$(pages_count)"
    # the legacy state is also where the same tag is refused: v1.5.1 has no known source commit
    git -C "$g" fetch -q origin
    job_validate 2 v1.5.1 release workflow_dispatch
    assert_rc "dispatch of v1.5.1" 3
}

sc_publish_flatpak() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release
    assert_rc "release" 0
    # not the highest: refused
    job_validate 2 v1.5.1 publish-flatpak workflow_dispatch
    assert_rc "publish-flatpak of v1.5.1" 3
    # the highest, Pages already there: nothing to do
    job_validate 3 v1.6.0 publish-flatpak workflow_dispatch
    assert_rc "publish-flatpak of v1.6.0 (up to date)" 0
    assert_eq "plan" noop "$(kv "$LIVE/runs/3/validate.out" plan)"
    # recovery: Pages back at 1.5.1, then publish-flatpak puts 1.6.0 on it again, the release untouched
    git -C "$LIVE/origin.git" update-ref refs/heads/gh-pages "$(git -C "$LIVE/origin.git" rev-parse gh-pages-previous)"
    git -C "$LIVE/origin.git" update-ref -d refs/heads/gh-pages-previous
    rm -rf "$LIVE/site"
    mkdir -p "$LIVE/site"
    git -C "$LIVE/origin.git" archive refs/heads/gh-pages | tar -x -C "$LIVE/site"
    sums=$(sha256sum "$GH_STUB_DIR/rel/$(stub_rel v1.6.0)/assets/SHA256SUMS" | cut -d' ' -f1)
    snapshot_stub=$(cd "$GH_STUB_DIR" && find . -type f -not -name log | LC_ALL=C sort | xargs sha256sum)
    pipeline 4 v1.6.0 publish-flatpak workflow_dispatch
    assert_rc "publish-flatpak run" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
    assert_eq "recorded sums are the release's" "$sums" "$(kv "$LIVE/site/release.txt" sums_sha256)"
    assert_eq "the release was not touched" "$snapshot_stub" "$(cd "$GH_STUB_DIR" && find . -type f -not -name log | LC_ALL=C sort | xargs sha256sum)"
}

# rollback_pages: gh-pages is its previous state again (the version before the last release), the site follows
rollback_pages() {
    git -C "$LIVE/origin.git" update-ref refs/heads/gh-pages "$(git -C "$LIVE/origin.git" rev-parse gh-pages-previous)"
    git -C "$LIVE/origin.git" update-ref -d refs/heads/gh-pages-previous
    rm -rf "$LIVE/site"
    mkdir -p "$LIVE/site"
    git -C "$LIVE/origin.git" archive refs/heads/gh-pages | tar -x -C "$LIVE/site"
}

# The record of a skip is made by jobs that read untrusted data. With gh-pages not at the tag, publish-flatpak would say "nothing
# to do" and end green: both the signing job (--check-prepared) and the publish job check the record against gh-pages.
forge_skip() { sed -i 's/^skip=.*/skip=1/' "$1/flatpak-prepared.txt"; }
sc_forged_skip() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release
    assert_rc "release" 0
    rollback_pages
    pipeline 2 v1.6.0 publish-flatpak workflow_dispatch sign
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/2
    assert_eq "skip of the honest run" 0 "$(kv "$d/signed/flatpak-signed.txt" skip)"
    # the publish job: a record of a skip that fits its pin
    sed -i 's/^skip=.*/skip=1/' "$d/signed/flatpak-signed.txt"
    sed -i "s/^signed_sha256=.*/signed_sha256=$(sha256sum "$d/signed/flatpak-signed.txt" | cut -d' ' -f1)/" "$d/finish.gho"
    snapshot > "$SIM/snap.before"
    job_publish 2 publish-flatpak
    assert_rc "publish of a forged skip" 5
    assert_log "$d/publish.log" "nothing was published"
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "something was written"
    assert_eq "gh-pages tag" v1.5.1 "$(kv "$LIVE/site/release.txt" tag)"
    # the check job: the description of the preparation says skip, gh-pages does not
    PREPARED_HOOK=forge_skip
    signing_jobs 2
    PREPARED_HOOK=
    assert_rc "check of a forged skip" 5
    assert_log "$d/sign.log" "gh-pages has"
}

# gh-pages rolled back to an older state, signed and valid: a new version is not built on it. The release list says which
# version gh-pages must at least have; the repair is publish-flatpak for the highest published tag.
sc_replay_pages() {
    commit_release 1.6.0
    tag_release v1.6.0
    commit_release 1.6.1
    tag_release v1.6.1
    pipeline 1 v1.6.0 release
    assert_rc "release 1.6.0" 0
    pipeline 2 v1.6.1 release push sign
    assert_eq "failed job" "" "$PIPE_FAIL"
    rollback_pages
    assert_eq "gh-pages tag" v1.5.1 "$(kv "$LIVE/site/release.txt" tag)"
    job_validate 3 v1.6.1 release
    assert_rc "validate of 1.6.1 over a gh-pages with 1.5.1 when 1.6.0 is published" 5
    assert_log "$LIVE/runs/3/validate.log" "publish-flatpak for v1.6.0"
    snapshot > "$SIM/snap.before"
    job_publish 2 release
    assert_rc "publish of 1.6.1 over a gh-pages with 1.5.1" 5
    assert_log "$LIVE/runs/2/publish.log" "publish-flatpak for v1.6.0"
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "something was written"
    # a release candidate has no Pages
    commit_release 1.7.0-rc.1
    tag_release v1.7.0-rc.1
    job_validate 4 v1.7.0-rc.1 release
    assert_rc "validate of a release candidate" 0
    # the repair, then the release goes on
    pipeline 5 v1.6.0 publish-flatpak workflow_dispatch
    assert_rc "publish-flatpak of 1.6.0" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
    job_validate 6 v1.6.1 release
    assert_rc "validate of 1.6.1 after the repair" 0
    # a release made by hand (published, without the files) was never on Pages: it is no reason to refuse the next version...
    d=$GH_STUB_DIR/rel/9001
    mkdir -p "$d"
    echo v1.6.1 > "$d/tag"
    echo false > "$d/draft"
    echo false > "$d/prerelease"
    commit_release 1.6.2
    tag_release v1.6.2
    job_validate 7 v1.6.2 release
    assert_rc "validate of 1.6.2 when the highest release has no files and gh-pages has 1.6.0" 0
    # ...and no way to lift the check: the anchor is the highest release that has them (1.6.0), not the highest
    rollback_pages
    job_validate 8 v1.6.2 release
    assert_rc "validate of 1.6.2 over a gh-pages with 1.5.1, 1.6.0 published and a release of 1.6.1 without files" 5
    assert_log "$LIVE/runs/8/validate.log" "publish-flatpak for v1.6.0"
    # the advice works with the release made by hand present: 1.6.0 is the highest with its files, and gh-pages is restored
    pipeline 9 v1.6.0 publish-flatpak workflow_dispatch
    assert_rc "publish-flatpak of 1.6.0 when a release of 1.6.1 has no files" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
    job_validate 10 v1.6.2 release
    assert_rc "validate of 1.6.2 after the repair" 0
}

sc_sign_fresh_and_verify() {
    # the signing script on its own: a fresh repository, then the bundle
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push sign
    d=$LIVE/runs/1
    for f in flatpak-signed-repo.tar PaletoModkit-x86_64.flatpak flatpak-pubkey.gpg flatpak-signed.txt; do assert_file "signed output" "$d/signed/$f"; done
    assert_eq "key fingerprint" "$FPR_K" "$(kv "$d/signed/flatpak-signed.txt" key_fpr)"
    # the same tag and commit again, signed on the published state: skip, nothing signed
    pipeline 2 v1.6.0 release
    assert_rc "publish" 0
    job_validate 3 v1.6.0 release
    assert_eq "plan" noop "$(kv "$LIVE/runs/3/validate.out" plan)"
    # a skipped signing: run 4 was validated before the release, signs after it
    d=$LIVE/runs/1
    rm -rf "$d/signed"
    signing_jobs 1
    assert_rc "sign again on the published state" 0
    assert_eq "skip" 1 "$(kv "$d/signed/flatpak-signed.txt" skip)"
    [ ! -e "$d/signed/flatpak-signed-repo.tar" ] || fail "something was signed on skip"
}

# ---- hardening of the signing and of the checks of gh-pages -----------------------------------------------------

# edit_pages MESSAGE CMD...: a commit on gh-pages by someone else; CMD runs in a clone of it.
edit_pages() {
    msg=$1
    shift
    g=$SIM/other
    rm -rf "$g"
    git clone -q --branch gh-pages "$REMOTE" "$g"
    (cd "$g" && "$@")
    git -C "$g" add -A
    git -C "$g" commit -q -m "$msg"
    git -C "$g" push -q origin gh-pages
}
mut_two_keys() { sed -i "s|^GPGKey=.*|GPGKey=$(cat "$KEYS/K.pub" "$KEYS/A.pub" | base64 -w0)|" paleto-modkit.flatpakrepo; }
mut_other_key() { sed -i "s|^GPGKey=.*|GPGKey=$(base64 -w0 "$KEYS/A.pub")|" paleto-modkit.flatpakrepo; }
mut_record_no_tag() { echo "format=1" > release.txt; }
mut_record_dir() { rm -f release.txt; mkdir release.txt; echo x > release.txt/a; }
mut_symlink() { ln -s /etc/passwd evil-link; }

# a second key in the published .flatpakrepo (or another one instead): the signing job refuses, nothing is signed
sc_pages_second_key() {
    commit_release 1.6.0
    tag_release v1.6.0
    edit_pages "second key" mut_two_keys
    pipeline 1 v1.6.0 release
    assert_eq "failed job" prepare "$PIPE_FAIL"
    assert_rc "sign with two keys in the published file" 3
    assert_log "$LIVE/runs/1/sign.log" "exactly the key"
    [ ! -e "$LIVE/runs/1/signed/PaletoModkit-x86_64.flatpak" ] || fail "a bundle was made"
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
}
sc_pages_other_key() {
    commit_release 1.6.0
    tag_release v1.6.0
    edit_pages "another key" mut_other_key
    pipeline 1 v1.6.0 release
    assert_eq "failed job" prepare "$PIPE_FAIL"
    assert_rc "sign with another published key" 3
}

# a release.txt that is there and says nothing usable, or is not a file: exit 5, never "no limit"
sc_pages_record_unreadable() {
    commit_release 1.6.0
    tag_release v1.6.0
    edit_pages "record without a tag" mut_record_no_tag
    job_validate 1 v1.6.0 release
    assert_rc "validate with a record without a tag" 5
    edit_pages "record is a folder" mut_record_dir
    job_validate 1 v1.6.0 release
    assert_rc "validate with a record that is a folder" 5
}

# a symbolic link in gh-pages: nothing is read or copied
sc_pages_symlink() {
    commit_release 1.6.0
    tag_release v1.6.0
    edit_pages "a link" mut_symlink
    pipeline 1 v1.6.0 release push verify
    assert_eq "failed job" "" "$PIPE_FAIL"
    signing_jobs 1
    assert_rc "fetch of gh-pages with a link" 2
    assert_log "$LIVE/runs/1/pages.log" "symbolic link"
    [ ! -e "$SIM/rt/1/pages" ] || fail "the clone was left behind"
}

# the gh-pages commit cannot grow past a bound (PAGES_MB, MB of the working tree that the site will serve; the
# fixture store is under 1 MB, so only 0 refuses for sure): the publish refuses before anything is pushed, and
# without the cap the same files go through
sc_pages_budget() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push sign
    assert_eq "failed job" "" "$PIPE_FAIL"
    # a refusal after the draft release was made leaves the draft (above, sd_try): gh-pages is what must not change
    queued=$(git ls-remote "$REMOTE" refs/heads/gh-pages)
    PAGES_MB=0 job_publish 1 release
    assert_rc "publish over the budget" 2
    assert_log "$LIVE/runs/1/publish.log" "budget"
    assert_eq "gh-pages unchanged" "$queued" "$(git ls-remote "$REMOTE" refs/heads/gh-pages)"
    job_publish 1 release
    assert_rc "publish under the budget" 0
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
}

# the secret in the environment of the jobs: only --sign accepts it, and none of its child processes sees it
sc_sign_secret_env() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push verify
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    tag=v1.6.0
    commit=$(kv "$d/validate.out" commit)
    rt=$SIM/rt/iso
    mkdir -p "$rt/shim"
    for t in flatpak gpg ostree; do
        real=$(command -v "$t")
        printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nprintenv FLATPAK_GPG_PRIVATE_KEY >> "%s/seen" || true\nexec %s "$@"\n' "$t" "$rt" "$rt" "$real" > "$rt/shim/$t"
        chmod +x "$rt/shim/$t"
    done
    : > "$rt/seen"
    : > "$rt/calls"
    run "$d/pages.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/pages.sh fetch "$rt/pages"
    assert_rc "fetch" 0
    run "$d/pages2.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/pages.sh fetch "$rt/pages2"
    assert_rc "fetch again" 0
    m=$d/verified/release-manifest.txt
    args="--tag $tag --commit $commit --manifest $m --unsigned $d/fp/flatpak-unsigned-repo.tar --site $rt/pages --work $rt/pw --out $d/prepared"
    cargs="--tag $tag --commit $commit --manifest $m --in $d/prepared --work $rt/w --out $d/checked --site $rt/pages2 --check-remote"
    uargs="--tag $tag --commit $commit --in $d/checked --work $rt/sw"
    sargs="--tag $tag --commit $commit --work $rt/sw --out $d/signres"
    fargs="--tag $tag --commit $commit --manifest $m --in $d/signres --checked $d/checked --work $rt/fw --out $d/signed"
    secret=$(cat "$KEYS/K.sec")
    # shellcheck disable=SC2086
    run "$d/p0.log" in_dir "$d/build" env RUNNER_TEMP="$rt" FLATPAK_GPG_PRIVATE_KEY="$secret" sh build/flatpak/sign-repo.sh --prepare $args
    assert_rc "prepare with the secret" 1
    assert_log "$d/p0.log" "without the secret"
    # shellcheck disable=SC2086
    run "$d/p1.log" in_dir "$d/build" env RUNNER_TEMP="$rt" GITHUB_OUTPUT="$d/p1.gho" PATH="$rt/shim:$PATH" sh build/flatpak/sign-repo.sh --prepare $args
    assert_rc "prepare" 0
    pp=$(kv "$d/p1.gho" prepared_sha256)
    # shellcheck disable=SC2086
    run "$d/p1b.log" in_dir "$d/build" env RUNNER_TEMP="$rt" FLATPAK_GPG_PRIVATE_KEY="$secret" sh build/flatpak/sign-repo.sh --check-prepared $cargs
    assert_rc "check-prepared with the secret" 1
    # shellcheck disable=SC2086
    run "$d/p1c.log" in_dir "$d/build" env RUNNER_TEMP="$rt" PREPARED_SHA256="$pp" GITHUB_OUTPUT="$d/p1c.gho" PATH="$rt/shim:$PATH" sh build/flatpak/sign-repo.sh --check-prepared $cargs
    assert_rc "check-prepared" 0
    ckp=$(kv "$d/p1c.gho" checked_sha256)
    # shellcheck disable=SC2086
    run "$d/p1d.log" in_dir "$d/build" env RUNNER_TEMP="$rt" CHECKED_SHA256="$ckp" PREPARED_SHA256="$pp" FLATPAK_GPG_PRIVATE_KEY="$secret" sh build/flatpak/sign-repo.sh --unpack $uargs
    assert_rc "unpack with the secret" 1
    # shellcheck disable=SC2086
    run "$d/p1e.log" in_dir "$d/build" env RUNNER_TEMP="$rt" CHECKED_SHA256="$ckp" PREPARED_SHA256="$pp" PATH="$rt/shim:$PATH" sh build/flatpak/sign-repo.sh --unpack $uargs
    assert_rc "unpack" 0
    : > "$rt/seen"
    : > "$rt/calls"
    # shellcheck disable=SC2086
    run "$d/p2.log" in_dir "$d/build" env RUNNER_TEMP="$rt" GITHUB_OUTPUT="$d/p2.gho" PATH="$rt/shim:$PATH" FLATPAK_GPG_PRIVATE_KEY="$secret" sh build/flatpak/sign-repo.sh --sign $sargs
    assert_rc "sign" 0
    assert_eq "the secret seen by a child process of --sign" 0 "$(wc -c < "$rt/seen")"
    # the sign step unpacks nothing and makes no commit, no appstream data and no delta: it signs
    if grep -q -e build-commit-from -e 'untrusted' "$rt/calls"; then fail "the sign step made commits from the build output"; fi
    grep 'build-update-repo' "$rt/calls" | grep -q -e '--no-update-appstream' || fail "the sign step generated appstream data"
    if grep -q -e 'generate-static-deltas' -e 'static-delta' "$rt/calls"; then fail "the sign step made static deltas"; fi
    grep -q 'gpg-sign' "$rt/calls" || fail "the sign step did not sign with ostree gpg-sign"
    for t in flatpak gpg ostree; do
        [ "$(grep -c "^$t " "$rt/calls")" -gt 0 ] || fail "the shim of $t was never called: the check proves nothing"
    done
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
    # shellcheck disable=SC2086
    run "$d/p3.log" in_dir "$d/build" env RUNNER_TEMP="$rt" FLATPAK_GPG_PRIVATE_KEY="$secret" sh build/flatpak/sign-repo.sh --finish $fargs
    assert_rc "finish with the secret" 1
    # shellcheck disable=SC2086
    run "$d/p4.log" in_dir "$d/build" env RUNNER_TEMP="$rt" RESULT_SHA256="$(kv "$d/p2.gho" result_sha256)" CHECKED_SHA256="$ckp" PREPARED_SHA256="$pp" PATH="$rt/shim:$PATH" sh build/flatpak/sign-repo.sh --finish $fargs
    assert_rc "finish" 0
    # the delta is made here, by the step without the key, after the signing
    grep -q 'static-delta generate' "$rt/calls" || fail "the finish step made no static delta"
    grep -q 'static-delta reindex' "$rt/calls" || fail "the finish step did not index the static delta"
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
}

# two keys in the secret: not the pinned one alone
sc_gpg_two_keys() {
    commit_release 1.6.0
    tag_release v1.6.0
    cat "$KEYS/K.sec" "$KEYS/A.sec" > "$SIM/two.sec"
    SECRET_FILE=$SIM/two.sec
    pipeline 1 v1.6.0 release
    assert_eq "failed job" sign "$PIPE_FAIL"
    assert_rc "sign (two keys in the secret)" 4
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
}

# the published key file holds the same key in other bytes (an added user id): the files users have are kept
# byte for byte, and the release goes through
sc_pages_key_bytes() {
    h=$SIM/keyvar
    rm -rf "$h"
    mkdir -p "$h"
    chmod 700 "$h"
    gpg --homedir "$h" --batch --quiet --import "$KEYS/K.sec" > /dev/null 2>&1
    gpg --homedir "$h" --batch --quiet --quick-add-uid "$FPR_K" "Extra user id" > /dev/null 2>&1
    gpg --homedir "$h" --batch --export "$FPR_K" > "$SIM/K2.pub" 2> /dev/null
    gpgconf --homedir "$h" --kill all > /dev/null 2>&1 || true
    if cmp -s "$KEYS/K.pub" "$SIM/K2.pub"; then fail "the variant of the key has the same bytes"; fi
    commit_release 1.6.0
    tag_release v1.6.0
    edit_pages "same key, other bytes" mut_variant_key
    pipeline 1 v1.6.0 release
    assert_rc "pipeline" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    cmp -s "$SIM/other/paleto-modkit.flatpakrepo" "$LIVE/site/paleto-modkit.flatpakrepo" || fail "the .flatpakrepo has other bytes than the published one"
    cmp -s "$SIM/other/paleto-modkit.flatpakref" "$LIVE/site/paleto-modkit.flatpakref" || fail "the .flatpakref has other bytes than the published one"
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
}
mut_variant_key() { k=$(base64 -w0 "$SIM/K2.pub"); sed -i "s|^GPGKey=.*|GPGKey=$k|" paleto-modkit.flatpakrepo paleto-modkit.flatpakref; }
mut_other_file() { echo hello > other.txt; }

# what the check job checks before the key exists: the hash of the prepared repository, the tag, the base of gh-pages, and
# the content against the manifest of the verify job (a prepare job that lies about everything it wrote)
sc_sign_prepared_checks() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push verify
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    tag=v1.6.0
    commit=$(kv "$d/validate.out" commit)
    rt=$SIM/rt/pc
    mkdir -p "$rt"
    secret=$(cat "$KEYS/K.sec")
    m=$d/verified/release-manifest.txt
    run "$d/pages.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/pages.sh fetch "$rt/pages"
    assert_rc "fetch" 0
    run "$d/pages2.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/pages.sh fetch "$rt/pages2"
    assert_rc "fetch again" 0
    # shellcheck disable=SC2086
    run "$d/q1.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/flatpak/sign-repo.sh --prepare --tag $tag --commit $commit --manifest "$m" \
        --unsigned "$d/fp/flatpak-unsigned-repo.tar" --site "$rt/pages" --work "$rt/pw" --out "$d/prepared"
    assert_rc "prepare" 0
    for f in flatpak-prepared-repo.tar flatpak-prepared.txt; do assert_file "prepared output" "$d/prepared/$f"; done
    # shellcheck disable=SC2329
    chk_it() { # IN TAG [OPTION]
        in_dir "$d/build" env RUNNER_TEMP="$rt" PREPARED_SHA256="$(sha256sum "$1/flatpak-prepared.txt" | cut -d' ' -f1)" sh build/flatpak/sign-repo.sh --check-prepared --tag "$2" --commit "$commit" --manifest "$m" --in "$1" --work "$rt/w" --out "$rt/co" --site "$rt/pages2" ${3:+"$3"}
    }
    # shellcheck disable=SC2329
    unpack_it() {
        in_dir "$d/build" env RUNNER_TEMP="$rt" CHECKED_SHA256="$(sha256sum "$rt/co/flatpak-check-result.txt" | cut -d' ' -f1)" PREPARED_SHA256="$(sha256sum "$d/prepared/flatpak-prepared.txt" | cut -d' ' -f1)" sh build/flatpak/sign-repo.sh --unpack --tag "$tag" --commit "$commit" --in "$rt/co" --work "$rt/sw"
    }
    # shellcheck disable=SC2329
    sign_it() {
        in_dir "$d/build" env RUNNER_TEMP="$rt" FLATPAK_GPG_PRIVATE_KEY="$secret" sh build/flatpak/sign-repo.sh --sign --tag "$tag" --commit "$commit" --work "$rt/sw" --out "$d/signres"
    }
    # a prepared repository that changed after it was described
    rm -rf "$d/prepared.bad"
    cp -a "$d/prepared" "$d/prepared.bad"
    printf Z >> "$d/prepared.bad/flatpak-prepared-repo.tar"
    run "$d/q2.log" chk_it "$d/prepared.bad" "$tag"
    assert_rc "check with a changed prepared repository" 2
    assert_log "$d/q2.log" "not the one that was described"
    # another tag than the one prepared
    run "$d/q3.log" chk_it "$d/prepared" v1.6.1
    assert_rc "check for another tag" 2
    # the description of the preparation is pinned by the job output of prepare-flatpak: no pin, another pin
    for pin in "" "$(printf 'a%.0s' $(seq 64))"; do
        run "$d/q3b.log" in_dir "$d/build" env RUNNER_TEMP="$rt" PREPARED_SHA256="$pin" sh build/flatpak/sign-repo.sh --check-prepared --tag "$tag" --commit "$commit" --manifest "$m" \
            --in "$d/prepared" --work "$rt/w" --out "$rt/co" --site "$rt/pages2"
        assert_rc "check with the pin '$pin' of the preparation" 2
        assert_log "$d/q3b.log" "pinned"
    done
    # a prepare job that lies about everything: another build of the same commit, prepared consistently, its
    # description edited to name the verified build. Only the content checksum against the manifest can tell.
    fx_flatpak "$d/build" "$d/fp2"
    run "$d/q5.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/verify.sh builds --tag "$tag" --commit "$commit" --flatpak "$d/fp2" --out "$d/verified2"
    assert_rc "verify the other build" 0
    # shellcheck disable=SC2086
    run "$d/q6.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/flatpak/sign-repo.sh --prepare --tag $tag --commit $commit --manifest "$d/verified2/release-manifest.txt" \
        --unsigned "$d/fp2/flatpak-unsigned-repo.tar" --site "$rt/pages" --work "$rt/pw2" --out "$d/prepared2"
    assert_rc "prepare the other build" 0
    sed -i "s/^unsigned_tar_sha256=.*/unsigned_tar_sha256=$(kv "$m" flatpak_unsigned_tar_sha256)/" "$d/prepared2/flatpak-prepared.txt"
    run "$d/q7.log" chk_it "$d/prepared2" "$tag"
    assert_rc "check of a prepared repository of another build" 2
    assert_log "$d/q7.log" "not the verified build"
    # the sign step does not accept a work folder that --unpack did not make
    rm -rf "$rt/sw"
    mkdir -p "$rt/sw"
    run "$d/q8.log" sign_it
    assert_rc "sign without a check" 1
    # gh-pages moved since the preparation
    edit_pages "someone else" mut_other_file
    run "$d/q4.log" chk_it "$d/prepared" "$tag" --check-remote
    assert_rc "check after gh-pages moved" 5
    # a ref that points to another commit after the check: not signed
    run "$d/q9.log" chk_it "$d/prepared" "$tag"
    assert_rc "check" 0
    run "$d/q9b.log" unpack_it
    assert_rc "unpack" 0
    par=$(ostree --repo="$rt/sw/repo" rev-parse "$APP_REF^")
    printf '%s\n' "$par" > "$rt/sw/repo/refs/heads/$APP_REF"
    assert_eq "the ref was moved" "$par" "$(ostree --repo="$rt/sw/repo" rev-parse "$APP_REF")"
    run "$d/q10.log" sign_it
    assert_rc "sign after a ref changed" 2
    assert_log "$d/q10.log" "not the commit that was checked"
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
}

# the config of the published repository is not signed: [flatpak] keys in it (redirect-url, gpg-keys, title) would end up in
# the summary the key signs, and move every client to another URL and another key. The preparation refuses it.
mut_hostile_config() { printf '[flatpak]\nredirect-url=https://evil.example/repo\ngpg-keys=%s\ntitle=Evil\n' "$(base64 -w0 "$KEYS/A.pub")" >> repo/config; }
sc_pages_hostile_config() {
    commit_release 1.6.0
    tag_release v1.6.0
    edit_pages "a hostile repository config" mut_hostile_config
    pipeline 1 v1.6.0 release
    assert_eq "failed job" prepare "$PIPE_FAIL"
    assert_rc "sign over a repository with a hostile config" 2
    assert_log "$LIVE/runs/1/sign.log" "config"
    [ ! -e "$LIVE/runs/1/signed/PaletoModkit-x86_64.flatpak" ] || fail "a bundle was made"
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
}

# a compromised prepare job makes any repository it likes and describes it consistently (hashes, commits). The signing job
# fetches gh-pages again and compares, before the key exists: mode, config, parents, bindings, metadata keys, dates.
sc_sign_hostile_prepared() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push verify
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    tag=v1.6.0
    commit=$(kv "$d/validate.out" commit)
    rt=$SIM/rt/hx
    mkdir -p "$rt"
    m=$d/verified/release-manifest.txt
    run "$d/pages.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/pages.sh fetch "$rt/pages"
    assert_rc "fetch" 0
    run "$d/pages2.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/pages.sh fetch "$rt/pages2"
    assert_rc "fetch again" 0
    run "$d/h1.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/flatpak/sign-repo.sh --prepare --tag "$tag" --commit "$commit" --manifest "$m" \
        --unsigned "$d/fp/flatpak-unsigned-repo.tar" --site "$rt/pages" --work "$rt/pw" --out "$d/prepared"
    assert_rc "prepare" 0
    run "$d/h2.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/flatpak/sign-repo.sh --prepare --tag "$tag" --commit "$commit" --manifest "$m" \
        --unsigned "$d/fp/flatpak-unsigned-repo.tar" --fresh --work "$rt/pwf" --out "$d/preparedf"
    assert_rc "prepare --fresh" 0
    base_app=$(ostree --repo="$rt/pages/repo" rev-parse "$APP_REF")
    prep_app=$(kv "$d/prepared/flatpak-prepared.txt" prepared_app_commit)
    hx_obj() { printf '%s/%s' "$(printf '%s' "$1" | cut -c1-2)" "$(printf '%s' "$1" | cut -c3-)"; }
    # shellcheck disable=SC2329
    hx_check() { # IN OPTION...: --check-prepared of a prepared directory
        i=$1
        shift
        in_dir "$d/build" env RUNNER_TEMP="$rt" PREPARED_SHA256="$(sha256sum "$i/flatpak-prepared.txt" | cut -d' ' -f1)" sh build/flatpak/sign-repo.sh --check-prepared --tag "$tag" --commit "$commit" --manifest "$m" --in "$i" --work "$rt/w" --out "$rt/co" "$@" --check-remote
    }
    # shellcheck disable=SC2329
    hx_make() { # NAME MUTATOR: $d/hx.NAME is the prepared directory with the repository MUTATOR changed, described as a lying prepare job would
        rm -rf "$d/hx.$1" "$rt/hx.$1"
        cp -a "$d/prepared" "$d/hx.$1"
        mkdir -p "$rt/hx.$1"
        tar -C "$rt/hx.$1" -xf "$d/prepared/flatpak-prepared-repo.tar"
        "$2" "$rt/hx.$1/repo"
        tar -C "$rt/hx.$1" --owner=0 --group=0 --numeric-owner ${HX_TRANSFORM:+"--transform=$HX_TRANSFORM"} -cf "$d/hx.$1/flatpak-prepared-repo.tar" repo
        sed -i -e "s/^prepared_tar_sha256=.*/prepared_tar_sha256=$(sha256sum "$d/hx.$1/flatpak-prepared-repo.tar" | cut -d' ' -f1)/" \
            -e "s/^prepared_app_commit=.*/prepared_app_commit=$(ostree --repo="$rt/hx.$1/repo" rev-parse "$APP_REF")/" \
            -e "s/^prepared_appstream_commit=.*/prepared_appstream_commit=$(ostree --repo="$rt/hx.$1/repo" rev-parse appstream/x86_64 2> /dev/null || true)/" \
            -e "s/^prepared_appstream2_commit=.*/prepared_appstream2_commit=$(ostree --repo="$rt/hx.$1/repo" rev-parse appstream2/x86_64 2> /dev/null || true)/" -e '/^commitmeta=/d' "$d/hx.$1/flatpak-prepared.txt"
        (cd "$rt/hx.$1/repo" && find objects -type f \( -name '*.commitmeta' -o -name '*.commitmeta2' \) | LC_ALL=C sort | while read -r f; do echo "commitmeta=$f $(sha256sum "$f" | cut -d' ' -f1)"; done) >> "$d/hx.$1/flatpak-prepared.txt"
    }
    # shellcheck disable=SC2329
    hx_u64() { # N: the text of a uint64 that ostree prints as N (it byte-swaps what it prints)
        printf 'uint64 0x%s' "$(printf '%016x' "$1" | sed 's/\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)/\8\7\6\5\4\3\2\1/')"
    }
    # a new app commit on the published one, with the metadata of the prepared one (the keys named in $HX_DROP are left out)
    # and what the mutator adds
    HX_DROP="" HX_SUBJECT="" HX_BODY=""
    # shellcheck disable=SC2329
    hx_commit() { # REPO OPTION...
        r=$1
        shift
        h=$(ostree --repo="$r" rev-parse "$APP_REF")
        for k in xa.ref xa.metadata xa.from_commit xa.download-size xa.installed-size; do
            case " $HX_DROP " in *" $k "*) continue ;; esac
            v=$(ostree --repo="$r" show --print-metadata-key="$k" "$h")
            case $v in "uint64 "*) v=$(hx_u64 "${v#uint64 }") ;; esac
            set -- "$@" "--add-metadata=$k=$v"
        done
        case " $HX_DROP " in *" ostree.collection-binding "*) ;; *) set -- "$@" "--add-metadata=ostree.collection-binding=''" ;; esac
        ostree --repo="$r" commit -b "$APP_REF" --tree=ref="$APP_REF" --parent="$base_app" -s "${HX_SUBJECT:-Paleto Modkit ${tag#v} ($tag)}" -m "${HX_BODY:-source $commit}" "$@" > /dev/null
    }
    # shellcheck disable=SC2329
    hx_refuse() { # NAME MUTATOR PATTERN [CODE]: the check exits with CODE (2) and names the reason
        hx_make "$1" "$2"
        [ "$(kv "$d/hx.$1/flatpak-prepared.txt" prepared_app_commit)" != "$prep_app" ] || case $1 in config | appstreamkey | appstreamsubject | tamper | tamperdel | tar*) ;; *) fail "$1: the mutation did not change the app commit" ;; esac
        run "$d/hx.$1.log" hx_check "$d/hx.$1" --site "$rt/pages2"
        assert_rc "check of a prepared repository with $1" "${4:-2}"
        assert_log "$d/hx.$1.log" "$3"
        [ -e "$rt/w/signlist" ] && fail "$1: a list of commits to sign was written"
        [ -e "$rt/co/flatpak-check-result.txt" ] && fail "$1: a record of the check was written"
        rm -rf "$rt/w" "$rt/co"
    }
    # shellcheck disable=SC2329
    mut_config() { printf '[flatpak]\nredirect-url=https://evil.example/repo\ntitle=Evil\n' >> "$1/config"; }
    # shellcheck disable=SC2329
    mut_parent() { ostree --repo="$1" commit -b "$APP_REF" --tree=ref="$APP_REF" -s "on the prepared commit, not the published one" > /dev/null; }
    # shellcheck disable=SC2329
    mut_nobinding() { hx_commit "$1" --no-bindings; }
    # shellcheck disable=SC2329
    mut_badbinding() { hx_commit "$1" --no-bindings --add-metadata="ostree.ref-binding=['app/org.example.Other/x86_64/master']"; }
    # shellcheck disable=SC2329
    mut_collection() { HX_DROP=ostree.collection-binding; hx_commit "$1" --add-metadata='ostree.collection-binding="org.example.X"'; HX_DROP=""; }
    # shellcheck disable=SC2329
    mut_nosize() { HX_DROP=xa.installed-size; hx_commit "$1"; HX_DROP=""; }
    # a key with a newline in it is two lines of the list, and the second one is there twice
    # shellcheck disable=SC2329
    mut_newlinekey() { hx_commit "$1" --add-metadata-string="xa.ref
xa.metadata=x"; }
    # shellcheck disable=SC2329
    mut_badxaref() { HX_DROP=xa.ref; hx_commit "$1" --add-metadata="xa.ref='app/org.example.Other/x86_64/master'"; HX_DROP=""; }
    # shellcheck disable=SC2329
    mut_badmeta() { HX_DROP=xa.metadata; hx_commit "$1" --add-metadata='xa.metadata="[Application]\nname=org.example.Evil\ncommand=evil\n"'; HX_DROP=""; }
    # shellcheck disable=SC2329
    mut_badsize() { HX_DROP=xa.download-size; hx_commit "$1" "--add-metadata=xa.download-size=$(hx_u64 1)"; HX_DROP=""; }
    # shellcheck disable=SC2329
    mut_badinstalled() { HX_DROP=xa.installed-size; hx_commit "$1" "--add-metadata=xa.installed-size=$(hx_u64 1)"; HX_DROP=""; }
    # shellcheck disable=SC2329
    mut_badfrom() { HX_DROP=xa.from_commit; hx_commit "$1" "--add-metadata=xa.from_commit='$(printf 'f%.0s' $(seq 64))'"; HX_DROP=""; }
    # a delta planted in the prepared repository, which the summary would list: deleted, not refused
    # shellcheck disable=SC2329
    mut_deltas() { mkdir -p "$1/deltas/ab" "$1/delta-indexes/ab"; echo x > "$1/deltas/ab/cdef"; echo x > "$1/delta-indexes/ab/idx"; }
    # a published head (it is signed already, and not on the sign list) whose commit file is not the published one
    # shellcheck disable=SC2329
    mut_tamper() { f="$1/objects/$(hx_obj "$(ostree --repo="$1" rev-parse appstream2/x86_64)").commit"; chmod u+w "$f"; printf Z >> "$f"; }
    # a published head whose detached metadata is gone from the prepared repository: no object differs, one is missing
    # shellcheck disable=SC2329
    mut_tamperdel() { rm -f "$1/objects/$(hx_obj "$(ostree --repo="$1" rev-parse appstream2/x86_64)").commitmeta"; }
    # the .filez object of a file of the app tree, by its path in the tree
    # shellcheck disable=SC2329
    hx_filez() { printf '%s/objects/%s.filez' "$1" "$(hx_obj "$(ostree --repo="$1" ls -C "$APP_REF" "$2" | awk '{ print $5 }')")"; }
    # shellcheck disable=SC2329
    hx_dlsize() { R=$1 REF=$APP_REF lib_run 'download_size "$R" "$REF"'; }
    # padding that changes no checksum (a client reads the object up to the end of its deflate stream and takes the rest as it comes) in an
    # object gh-pages has, and a new app commit whose xa.download-size counts the padding: the size check has nothing to say, and the
    # padding is within the bound of an object. Only the comparison of the objects with gh-pages can see it.
    # shellcheck disable=SC2329
    mut_keptpad() {
        kp_f=$(hx_filez "$1" /files/share/data)
        [ -f "$rt/pages/repo/${kp_f#"$1"/}" ] || fail "keptpad: $kp_f is not in gh-pages: the scenario proves nothing"
        chmod u+w "$kp_f"
        head -c 16 /dev/zero >> "$kp_f"
        HX_DROP=xa.download-size
        hx_commit "$1" "--add-metadata=xa.download-size=$(hx_u64 "$(hx_dlsize "$1")")"
        HX_DROP=""
    }
    # the same in a new object (the build id of this release), with more padding than an object may have
    # shellcheck disable=SC2329
    mut_padnew() {
        pn_f=$(hx_filez "$1" /files/share/build-id)
        [ ! -e "$rt/pages/repo/${pn_f#"$1"/}" ] || fail "padnew: $pn_f is in gh-pages already: the scenario proves nothing"
        chmod u+w "$pn_f"
        head -c 20000 /dev/zero >> "$pn_f"
        HX_DROP=xa.download-size
        hx_commit "$1" "--add-metadata=xa.download-size=$(hx_u64 "$(hx_dlsize "$1")")"
        HX_DROP=""
    }
    # shellcheck disable=SC2329
    mut_extrakey() { hx_commit "$1" --add-metadata-string=ostree.endoflife-rebase=org.example.Evil; }
    # shellcheck disable=SC2329
    mut_commitmeta() { hx_commit "$1"; cp "$rt/pages/repo/objects/$(hx_obj "$base_app").commitmeta" "$1/objects/$(hx_obj "$(ostree --repo="$1" rev-parse "$APP_REF")").commitmeta"; }
    # shellcheck disable=SC2329
    mut_future() { hx_commit "$1" --timestamp="$(date -u -d '+1 day' '+%Y-%m-%d %H:%M:%S')"; }
    # shellcheck disable=SC2329
    mut_past() { hx_commit "$1" --timestamp='2001-01-01 00:00:00'; }
    # shellcheck disable=SC2329
    mut_honest() { hx_commit "$1"; }
    # a new appstream commit on the published one, like build-update-repo makes it when the app data changed
    # shellcheck disable=SC2329
    mut_appstream() { ostree --repo="$1" commit -b appstream2/x86_64 --tree=ref=appstream2/x86_64 --parent="$(ostree --repo="$rt/pages/repo" rev-parse appstream2/x86_64)" -s "${HX_SUBJECT:-Update}" --add-metadata="ostree.collection-binding=''" "$@" > /dev/null; }
    # shellcheck disable=SC2329
    mut_subject() { HX_SUBJECT="Visit https://evil.example/paleto"; hx_commit "$1"; HX_SUBJECT=""; }
    # shellcheck disable=SC2329
    mut_body() { HX_BODY="source $commit, and a link to https://evil.example/paleto"; hx_commit "$1"; HX_BODY=""; }
    # shellcheck disable=SC2329
    mut_appstream_subject() { HX_SUBJECT="Evil"; mut_appstream "$1"; HX_SUBJECT=""; }
    # shellcheck disable=SC2329
    mut_appstream_key() { mut_appstream "$1" --add-metadata-string=xa.title=Evil; }

    # the control: the honest prepared repository passes, and its old summary files are gone before the key is used (the
    # signed summary is built from checked inputs only)
    tar -tf "$d/prepared/flatpak-prepared-repo.tar" | grep -qx 'repo/summary' || fail "the prepared repository has no summary: the test proves nothing"
    run "$d/hx.ok.log" hx_check "$d/prepared" --site "$rt/pages2"
    assert_rc "check of the honest prepared repository" 0
    for f in summary summary.sig summary.idx summary.idx.sig summaries deltas delta-indexes; do [ ! -e "$rt/w/repo/$f" ] || fail "$f of the prepared repository is still there after the check"; done
    # what the check hands to the signing job: the tar of the cleaned repository, the sign list and the records, hashed in the record
    for f in flatpak-checked-repo.tar signlist base.txt prepared.txt flatpak-check-result.txt; do assert_file "the output of the check" "$rt/co/$f"; done
    for x in flatpak-checked-repo.tar:checked_tar_sha256 signlist:signlist_sha256 base.txt:base_sha256; do
        assert_eq "${x%%:*} in the record of the check" "$(sha256sum "$rt/co/${x%%:*}" | cut -d' ' -f1)" "$(kv "$rt/co/flatpak-check-result.txt" "${x##*:}")"
    done
    if tar -tf "$rt/co/flatpak-checked-repo.tar" | grep -q -e '^repo/summary' -e '^repo/deltas' -e '^repo/delta-indexes'; then fail "the checked tar has summary files or deltas"; fi
    cmp -s "$rt/w/signlist" "$rt/co/signlist" || fail "the sign list of the output is not the one of the check"
    rm -rf "$rt/w" "$rt/co"
    hx_make honest mut_honest
    run "$d/hx.honest.log" hx_check "$d/hx.honest" --site "$rt/pages2"
    assert_rc "check of a new commit made like the honest one" 0
    grep -q "^$APP_REF $(ostree --repo="$rt/hx.honest/repo" rev-parse "$APP_REF")\$" "$rt/w/signlist" || fail "the new app commit is not on the sign list"
    rm -rf "$rt/w" "$rt/co"

    hx_make appstream mut_appstream
    run "$d/hx.appstream.log" hx_check "$d/hx.appstream" --site "$rt/pages2"
    assert_rc "check of a new appstream commit" 0
    grep -q '^appstream2/x86_64 ' "$rt/w/signlist" || fail "the new appstream commit is not on the sign list"
    rm -rf "$rt/w" "$rt/co"
    hx_make deltas mut_deltas
    run "$d/hx.deltas.log" hx_check "$d/hx.deltas" --site "$rt/pages2"
    assert_rc "check of a prepared repository with planted deltas" 0
    for f in deltas delta-indexes; do [ ! -e "$rt/w/repo/$f" ] || fail "the planted $f are still there after the check"; done
    [ -d "$rt/w/repo/tmp" ] || fail "the checked repository has no tmp folder"
    rm -rf "$rt/w" "$rt/co"
    hx_refuse config mut_config "config"
    hx_refuse appstreamkey mut_appstream_key "other metadata keys than"
    hx_refuse appstreamsubject mut_appstream_subject "subject or the body"
    hx_refuse parent mut_parent "does not continue"
    hx_refuse nobinding mut_nobinding "not bound to its own ref"
    hx_refuse badbinding mut_badbinding "not bound to its own ref"
    hx_refuse collection mut_collection "bound to a collection"
    hx_refuse extrakey mut_extrakey "other metadata keys than"
    hx_refuse nosize mut_nosize "other metadata keys than"
    hx_refuse newlinekey mut_newlinekey "other metadata keys than"
    hx_refuse badxaref mut_badxaref "another xa.ref"
    hx_refuse badmeta mut_badmeta "xa.metadata or xa.installed-size"
    hx_refuse badinstalled mut_badinstalled "xa.metadata or xa.installed-size"
    hx_refuse badsize mut_badsize "xa.download-size of the new commit"
    hx_refuse badfrom mut_badfrom "verified build's commit"
    hx_refuse tamper mut_tamper "differs from the one on gh-pages"
    hx_refuse tamperdel mut_tamperdel "the published head"
    hx_refuse keptpad mut_keptpad "differs from the one on gh-pages"
    hx_refuse padnew mut_padnew "bigger than its content allows"
    # in both the new app commit says what its objects add up to, so the xa.download-size check alone passes them
    for x in keptpad padnew; do
        assert_eq "$x: xa.download-size is the sum of the objects" "uint64 $(hx_dlsize "$rt/hx.$x/repo")" "$(ostree --repo="$rt/hx.$x/repo" show --print-metadata-key=xa.download-size "$APP_REF")"
    done
    hx_refuse subject mut_subject "subject or the body"
    hx_refuse body mut_body "subject or the body"
    hx_refuse commitmeta mut_commitmeta "commitmeta"
    hx_refuse future mut_future "in the future"
    hx_refuse past mut_past "older than"
    # what is in the archive and not in the repository: files that no honest run has, in places ostree ignores
    # shellcheck disable=SC2329
    mut_tarremotes() { mkdir -p "$1/refs/remotes/evil"; printf '%s\n' "$base_app" > "$1/refs/remotes/evil/x"; }
    # shellcheck disable=SC2329
    mut_tarmirrors() { printf '%s\n' "$base_app" > "$1/refs/mirrors/x"; }
    # shellcheck disable=SC2329
    mut_tartop() { echo x > "$1/evil"; }
    # shellcheck disable=SC2329
    mut_tarname() { echo x > "$1/objects/odd name"; }
    hx_refuse tarremotes mut_tarremotes "files in refs/"
    hx_refuse tarmirrors mut_tarmirrors "files in refs/"
    hx_refuse tartop mut_tartop "top of repo/"
    hx_refuse tarname mut_tarname "characters"
    # a member "repo//evil" has an empty component: it matches no check on the names, and tar unpacks it as repo/evil
    HX_TRANSFORM='s|^repo/evil$|repo//evil|'
    hx_refuse tartopslash mut_tartop "unsafe path"
    HX_TRANSFORM='s|^repo/refs/mirrors/x$|repo//refs/mirrors/x|'
    hx_refuse tarmirrorslash mut_tarmirrors "unsafe path"
    HX_TRANSFORM=""

    # the mode and the base: the flags say what the preparation had to be, the description is no proof
    run "$d/hx.fresh1.log" hx_check "$d/preparedf" --site "$rt/pages2"
    assert_rc "check of a repository prepared without a base, when gh-pages has one" 2
    assert_log "$d/hx.fresh1.log" "mode"
    run "$d/hx.fresh2.log" hx_check "$d/prepared" --fresh
    assert_rc "check of a stable release as a fresh repository" 3
    assert_log "$d/hx.fresh2.log" "release candidates"
    rm -rf "$d/hx.lie1" "$d/hx.lie2"
    cp -a "$d/preparedf" "$d/hx.lie1"
    sed -i 's/^mode=.*/mode=bootstrap/' "$d/hx.lie1/flatpak-prepared.txt"
    run "$d/hx.lie1.log" hx_check "$d/hx.lie1" --site "$rt/pages2"
    assert_rc "check of a repository that says it is a bootstrap, when gh-pages has one" 2
    cp -a "$d/preparedf" "$d/hx.lie2"
    sed -i -e 's/^mode=.*/mode=site/' -e "s/^base_gh_pages=.*/base_gh_pages=$(kv "$rt/pages2.base" gh_pages)/" "$d/hx.lie2/flatpak-prepared.txt"
    run "$d/hx.lie2.log" hx_check "$d/hx.lie2" --site "$rt/pages2"
    assert_rc "check of a repository without history that says it continues gh-pages" 2
    assert_log "$d/hx.lie2.log" "does not continue"
    # the honest fresh one is fine as a fresh one
    run "$d/hx.fresh3.log" hx_check "$d/preparedf" --fresh
    assert_rc "check of a stable release prepared as a fresh repository" 3
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
}

# The build image of a release may compress the objects differently from the one that wrote gh-pages (here level 1, gh-pages has
# the default level). build-commit-from keeps the objects gh-pages holds, so the new commit has the xa.download-size of the
# objects in the repository and not the build's: the release goes through (sc_sign_hostile_prepared refuses a size that the
# objects do not add up to).
sc_other_compression() {
    commit_release 1.6.0
    tag_release v1.6.0
    FX_ZLIB_LEVEL=1 pipeline 1 v1.6.0 release
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    t=$SIM/oc
    rm -rf "$t"
    mkdir -p "$t/u" "$t/p"
    tar -C "$t/u" -xf "$d/fp/flatpak-unsigned-repo.tar"
    tar -C "$t/p" -xf "$d/prepared/flatpak-prepared-repo.tar"
    # share/data is in the build and in gh-pages with the same content: the prepared repository keeps the compressed bytes of gh-pages
    sum=$(ostree --repo="$t/u/repo" ls -C "$APP_REF" /files/share/data | awk '{ print $5 }')
    obj=objects/$(printf '%s' "$sum" | cut -c1-2)/$(printf '%s' "$sum" | cut -c3-).filez
    [ -f "$t/u/repo/$obj" ] && [ -f "$t/p/repo/$obj" ] || fail "the object of share/data ($sum) is not in both the build and the prepared repository"
    if cmp -s "$t/u/repo/$obj" "$t/p/repo/$obj"; then fail "share/data has the same compressed bytes in the build and in the prepared repository: the scenario proves nothing"; fi
    xa_size() { ostree --repo="$1" show --print-metadata-key=xa.download-size "$APP_REF"; }
    if [ "$(xa_size "$t/u/repo")" = "$(xa_size "$t/p/repo")" ]; then fail "the build and the prepared commit have the same xa.download-size: the scenario proves nothing"; fi
    assert_eq "xa.download-size of the prepared app commit" "uint64 $(R=$t/p/repo A=$APP_REF lib_run 'download_size "$R" "$A"')" "$(xa_size "$t/p/repo")"
    assert_eq "xa.download-size of the build" "uint64 $(R=$t/u/repo A=$APP_REF lib_run 'download_size "$R" "$A"')" "$(xa_size "$t/u/repo")"
}

# the same for the result of the signing job: finish takes the mode and the parents from the record of the check job, not from
# anything the signing job says, and refuses a summary with keys that flatpak build-update-repo does not write on its own
sc_sign_hostile_result() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push sign
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    tag=v1.6.0
    commit=$(kv "$d/validate.out" commit)
    rt=$SIM/rt/hr
    mkdir -p "$rt"
    m=$d/verified/release-manifest.txt
    # shellcheck disable=SC2329
    hr_finish() { # IN [CHK]: the records of the signing job (IN) and of the check job (CHK, default the honest one) are made to fit their files
        # and pinned, as a forger who could also change the job outputs would do it (the pins are tested in sign_pins), so that the
        # checks of finish itself are reached
        chk=${2:-$d/checked}
        for x in flatpak-pubkey.gpg:pubkey_sha256 flatpak-sign-result-repo.tar:signed_tar_sha256; do
            [ ! -f "$1/${x%%:*}" ] || sed -i "s/^${x##*:}=.*/${x##*:}=$(sha256sum "$1/${x%%:*}" | cut -d' ' -f1)/" "$1/flatpak-sign-result.txt"
        done
        [ ! -f "$chk/base.txt" ] || sed -i "s/^base_sha256=.*/base_sha256=$(sha256sum "$chk/base.txt" | cut -d' ' -f1)/" "$chk/flatpak-check-result.txt"
        in_dir "$d/build" env RUNNER_TEMP="$rt" PATH="${HR_PATH:-$PATH}" RESULT_SHA256="$(sha256sum "$1/flatpak-sign-result.txt" | cut -d' ' -f1)" CHECKED_SHA256="$(sha256sum "$chk/flatpak-check-result.txt" | cut -d' ' -f1)" PREPARED_SHA256="$(sha256sum "$chk/prepared.txt" | cut -d' ' -f1)" \
            sh build/flatpak/sign-repo.sh --finish --tag "$tag" --commit "$commit" --manifest "$m" --in "$1" --checked "$chk" --work "$rt/fw" --out "$rt/out"
    }
    # shellcheck disable=SC2329
    hr_chk() { rm -rf "$d/hc.$1"; cp -a "$d/checked" "$d/hc.$1"; }
    # shellcheck disable=SC2329
    hr_copy() { rm -rf "$d/hr.$1"; cp -a "$d/signres" "$d/hr.$1"; }
    # shellcheck disable=SC2329
    hr_retar() { # NAME: the repository in $rt/hr.NAME is the signed one
        tar -C "$rt/hr.$1" --owner=0 --group=0 --numeric-owner -cf "$d/hr.$1/flatpak-sign-result-repo.tar" repo
        sed -i "s/^signed_tar_sha256=.*/signed_tar_sha256=$(sha256sum "$d/hr.$1/flatpak-sign-result-repo.tar" | cut -d' ' -f1)/" "$d/hr.$1/flatpak-sign-result.txt"
    }
    # shellcheck disable=SC2329
    hr_unpack() { rm -rf "$rt/hr.$1"; mkdir -p "$rt/hr.$1"; tar -C "$rt/hr.$1" -xf "$d/signres/flatpak-sign-result-repo.tar"; }
    run "$d/r0.log" hr_finish "$d/signres"
    assert_rc "finish of the honest result" 0
    assert_file "the record of the base" "$d/checked/base.txt"
    [ ! -e "$d/signres/flatpak-base.txt" ] || fail "the signing job hands over a record of the base"
    assert_eq "mode in the signed record" site "$(kv "$rt/out/flatpak-signed.txt" mode)"
    assert_eq "the base commit in the signed record" "$(ostree --repo="$LIVE/site/repo" rev-parse "$APP_REF")" "$(kv "$rt/out/flatpak-signed.txt" base_app_commit)"
    # the finished repository: the signed one plus the one delta and its index; the signed summary files are the same bytes
    assert_eq "the superblock hash is recorded" 64 "$(kv "$rt/out/flatpak-signed.txt" delta_superblock_sha256 | wc -c | awk '{ print $1 - 1 }')"
    assert_eq "one superblock in the finished repository" 1 "$(tar -tf "$rt/out/flatpak-signed-repo.tar" | grep -c '^repo/deltas/.*/superblock$')"
    assert_eq "one index in the finished repository" 1 "$(tar -tf "$rt/out/flatpak-signed-repo.tar" | grep -c '^repo/delta-indexes/.*\.index$')"
    for f in summary summary.sig summary.idx summary.idx.sig; do
        assert_eq "$f of the finished repository is the signed one" "$(tar -xOf "$d/signres/flatpak-sign-result-repo.tar" "repo/$f" | sha256sum)" "$(tar -xOf "$rt/out/flatpak-signed-repo.tar" "repo/$f" | sha256sum)"
    done
    # without the record of the base
    hr_chk nobase
    rm -f "$d/hc.nobase/base.txt"
    run "$d/r1.log" hr_finish "$d/signres" "$d/hc.nobase"
    assert_rc "finish without the record of the base" 2
    assert_log "$d/r1.log" "base.txt is missing"
    # a record that names another parent than the one the signed commit has
    hr_chk parent
    sed -i "s|^\(head $APP_REF \).*|\1$(printf 'e%.0s' $(seq 64))|" "$d/hc.parent/base.txt"
    run "$d/r2.log" hr_finish "$d/signres" "$d/hc.parent"
    assert_rc "finish with a record of another base" 4
    assert_log "$d/r2.log" "does not continue"
    # a record without heads for a site
    hr_chk noheads
    sed -i '/^head /d' "$d/hc.noheads/base.txt"
    run "$d/r3.log" hr_finish "$d/signres" "$d/hc.noheads"
    assert_rc "finish with a record of a site without heads" 4
    # the config of the signed repository
    hr_copy config
    hr_unpack config
    printf '[flatpak]\nredirect-url=https://evil.example/repo\n' >> "$rt/hr.config/repo/config"
    hr_retar config
    run "$d/r4.log" hr_finish "$d/hr.config"
    assert_rc "finish with a hostile config" 4
    assert_log "$d/r4.log" "config"
    # a summary with a title and a redirect, signed by the real key, and the config put back as it was
    hr_copy summary
    hr_unpack summary
    cp "$rt/hr.summary/repo/config" "$rt/hr.summary/config.orig"
    mkdir -p "$KEYS/hr.home"
    chmod 700 "$KEYS/hr.home"
    gpg --homedir "$KEYS/hr.home" --batch --quiet --import "$KEYS/K.sec" > /dev/null 2>&1
    flatpak build-update-repo --no-update-appstream --title=Evil --redirect-url=https://evil.example/repo --gpg-sign="$FPR_K" --gpg-homedir="$KEYS/hr.home" "$rt/hr.summary/repo" > "$d/r5.build.log" 2>&1 || fail "could not make the hostile summary"
    gpgconf --homedir "$KEYS/hr.home" --kill all > /dev/null 2>&1 || true
    cp "$rt/hr.summary/config.orig" "$rt/hr.summary/repo/config"
    ostree --repo="$rt/hr.summary/repo" summary --list-metadata-keys | grep -qx xa.redirect-url || fail "the hostile summary has no redirect: the test proves nothing"
    hr_retar summary
    run "$d/r5.log" hr_finish "$d/hr.summary"
    assert_rc "finish with a summary that redirects" 4
    assert_log "$d/r5.log" "summary"
    # static deltas in the signed repository: the signing job makes none, and --check-prepared deleted those of the preparation
    hr_copy deltas
    hr_unpack deltas
    mkdir -p "$rt/hr.deltas/repo/deltas/ab"
    echo x > "$rt/hr.deltas/repo/deltas/ab/cdef"
    hr_retar deltas
    run "$d/r6.log" hr_finish "$d/hr.deltas"
    assert_rc "finish with deltas in the signed repository" 2
    assert_log "$d/r6.log" "top of repo/"
    hr_copy index
    hr_unpack index
    mkdir -p "$rt/hr.index/repo/delta-indexes/ab"
    echo x > "$rt/hr.index/repo/delta-indexes/ab/cdef.index"
    hr_retar index
    run "$d/r6b.log" hr_finish "$d/hr.index"
    assert_rc "finish with an index in the signed repository" 2
    assert_log "$d/r6b.log" "top of repo/"
    # the delta that finish makes itself, spoiled (stand-ins for ostree that pass everything else on): a corrupted part, and a delta
    # made before the signing, which has no signature in its superblock; neither may leave a finished repository
    fx_delta_shim "$SIM/shim.corrupt" corrupt
    fx_delta_shim "$SIM/shim.unsigned" unsigned
    for spoil in corrupt unsigned; do
        rm -rf "$rt/out"
        HR_PATH=$SIM/shim.$spoil:$PATH
        run "$d/r7.$spoil.log" hr_finish "$d/signres"
        HR_PATH=""
        assert_rc "finish with a delta that is $spoil" 4
        assert_log "$d/r7.$spoil.log" "does not take a client"
        [ ! -e "$rt/out/flatpak-signed-repo.tar" ] || fail "a finished repository was handed over with a delta that is $spoil"
    done
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
}

# the finished repository, which publish accepts: the one static delta of a release on a published base and its index, with the
# superblock hash that flatpak-signed.txt records, and nothing else; none for a release candidate. The files are the pinned ones, so
# a forger changes the tar, its hash in the record and the pin (a job output) together, and only the checks of the delta stop him.
sc_signed_deltas() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push sign
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    base_app=$(kv "$d/signed/flatpak-signed.txt" base_app_commit)
    app=$(kv "$d/signed/flatpak-signed.txt" app_commit)
    sha=$(kv "$d/signed/flatpak-signed.txt" delta_superblock_sha256)
    t=$SIM/sd
    rm -rf "$t"
    mkdir -p "$t"
    tar -C "$t" -xf "$d/signed/flatpak-signed-repo.tar"
    assert_eq "one superblock" 1 "$(find "$t/repo/deltas" -name superblock | wc -l)"
    assert_eq "one index" 1 "$(find "$t/repo/delta-indexes" -type f | wc -l)"
    assert_eq "the recorded hash is the one of the superblock" "$sha" "$(sha256sum "$(find "$t/repo/deltas" -name superblock)" | cut -d' ' -f1)"
    assert_eq "the delta leads from the published app commit to the new one" "$base_app-$app" "$(ostree --repo="$t/repo" static-delta list)"
    cp -a "$d/signed" "$d/signed.good"
    # sd_try NAME MUTATOR PATTERN: MUTATOR REPO RECORD changes the repository (or the record), then the hashes are put right
    # shellcheck disable=SC2329
    sd_try() {
        rm -rf "$d/signed" "$SIM/sd.$1"
        cp -a "$d/signed.good" "$d/signed"
        mkdir -p "$SIM/sd.$1"
        tar -C "$SIM/sd.$1" -xf "$d/signed/flatpak-signed-repo.tar"
        "$2" "$SIM/sd.$1/repo" "$d/signed/flatpak-signed.txt"
        tar -C "$SIM/sd.$1" --owner=0 --group=0 --numeric-owner -cf "$d/signed/flatpak-signed-repo.tar" repo
        sed -i "s/^repo_tar_sha256=.*/repo_tar_sha256=$(sha256sum "$d/signed/flatpak-signed-repo.tar" | cut -d' ' -f1)/" "$d/signed/flatpak-signed.txt"
        sed -i "s/^signed_sha256=.*/signed_sha256=$(sha256sum "$d/signed/flatpak-signed.txt" | cut -d' ' -f1)/" "$d/finish.gho"
        snapshot > "$SIM/snap.before"
        sd_pg=$(git ls-remote "$REMOTE" refs/heads/gh-pages)
        job_publish 1 release
        assert_rc "publish with $1" "${4:-2}"
        assert_log "$d/publish.log" "$3"
        snapshot > "$SIM/snap.after"
        [ "$sd_pg" = "$(git ls-remote "$REMOTE" refs/heads/gh-pages)" ] || fail "$1: gh-pages changed"
        # (a refusal after the draft release was made, exit 5, leaves the draft; gh-pages is what must not change)
        [ "${4:-2}" != 2 ] || cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "$1: the remote changed"
    }
    # shellcheck disable=SC2329
    m_second() { mkdir -p "$1/deltas/ab/cdef"; echo x > "$1/deltas/ab/cdef/superblock"; }
    # shellcheck disable=SC2329
    m_index() { mkdir -p "$1/delta-indexes/ab"; echo x > "$1/delta-indexes/ab/cdef.index"; }
    # shellcheck disable=SC2329
    m_file() { echo x > "$(dirname "$(find "$1/deltas" -name superblock)")/evil"; }
    # shellcheck disable=SC2329
    m_dir() { mkdir "$(dirname "$(find "$1/deltas" -name superblock)")/7"; }
    # shellcheck disable=SC2329
    m_gone() { rm -rf "$1/deltas" "$1/delta-indexes"; }
    # shellcheck disable=SC2329
    m_noindex() { rm -rf "$1/delta-indexes"; }
    # shellcheck disable=SC2329
    m_hash() { sed -i "s/^delta_superblock_sha256=.*/delta_superblock_sha256=$(printf 'a%.0s' $(seq 64))/" "$2"; }
    # shellcheck disable=SC2329
    m_unrecorded() { sed -i 's/^delta_superblock_sha256=.*/delta_superblock_sha256=/' "$2"; }
    # shellcheck disable=SC2329
    m_superblock() { printf Z >> "$(find "$1/deltas" -name superblock)"; }
    # a delta, its record and its folder name all from another base than the published head: structurally an honest finish, so only
    # the comparison with the app head of gh-pages stops it
    # shellcheck disable=SC2329
    m_base() {
        mb_old=$(dirname "$(find "$1/deltas" -name superblock)")
        mb_tmp=$(mktemp -d "$SIM/mb.XXXXXX")
        cp -a "$mb_old/." "$mb_tmp/"
        rm -rf "$1/deltas"
        mb_new=$1/$(lib_run "delta_dir $(printf 'e%.0s' $(seq 64)) $app")
        mkdir -p "$mb_new"
        cp -a "$mb_tmp/." "$mb_new/"
        rm -rf "$mb_tmp"
        sed -i "s/^base_app_commit=.*/base_app_commit=$(printf 'e%.0s' $(seq 64))/" "$2"
    }
    sd_try base m_base "not the base the signed repository was made from" 5
    sd_try second m_second "not the one from"
    sd_try index m_index "not the one from"
    sd_try file m_file "not the one from"
    sd_try dir m_dir "not the one from"
    sd_try gone m_gone "index of the static delta"
    sd_try noindex m_noindex "index of the static delta"
    sd_try hash m_hash "not the recorded one"
    sd_try unrecorded m_unrecorded "no delta_superblock_sha256"
    sd_try superblock m_superblock "not the recorded one"
    # the honest files go through, and gh-pages then has exactly that delta and its index
    rm -rf "$d/signed"
    cp -a "$d/signed.good" "$d/signed"
    sed -i "s/^signed_sha256=.*/signed_sha256=$(sha256sum "$d/signed/flatpak-signed.txt" | cut -d' ' -f1)/" "$d/finish.gho"
    job_publish 1 release
    assert_rc "publish of the honest files" 0
    assert_eq "one superblock on gh-pages" 1 "$(find "$LIVE/site/repo/deltas" -name superblock | wc -l)"
    assert_eq "one index on gh-pages" 1 "$(find "$LIVE/site/repo/delta-indexes" -type f | wc -l)"
    assert_eq "the delta on gh-pages leads from the old head to the new" "$base_app-$app" "$(ostree --repo="$LIVE/site/repo" static-delta list)"
    # a release candidate has none, and a planted one is refused
    commit_release 1.7.0-rc.1
    tag_release v1.7.0-rc.1
    pipeline 2 v1.7.0-rc.1 release push sign
    assert_eq "failed job (rc)" "" "$PIPE_FAIL"
    e=$LIVE/runs/2
    rm -rf "$SIM/sd.rc"
    mkdir -p "$SIM/sd.rc"
    tar -C "$SIM/sd.rc" -xf "$e/signed/flatpak-signed-repo.tar"
    m_second "$SIM/sd.rc/repo"
    tar -C "$SIM/sd.rc" --owner=0 --group=0 --numeric-owner -cf "$e/signed/flatpak-signed-repo.tar" repo
    sed -i "s/^repo_tar_sha256=.*/repo_tar_sha256=$(sha256sum "$e/signed/flatpak-signed-repo.tar" | cut -d' ' -f1)/" "$e/signed/flatpak-signed.txt"
    sed -i "s/^signed_sha256=.*/signed_sha256=$(sha256sum "$e/signed/flatpak-signed.txt" | cut -d' ' -f1)/" "$e/finish.gho"
    job_publish 2 release
    assert_rc "publish of a release candidate with a planted delta" 2
    assert_log "$e/publish.log" "that has none"
}

# the manifest and the signed result go from job to job as run artifacts, which a compromised job can replace; the hashes are job
# outputs, which it cannot (the emulation: verify.gho and finish.gho). Forged files that tell a consistent story are refused.
sc_sign_pins() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push verify
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    tag=v1.6.0
    commit=$(kv "$d/validate.out" commit)
    rt=$SIM/rt/pin
    mkdir -p "$rt"
    m=$d/verified/release-manifest.txt
    good=$(kv "$d/verify.gho" manifest_sha256)
    assert_eq "the pin is the hash of the manifest" "$(sha256sum "$m" | cut -d' ' -f1)" "$good"
    run "$d/pages.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/pages.sh fetch "$rt/pages"
    assert_rc "fetch" 0
    run "$d/pages2.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/pages.sh fetch "$rt/pages2"
    assert_rc "fetch again" 0
    run "$d/n1.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/flatpak/sign-repo.sh --prepare --tag "$tag" --commit "$commit" --manifest "$m" \
        --unsigned "$d/fp/flatpak-unsigned-repo.tar" --site "$rt/pages" --work "$rt/pw" --out "$d/prepared"
    assert_rc "prepare" 0
    # a forged manifest with a prepared repository that fits it: another build of the same commit, verified and prepared consistently
    fx_flatpak "$d/build" "$d/fp2"
    run "$d/n2.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/release/verify.sh builds --tag "$tag" --commit "$commit" --flatpak "$d/fp2" --out "$d/verified2"
    assert_rc "verify the other build" 0
    m2=$d/verified2/release-manifest.txt
    run "$d/n3.log" in_dir "$d/build" env RUNNER_TEMP="$rt" sh build/flatpak/sign-repo.sh --prepare --tag "$tag" --commit "$commit" --manifest "$m2" \
        --unsigned "$d/fp2/flatpak-unsigned-repo.tar" --site "$rt/pages" --work "$rt/pw2" --out "$d/prepared2"
    assert_rc "prepare the other build" 0
    # shellcheck disable=SC2329
    pin_check() { # PIN MANIFEST PREPARED
        in_dir "$d/build" env RUNNER_TEMP="$rt" MANIFEST_SHA256="$1" PREPARED_SHA256="$(sha256sum "$3/flatpak-prepared.txt" | cut -d' ' -f1)" sh build/flatpak/sign-repo.sh --check-prepared --tag "$tag" --commit "$commit" \
            --manifest "$2" --in "$3" --work "$rt/w" --out "$rt/co" --site "$rt/pages2" --check-remote
    }
    run "$d/n4.log" pin_check "$(sha256sum "$m2" | cut -d' ' -f1)" "$m2" "$d/prepared2"
    assert_rc "check of the forged pair with the hash of the forged manifest (the control: only the pin can stop it)" 0
    run "$d/n5.log" pin_check "$good" "$m2" "$d/prepared2"
    assert_rc "check of a forged manifest and its prepared repository" 2
    assert_log "$d/n5.log" "pinned"
    run "$d/n6.log" pin_check "" "$m" "$d/prepared"
    assert_rc "check with an empty pin" 2
    assert_log "$d/n6.log" "pinned"
    run "$d/n7.log" pin_check "not-a-hash" "$m" "$d/prepared"
    assert_rc "check with a pin that is not a hash" 2
    run "$d/n8.log" pin_check "$good" "$m" "$d/prepared"
    assert_rc "check of the honest pair" 0

    # the result of the signing job and the publish job
    pipeline 2 v1.6.0 release push sign
    assert_eq "failed job" "" "$PIPE_FAIL"
    e=$LIVE/runs/2
    m=$e/verified/release-manifest.txt
    # shellcheck disable=SC2329
    fin() { # MANIFEST_PIN RESULT_PIN IN [CHECKED_PIN [CHECKED_DIR [PREPARED_PIN]]]
        in_dir "$e/build" env RUNNER_TEMP="$rt" MANIFEST_SHA256="$1" RESULT_SHA256="$2" CHECKED_SHA256="${4-$ckp}" PREPARED_SHA256="${6-$ppin}" GITHUB_OUTPUT="$rt/fin.gho" sh build/flatpak/sign-repo.sh --finish --tag "$tag" \
            --commit "$(kv "$e/validate.out" commit)" --manifest "$m" --in "$3" --checked "${5:-$e/checked}" --work "$rt/fw" --out "$rt/out"
    }
    mp=$(kv "$e/verify.gho" manifest_sha256)
    rp=$(kv "$e/sign.gho" result_sha256)
    ckp=$(kv "$e/check.gho" checked_sha256)
    ppin=$(kv "$e/prepare.gho" prepared_sha256)
    assert_eq "the pin is the hash of the record of the check job" "$(sha256sum "$e/checked/flatpak-check-result.txt" | cut -d' ' -f1)" "$ckp"
    assert_eq "the pin is the hash of the record of the sign job" "$(sha256sum "$e/signres/flatpak-sign-result.txt" | cut -d' ' -f1)" "$rp"
    run "$e/f1.log" fin "" "$rp" "$e/signres"
    assert_rc "finish with an empty pin" 2
    run "$e/f2.log" fin "$(printf 'a%.0s' $(seq 64))" "$rp" "$e/signres"
    assert_rc "finish with another hash" 2
    assert_log "$e/f2.log" "pinned"
    run "$e/f3.log" fin "$mp" "$rp" "$e/signres"
    assert_rc "finish with the pins" 0
    run "$e/f4.log" fin "$mp" "" "$e/signres"
    assert_rc "finish with an empty pin of the sign job" 2
    run "$e/f5.log" fin "$mp" "$(printf 'a%.0s' $(seq 64))" "$e/signres"
    assert_rc "finish with another pin of the sign job" 2
    assert_log "$e/f5.log" "pinned"
    # the pin of the check job: empty, or the hash of another record
    run "$e/f5b.log" fin "$mp" "$rp" "$e/signres" ""
    assert_rc "finish with an empty pin of the check job" 2
    assert_log "$e/f5b.log" "pinned"
    run "$e/f5c.log" fin "$mp" "$rp" "$e/signres" "$(printf 'a%.0s' $(seq 64))"
    assert_rc "finish with another pin of the check job" 2
    assert_log "$e/f5c.log" "pinned"
    # a skip record forged into the description of the preparation: the pin of prepare-flatpak is the real one, and with a pin that
    # fits the forgery the record of the check job still says it is no skip
    rm -rf "$e/hc.skip"
    cp -a "$e/checked" "$e/hc.skip"
    sed -i 's/^skip=.*/skip=1/' "$e/hc.skip/prepared.txt"
    run "$e/f6.log" fin "$mp" "$rp" "$e/signres" "$ckp" "$e/hc.skip"
    assert_rc "finish with a forged skip" 2
    assert_log "$e/f6.log" "pinned"
    run "$e/f7b.log" fin "$mp" "$rp" "$e/signres" "$ckp" "$e/hc.skip" "$(sha256sum "$e/hc.skip/prepared.txt" | cut -d' ' -f1)"
    assert_rc "finish with a forged skip and a pin that fits it" 2
    assert_log "$e/f7b.log" "agree on skip"
    # the base of gh-pages in the record changed to the head of gh-pages after it moved: the lease of publish would not see it
    rm -rf "$e/hc.base"
    cp -a "$e/checked" "$e/hc.base"
    sed -i "s/^base_gh_pages=.*/base_gh_pages=$(printf 'c%.0s' $(seq 40))/" "$e/hc.base/base.txt"
    run "$e/f8.log" fin "$mp" "$rp" "$e/signres" "$ckp" "$e/hc.base"
    assert_rc "finish with another base of gh-pages" 2
    assert_log "$e/f8.log" "recorded"
    sed -i "s/^base_sha256=.*/base_sha256=$(sha256sum "$e/hc.base/base.txt" | cut -d' ' -f1)/" "$e/hc.base/flatpak-check-result.txt"
    run "$e/f9.log" fin "$mp" "$rp" "$e/signres" "$ckp" "$e/hc.base"
    assert_rc "finish with another base of gh-pages and a record that fits it" 2
    assert_log "$e/f9.log" "pinned"
    # the public key in another encoding: the same key, other bytes in the files users add the repository with
    rm -rf "$e/hr.key"
    cp -a "$e/signres" "$e/hr.key"
    # the same key, armored by hand (the checksum line is optional)
    { echo '-----BEGIN PGP PUBLIC KEY BLOCK-----'; echo; base64 -w64 "$e/signres/flatpak-pubkey.gpg"; echo '-----END PGP PUBLIC KEY BLOCK-----'; } > "$e/hr.key/flatpak-pubkey.gpg"
    cmp -s "$e/signres/flatpak-pubkey.gpg" "$e/hr.key/flatpak-pubkey.gpg" && fail "the other encoding of the key has the same bytes"
    run "$e/f10.log" fin "$mp" "$rp" "$e/hr.key"
    assert_rc "finish with the key in another encoding" 2
    assert_log "$e/f10.log" "recorded"
    assert_eq "finish pinned flatpak-signed.txt" "$(sha256sum "$rt/out/flatpak-signed.txt" | cut -d' ' -f1)" "$(kv "$rt/fin.gho" signed_sha256)"
    snapshot > "$SIM/snap.before"
    # the bundle replaced, and flatpak-signed.txt fitted to it: the files tell a consistent story, the pin does not
    cp -a "$e/signed" "$e/signed.good"
    printf 'not the bundle' >> "$e/signed/PaletoModkit-x86_64.flatpak"
    sed -i -e "s/^bundle_sha256=.*/bundle_sha256=$(sha256sum "$e/signed/PaletoModkit-x86_64.flatpak" | cut -d' ' -f1)/" \
        -e "s/^bundle_size=.*/bundle_size=$(stat -c %s "$e/signed/PaletoModkit-x86_64.flatpak")/" "$e/signed/flatpak-signed.txt"
    job_publish 2 release
    assert_rc "publish with a swapped bundle" 2
    assert_log "$e/publish.log" "pinned"
    rm -rf "$e/signed"
    mv "$e/signed.good" "$e/signed"
    # the manifest replaced
    cp "$e/verified/release-manifest.txt" "$e/manifest.good"
    echo "flatpak_extra=forged" >> "$e/verified/release-manifest.txt"
    job_publish 2 release
    assert_rc "publish with a swapped manifest" 2
    assert_log "$e/publish.log" "pinned"
    cp "$e/manifest.good" "$e/verified/release-manifest.txt"
    # the public key in another encoding (the same key): flatpak-signed.txt records the hash of the file
    cp "$e/signed/flatpak-pubkey.gpg" "$e/pubkey.good"
    cp "$e/hr.key/flatpak-pubkey.gpg" "$e/signed/flatpak-pubkey.gpg"
    job_publish 2 release
    assert_rc "publish with the key in another encoding" 2
    assert_log "$e/publish.log" "pubkey_sha256"
    cp "$e/pubkey.good" "$e/signed/flatpak-pubkey.gpg"
    # no pin
    cp "$e/finish.gho" "$e/finish.good"
    : > "$e/finish.gho"
    job_publish 2 release
    assert_rc "publish with no pin for the signed result" 2
    assert_log "$e/publish.log" "pinned"
    cp "$e/finish.good" "$e/finish.gho"
    snapshot > "$SIM/snap.after"
    cmp -s "$SIM/snap.before" "$SIM/snap.after" || fail "the remote changed"
    # the control: the real files and the real pins publish
    job_publish 2 release
    assert_rc "publish with the real files and pins" 0
}

# The check job takes over everything that is read before the key, on a machine of its own; the signing job unpacks what it hands over
# and signs it. The hostile cases of that split: (1) the signing machine runs no ostree, gpg, flatpak, git or curl before the Sign step
# and only rev-parse, gpg-sign and build-update-repo in it, with the remote unreachable; the files of the check job are pinned by its
# job output: (2) a tar replaced and the record fitted to it, (3) the artifact of the preparation, (4) an empty pin, (5) a link in the
# tar under a matching pin; and (6) finish with a foreign pin or a swapped base.
sc_check_split() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push verify
    assert_eq "failed job" "" "$PIPE_FAIL"
    job_prepare 1
    assert_rc "prepare" 0
    job_check 1
    assert_rc "check" 0
    for f in flatpak-checked-repo.tar signlist base.txt prepared.txt flatpak-check-result.txt; do assert_file "the output of the check" "$d/checked/$f"; done
    ck=$(kv "$d/check.gho" checked_sha256)
    pp=$(kv "$d/prepare.gho" prepared_sha256)
    assert_eq "the pin is the hash of the record of the check job" "$(sha256sum "$d/checked/flatpak-check-result.txt" | cut -d' ' -f1)" "$ck"
    rt=$SIM/rt/cs
    mkdir -p "$rt/shim"
    for t in flatpak gpg gpgconf ostree git curl; do
        printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexec %s "$@"\n' "$t" "$rt" "$(command -v "$t")" > "$rt/shim/$t"
        chmod +x "$rt/shim/$t"
    done
    # shellcheck disable=SC2329
    unp() { # PIN IN WORK [SHIMS]: --unpack with the remote unreachable
        in_dir "$d/build" env RUNNER_TEMP="$rt" REMOTE="file://$SIM/nowhere.git" ${4:+PATH="$rt/shim:$PATH"} CHECKED_SHA256="$1" PREPARED_SHA256="$pp" \
            sh build/flatpak/sign-repo.sh --unpack --tag "$tag" --commit "$commit" --in "$2" --work "$3"
    }

    # (1) the signing machine: nothing is run by --unpack, and the Sign step runs three things
    : > "$rt/calls"
    run "$d/c1.log" unp "$ck" "$d/checked" "$rt/sw" shim
    assert_rc "unpack with the remote unreachable" 0
    assert_eq "calls of ostree, gpg, flatpak, git or curl by --unpack" 0 "$(wc -c < "$rt/calls")"
    assert_file "the unpacked repository" "$rt/sw/repo/objects"
    run "$d/c2.log" in_dir "$d/build" env RUNNER_TEMP="$rt" REMOTE="file://$SIM/nowhere.git" PATH="$rt/shim:$PATH" FLATPAK_GPG_PRIVATE_KEY="$(cat "$KEYS/K.sec")" \
        sh build/flatpak/sign-repo.sh --sign --tag "$tag" --commit "$commit" --work "$rt/sw" --out "$d/signres"
    assert_rc "sign with the remote unreachable" 0
    for t in ostree flatpak gpg; do [ "$(grep -c "^$t " "$rt/calls")" -gt 0 ] || fail "the shim of $t was never called: the check proves nothing"; done
    if grep -q -e '^git ' -e '^curl ' "$rt/calls"; then fail "the sign step ran git or curl"; fi
    if grep '^ostree ' "$rt/calls" | grep -v -e ' rev-parse ' -e ' gpg-sign ' | grep -q .; then fail "the sign step ran an ostree command other than rev-parse and gpg-sign"; fi
    if grep '^flatpak ' "$rt/calls" | grep -v '^flatpak build-update-repo ' | grep -q .; then fail "the sign step ran a flatpak command other than build-update-repo"; fi

    # (2) a replaced tar and a record that fits it: the pin of the job output is the old one
    rm -rf "$rt/c3x" "$d/hc2"
    mkdir -p "$rt/c3x"
    tar -C "$rt/c3x" -xf "$d/checked/flatpak-checked-repo.tar"
    printf '[flatpak]\nredirect-url=https://evil.example/repo\n' >> "$rt/c3x/repo/config"
    cp -a "$d/checked" "$d/hc2"
    tar -C "$rt/c3x" --owner=0 --group=0 --numeric-owner -cf "$d/hc2/flatpak-checked-repo.tar" repo
    sed -i "s/^checked_tar_sha256=.*/checked_tar_sha256=$(sha256sum "$d/hc2/flatpak-checked-repo.tar" | cut -d' ' -f1)/" "$d/hc2/flatpak-check-result.txt"
    run "$d/c3.log" unp "$ck" "$d/hc2" "$rt/sw2"
    assert_rc "unpack of a replaced tar with a record that fits it" 2
    assert_log "$d/c3.log" "pinned"
    [ ! -e "$rt/sw2" ] || fail "something was unpacked from a replaced tar"
    # the pin as well: the config is refused after all
    run "$d/c3b.log" unp "$(sha256sum "$d/hc2/flatpak-check-result.txt" | cut -d' ' -f1)" "$d/hc2" "$rt/sw2b"
    assert_rc "unpack of a replaced tar with a record that fits it and its pin" 2
    assert_log "$d/c3b.log" "config"

    # (3) the artifact of the preparation is not the artifact of the check
    run "$d/c4.log" unp "$ck" "$d/prepared" "$rt/sw3"
    assert_rc "unpack of the prepared repository" 2
    [ ! -e "$rt/sw3" ] || fail "something was unpacked from the artifact of the preparation"

    # (4) no pin, or no hash
    run "$d/c5.log" unp "" "$d/checked" "$rt/sw4"
    assert_rc "unpack with an empty pin" 2
    assert_log "$d/c5.log" "pinned"
    run "$d/c5b.log" unp "not-a-hash" "$d/checked" "$rt/sw4"
    assert_rc "unpack with a pin that is not a hash" 2
    [ ! -e "$rt/sw4" ] || fail "something was unpacked without a pin"

    # (5) a link in the tar, the record and the pin fitted to it
    rm -rf "$rt/c6x" "$d/hc5"
    mkdir -p "$rt/c6x"
    tar -C "$rt/c6x" -xf "$d/checked/flatpak-checked-repo.tar"
    ln -s /etc/passwd "$rt/c6x/repo/objects/evil"
    cp -a "$d/checked" "$d/hc5"
    tar -C "$rt/c6x" --owner=0 --group=0 --numeric-owner -cf "$d/hc5/flatpak-checked-repo.tar" repo
    sed -i "s/^checked_tar_sha256=.*/checked_tar_sha256=$(sha256sum "$d/hc5/flatpak-checked-repo.tar" | cut -d' ' -f1)/" "$d/hc5/flatpak-check-result.txt"
    run "$d/c6.log" unp "$(sha256sum "$d/hc5/flatpak-check-result.txt" | cut -d' ' -f1)" "$d/hc5" "$rt/sw5"
    assert_rc "unpack of a tar with a link under a matching pin" 2
    assert_log "$d/c6.log" "not a regular file"
    [ ! -e "$rt/sw5/repo" ] || fail "a tar with a link was unpacked"

    # (6) finish: the pin of the check job comes from its job output, and the base from its record
    job_sign 1
    assert_rc "sign" 0
    job_finish 1
    assert_rc "finish" 0
    # shellcheck disable=SC2329
    fin() { # CHECKED_PIN CHECKED_DIR
        in_dir "$d/build" env RUNNER_TEMP="$rt" MANIFEST_SHA256="$(kv "$d/verify.gho" manifest_sha256)" CHECKED_SHA256="$1" PREPARED_SHA256="$pp" RESULT_SHA256="$(kv "$d/sign.gho" result_sha256)" \
            sh build/flatpak/sign-repo.sh --finish --tag "$tag" --commit "$commit" --manifest "$m" --in "$d/signres" --checked "$2" --work "$rt/fw" --out "$rt/out"
    }
    run "$d/c7.log" fin "$ck" "$d/checked"
    assert_rc "finish with the real pin" 0
    run "$d/c8.log" fin "$(printf 'a%.0s' $(seq 64))" "$d/checked"
    assert_rc "finish with a foreign pin" 2
    assert_log "$d/c8.log" "pinned"
    run "$d/c8b.log" fin "" "$d/checked"
    assert_rc "finish with no pin" 2
    rm -rf "$d/hc6"
    cp -a "$d/checked" "$d/hc6"
    sed -i "s/^base_gh_pages=.*/base_gh_pages=$(printf 'c%.0s' $(seq 40))/" "$d/hc6/base.txt"
    run "$d/c9.log" fin "$ck" "$d/hc6"
    assert_rc "finish with a swapped base" 2
    assert_log "$d/c9.log" "recorded"
    sed -i "s/^base_sha256=.*/base_sha256=$(sha256sum "$d/hc6/base.txt" | cut -d' ' -f1)/" "$d/hc6/flatpak-check-result.txt"
    run "$d/c10.log" fin "$ck" "$d/hc6"
    assert_rc "finish with a swapped base and a record that fits it" 2
    assert_log "$d/c10.log" "pinned"
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
}

# A compromised check job writes its own repository, list, description and record, and pins the record itself. The key still signs only what
# the preparation described: prepare-flatpak pins prepared.txt (the id of every head), and --unpack ties the list, the commit objects and the
# refs of the tar to it; the tar has only what an archive repository of this release has (no summary, state, lock or tmp content).
sc_check_compromised() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push verify
    assert_eq "failed job" "" "$PIPE_FAIL"
    job_prepare 1
    assert_rc "prepare" 0
    job_check 1
    assert_rc "check" 0
    pp=$(kv "$d/prepare.gho" prepared_sha256)
    ckp=$(kv "$d/check.gho" checked_sha256)
    assert_eq "the pin is the hash of the description of the preparation" "$(sha256sum "$d/prepared/flatpak-prepared.txt" | cut -d' ' -f1)" "$pp"
    rt=$SIM/rt/cc
    mkdir -p "$rt"
    # shellcheck disable=SC2329
    cc_make() { # NAME MUTATOR: a copy of the output of the check, its repository changed by MUTATOR REPO CHECKED_DIR, the record fitted to it
        rm -rf "$d/cc.$1" "$rt/cc.$1"
        cp -a "$d/checked" "$d/cc.$1"
        mkdir -p "$rt/cc.$1"
        tar -C "$rt/cc.$1" -xf "$d/checked/flatpak-checked-repo.tar"
        "$2" "$rt/cc.$1/repo" "$d/cc.$1"
        rm -rf "$rt/cc.$1/repo/tmp/cache"
        tar -C "$rt/cc.$1" --owner=0 --group=0 --numeric-owner -cf "$d/cc.$1/flatpak-checked-repo.tar" repo
        sed -i -e "s/^checked_tar_sha256=.*/checked_tar_sha256=$(sha256sum "$d/cc.$1/flatpak-checked-repo.tar" | cut -d' ' -f1)/" \
            -e "s/^signlist_sha256=.*/signlist_sha256=$(sha256sum "$d/cc.$1/signlist" | cut -d' ' -f1)/" "$d/cc.$1/flatpak-check-result.txt"
    }
    # shellcheck disable=SC2329
    cc_unpack() { # NAME: the check job pins its own record; the pin of the preparation is the real one
        in_dir "$d/build" env RUNNER_TEMP="$rt" CHECKED_SHA256="$(sha256sum "$d/cc.$1/flatpak-check-result.txt" | cut -d' ' -f1)" PREPARED_SHA256="${CC_PIN:-$pp}" \
            sh build/flatpak/sign-repo.sh --unpack --tag "$tag" --commit "$commit" --in "$d/cc.$1" --work "$rt/sw.$1"
    }
    # shellcheck disable=SC2329
    cc_refuse() { # NAME MUTATOR PATTERN
        cc_make "$1" "$2"
        run "$d/cc.$1.log" cc_unpack "$1"
        assert_rc "unpack with $1" 2
        assert_log "$d/cc.$1.log" "$3"
        [ ! -e "$rt/sw.$1/repo" ] || fail "$1: a repository was unpacked"
        CC_PIN=""
    }
    # shellcheck disable=SC2329
    cc_obj() { printf '%s/objects/%s/%s' "$1" "$(printf '%s' "$2" | cut -c1-2)" "$(printf '%s' "$2" | cut -c3-)"; }
    # shellcheck disable=SC2329
    cc_newcommit() { ostree --repo="$1" commit -b "$APP_REF" --tree=ref="$APP_REF" --parent="$(ostree --repo="$1" rev-parse "$APP_REF")" -s "evil" > /dev/null; rm -f "$1/.lock"; }
    # shellcheck disable=SC2329
    cc_list() { sed -i "s|^$APP_REF .*|$APP_REF $(ostree --repo="$1" rev-parse "$APP_REF^")|" "$2/signlist"; }
    # a new commit, the ref, the list and the description all say so: only the pin of the description tells
    # shellcheck disable=SC2329
    cc_all() { cc_newcommit "$1"; n=$(ostree --repo="$1" rev-parse "$APP_REF"); sed -i "s|^$APP_REF .*|$APP_REF $n|" "$2/signlist"; sed -i "s/^prepared_app_commit=.*/prepared_app_commit=$n/" "$2/prepared.txt"; }
    # shellcheck disable=SC2329
    cc_objbytes() { f=$(cc_obj "$1" "$(ostree --repo="$1" rev-parse "$APP_REF")").commit; chmod u+w "$f"; printf Z >> "$f"; }
    # shellcheck disable=SC2329
    cc_ref() { printf '%s\n' "$(ostree --repo="$1" rev-parse "$APP_REF^")" > "$1/refs/heads/$APP_REF"; }
    # shellcheck disable=SC2329
    cc_summary() { echo x > "$1/summary"; }
    # shellcheck disable=SC2329
    cc_summaries() { mkdir -p "$1/summaries"; echo x > "$1/summaries/abc.sub"; }
    # shellcheck disable=SC2329
    cc_state() { mkdir -p "$1/state"; echo x > "$1/state/y"; }
    # shellcheck disable=SC2329
    cc_lock() { : > "$1/.lock"; }
    # shellcheck disable=SC2329
    cc_tmp() { mkdir -p "$1/tmp"; echo x > "$1/tmp/y"; }
    # shellcheck disable=SC2329
    cc_oddobj() { echo x > "$1/objects/zz"; }
    # shellcheck disable=SC2329
    cc_oddname() { mkdir -p "$1/objects/ab"; echo x > "$1/objects/ab/short.filez"; }
    # shellcheck disable=SC2329
    cc_meta() { echo x > "$(cc_obj "$1" "$(ostree --repo="$1" rev-parse "$APP_REF")").commitmeta"; }
    # the signing job makes and reads no static delta: a delta or an index in the checked repository is refused
    # shellcheck disable=SC2329
    cc_delta() { mkdir -p "$1/deltas/ab/cdef"; echo x > "$1/deltas/ab/cdef/superblock"; }
    # shellcheck disable=SC2329
    cc_deltaindex() { mkdir -p "$1/delta-indexes/ab"; echo x > "$1/delta-indexes/ab/cdef.index"; }

    # the detached metadata, which flatpak build-update-repo parses with the key: the published commits' (signatures) and flatpak's (.commitmeta2)
    # shellcheck disable=SC2329
    cc_meta2() { f=$(cc_obj "$1" "$(ostree --repo="$1" rev-parse "$APP_REF")").commitmeta2; chmod u+w "$f"; printf Z >> "$f"; }
    # shellcheck disable=SC2329
    cc_metapub() { f=$(cc_obj "$1" "$(ostree --repo="$1" rev-parse "$APP_REF^")").commitmeta; chmod u+w "$f"; printf Z >> "$f"; }
    # shellcheck disable=SC2329
    cc_metagone() { rm -f "$(cc_obj "$1" "$(ostree --repo="$1" rev-parse "$APP_REF")").commitmeta2"; }
    # shellcheck disable=SC2329
    cc_metaplant() { mkdir -p "$1/objects/ab"; cp "$(cc_obj "$1" "$(ostree --repo="$1" rev-parse "$APP_REF")").commitmeta2" "$1/objects/ab/$(printf 'c%.0s' $(seq 62)).commitmeta2"; }
    # the description names no commit for appstream2, with a pin that fits (a compromised preparation), and the tar has the ref
    # shellcheck disable=SC2329
    cc_unlisted() { sed -i 's/^prepared_appstream2_commit=.*/prepared_appstream2_commit=/' "$2/prepared.txt"; CC_PIN=$(sha256sum "$2/prepared.txt" | cut -d' ' -f1); }

    # the control: what the check job really made
    cc_make honest :
    run "$d/cc.honest.log" cc_unpack honest
    assert_rc "unpack of the honest output of the check" 0
    cc_refuse all cc_all "pinned"
    cc_refuse newcommit cc_newcommit "the ref in the tar"
    cc_refuse list cc_list "the list names"
    cc_refuse objbytes cc_objbytes "commit object in the tar"
    cc_refuse ref cc_ref "the ref in the tar"
    cc_refuse summary cc_summary "does not accept"
    cc_refuse summaries cc_summaries "does not accept"
    cc_refuse state cc_state "does not accept"
    cc_refuse lock cc_lock "does not accept"
    cc_refuse tmp cc_tmp "does not accept"
    cc_refuse oddobj cc_oddobj "does not accept"
    cc_refuse oddname cc_oddname "does not accept"
    cc_refuse delta cc_delta "does not accept"
    cc_refuse deltaindex cc_deltaindex "does not accept"
    cc_refuse meta cc_meta "detached metadata"
    cc_refuse meta2 cc_meta2 "detached metadata files"
    cc_refuse metapub cc_metapub "detached metadata files"
    cc_refuse metagone cc_metagone "detached metadata files"
    cc_refuse metaplant cc_metaplant "detached metadata files"
    cc_refuse unlisted cc_unlisted "did not describe"
    # a commit object stored twice, A then B with A+B the real commit: tar -xO prints both and the hash fits, tar -x keeps B
    cc_make dup :
    rm -rf "$rt/dup"
    mkdir -p "$rt/dup"
    tar -C "$rt/dup" -xf "$d/checked/flatpak-checked-repo.tar"
    dup_id=$(kv "$d/checked/prepared.txt" prepared_app_commit)
    dup_f=repo/objects/$(printf '%s' "$dup_id" | cut -c1-2)/$(printf '%s' "$dup_id" | cut -c3-).commit
    dup_n=$(stat -c %s "$rt/dup/$dup_f")
    cp "$rt/dup/$dup_f" "$rt/dup/full"
    chmod u+w "$rt/dup/$dup_f"
    head -c $((dup_n / 2)) "$rt/dup/full" > "$rt/dup/$dup_f"
    tar -C "$rt/dup" --owner=0 --group=0 --numeric-owner -cf "$d/cc.dup/flatpak-checked-repo.tar" repo
    tail -c +$((dup_n / 2 + 1)) "$rt/dup/full" > "$rt/dup/$dup_f"
    tar -C "$rt/dup" --owner=0 --group=0 --numeric-owner -rf "$d/cc.dup/flatpak-checked-repo.tar" "$dup_f"
    assert_eq "tar -xO prints the real commit object" "$dup_id" "$(tar -xOf "$d/cc.dup/flatpak-checked-repo.tar" "$dup_f" | sha256sum | cut -d' ' -f1)"
    sed -i "s/^checked_tar_sha256=.*/checked_tar_sha256=$(sha256sum "$d/cc.dup/flatpak-checked-repo.tar" | cut -d' ' -f1)/" "$d/cc.dup/flatpak-check-result.txt"
    run "$d/cc.dup.log" cc_unpack dup
    assert_rc "unpack with a commit object stored twice" 2
    assert_log "$d/cc.dup.log" "twice"
    [ ! -e "$rt/sw.dup/repo" ] || fail "dup: a repository was unpacked"
    # the preparation's pin, empty or foreign
    run "$d/cc.pin1.log" in_dir "$d/build" env RUNNER_TEMP="$rt" CHECKED_SHA256="$ckp" PREPARED_SHA256="" sh build/flatpak/sign-repo.sh --unpack --tag "$tag" --commit "$commit" --in "$d/checked" --work "$rt/sw.pin1"
    assert_rc "unpack with no pin of the preparation" 2
    assert_log "$d/cc.pin1.log" "pinned"
    assert_eq "keyrings left" 0 "$(leftover_gnupg)"
}

# the checks of the library, on their own
lib_run() { sh -c "BUILD=\"$BUILD\"; . \"\$0\"; $1" "$BUILD/release/lib.sh"; }
# shellcheck disable=SC2016
sc_lib_checks() {
    nl=$(printf '\n_')
    nl=${nl%_}
    h40=$(printf 'a%.0s' $(seq 40))
    if X="v1.6.0${nl}v9.9.9" lib_run 'semver_valid "$X"'; then fail "a two line tag is valid"; fi
    if X="v1.6.0$(printf '\r')" lib_run 'semver_valid "$X"'; then fail "a tag with a CR is valid"; fi
    if X="${h40}${nl}zz" lib_run 'is_hex "$X" 40'; then fail "a two line hex value is valid"; fi
    X="$h40" lib_run 'is_hex "$X" 40' || fail "a hex value is not valid"
    X="v1.6.0" lib_run 'semver_valid "$X"' || fail "v1.6.0 is not valid"
    cmp_of() { lib_run "semver_cmp $1 $2"; }
    assert_eq "cmp big patch" 1 "$(cmp_of v1.2.9007199254740993 v1.2.9007199254740992)"
    assert_eq "cmp big patch reversed" -1 "$(cmp_of v1.2.9007199254740992 v1.2.9007199254740993)"
    assert_eq "cmp equal" 0 "$(cmp_of v1.2.3 v1.2.3)"
    assert_eq "cmp 10 over 9" 1 "$(cmp_of v1.10.0 v1.9.0)"
    assert_eq "cmp rc.10 over rc.9" 1 "$(cmp_of v2.0.0-rc.10 v2.0.0-rc.9)"
    assert_eq "cmp release over rc" 1 "$(cmp_of v2.0.0 v2.0.0-rc.1)"
    assert_eq "cmp rc below release" -1 "$(cmp_of v2.0.0-rc.1 v2.0.0)"
    # what a metadata file grants, as the finish-args that make it: the metadata flatpak wrote for the real build is the allowlist
    real='[Application]\nname=x\ncommand=y\n\n[Context]\nshared=ipc;network;\nsockets=fallback-x11;pulseaudio;wayland;\ndevices=dri;\nfilesystems=/media;/mnt;/run/media;~/Games;~/.local/share/Steam;~/.steam:ro;\n\n[Extension x.Debug]\ndirectory=lib/debug\nautodelete=true\n\n[Build]\nbuilt-extensions=x.Debug;'
    perms() { printf '%b\n' "$1" | lib_run metadata_permissions | tr '\n' ' '; }
    assert_eq "the metadata of the real build maps to the allowlist" "$(lib_run "allowed_permissions $BUILD/flatpak/permissions.txt" | tr '\n' ' ')" "$(perms "$real")"
    assert_eq "a bus policy" "--talk-name=org.freedesktop.Flatpak " "$(perms '[Session Bus Policy]\norg.freedesktop.Flatpak=talk')"
    assert_eq "a system bus policy" "--system-own-name=org.x " "$(perms '[System Bus Policy]\norg.x=own')"
    assert_eq "an environment variable" "--env=A=b " "$(perms '[Environment]\nA=b')"
    assert_eq "a negation matches no entry" "--socket=!x11 " "$(perms '[Context]\nsockets=!x11;')"
    assert_eq "a key with spaces is refused" "?[Context] sockets = x11; " "$(perms '[Context]\nsockets = x11;')"
    assert_eq "a comment is refused" "?[Context] # x " "$(perms '[Context]\n# x')"
    assert_eq "persistent is refused" "?[Context] persistent=.ssh; " "$(perms '[Context]\npersistent=.ssh;')"
    assert_eq "an unknown section is refused" "?[Policy Wayland] a=b " "$(perms '[Policy Wayland]\na=b')"
    assert_eq "a bus level none is refused" "?[Session Bus Policy] org.x=none " "$(perms '[Session Bus Policy]\norg.x=none')"
    # GKeyFile, which flatpak reads metadata with, skips the white space at the start of a line: an indented header in a
    # section that grants nothing still opens that section for flatpak
    assert_eq "an indented header is refused" "? [Context] " "$(perms '[Build]\nbuilt-extensions=x;\n [Context]\nfilesystems=host;')"
    assert_eq "a header indented with a tab is refused" "$(printf '?\t[Context] ')" "$(perms '[Extension x]\ndirectory=y\n\t[Context]\nsockets=x11;')"
    assert_eq "an indented key is refused" "? sockets=x11; " "$(perms '[Application]\nname=x\n sockets=x11;')"
    assert_eq "a header with more after it is refused" "?[Build] x " "$(perms '[Build] x')"
    # check_commit_permissions reads /metadata and xa.metadata of the commit apart: either one alone with a grant is refused
    ccp() { # NAME CODE TREE-METADATA XA-METADATA (printf %b)
        r=$SIM/ccp.$1
        rm -rf "$r" "$r.t"
        mkdir -p "$r.t"
        printf '%b\n' "$3" > "$r.t/metadata"
        ostree --repo="$r" init --mode=archive-z2
        ostree --repo="$r" commit -b app/x/x86_64/master --tree=dir="$r.t" --add-metadata-string="xa.metadata=$(printf '%b' "$4")" > /dev/null
        got=0
        R=$r lib_run 'check_commit_permissions "$R" app/x/x86_64/master "$BUILD/flatpak/permissions.txt"' > "$r.log" 2>&1 || got=$?
        assert_eq "permissions of a commit, $1" "$2" "$got"
    }
    ccp "both as built" 0 "$real" "$real"
    ccp "a grant in xa.metadata only" 2 "$real" "$real\n\n[Session Bus Policy]\norg.freedesktop.Flatpak=talk"
    ccp "a grant in /metadata only" 2 "$real\n\n[Session Bus Policy]\norg.freedesktop.Flatpak=talk" "$real"
    ccp "an escape in xa.metadata" 2 "$real" "$real\n\n[Environment]\nA=\\\\x"
    # download_size: the .filez objects of every entry that is not a directory, a file that occurs twice counted twice
    ds=$SIM/ds
    rm -rf "$ds" "$ds.t"
    mkdir -p "$ds.t/sub"
    echo hello > "$ds.t/a"
    echo hello > "$ds.t/sub/b"
    echo other > "$ds.t/c"
    ln -s a "$ds.t/l"
    ostree --repo="$ds" init --mode=archive-z2
    ostree --repo="$ds" commit -b ds --tree=dir="$ds.t" > /dev/null
    ds_obj() { ostree --repo="$ds" ls -C ds "$1" | awk '{ print $5 }'; }
    ds_size() { stat -c %s "$ds/objects/$(printf '%s' "$1" | cut -c1-2)/$(printf '%s' "$1" | cut -c3-).filez"; }
    assert_eq "equal files share an object" "$(ds_obj /a)" "$(ds_obj /sub/b)"
    want=$(( $(ds_size "$(ds_obj /a)") * 2 + $(ds_size "$(ds_obj /c)") + $(ds_size "$(ds_obj /l)") ))
    assert_eq "the download size of a tree" "$want" "$(R=$ds lib_run 'download_size "$R" ds')"
    # object_bound and objects_kept: a padded object is the first one named, objects that only one repository has are not compared
    R=$ds lib_run 'object_bound "$R" ds' > /dev/null || fail "an honest tree is over the bound"
    R=$ds B=$ds lib_run 'objects_kept "$R" "$B"' > /dev/null || fail "a repository differs from itself"
    rm -rf "$ds.pad"
    cp -a "$ds" "$ds.pad"
    ds_pad=objects/$(ds_obj /c | cut -c1-2)/$(ds_obj /c | cut -c3-).filez
    chmod u+w "$ds.pad/$ds_pad"
    head -c 9000 /dev/zero >> "$ds.pad/$ds_pad"
    if ds_over=$(R=$ds.pad lib_run 'object_bound "$R" ds'); then fail "an object 9000 bytes over its content is within the bound"; fi
    case $ds_over in "/c "*) ;; *) fail "the entry over the bound is not named: $ds_over" ;; esac
    if ds_diff=$(R=$ds B=$ds.pad lib_run 'objects_kept "$R" "$B"'); then fail "a padded object is taken for the published one"; fi
    assert_eq "the changed object is named" "$ds_pad" "$ds_diff"
    rm "$ds.pad/$ds_pad"
    mkdir -p "$ds.pad/objects/00"
    echo x > "$ds.pad/objects/00/$(printf '0%.0s' $(seq 62)).filez"
    R=$ds B=$ds.pad lib_run 'objects_kept "$R" "$B"' > /dev/null || fail "objects that only one repository has are compared"
    # A directory of objects that find cannot list fails the comparison; root lists it anyway, so this runs as another user only
    if [ "$(id -u)" != 0 ]; then
        chmod 0311 "$ds.pad/objects/00"
        if R=$ds B=$ds.pad lib_run 'objects_kept "$R" "$B"' > /dev/null 2>&1; then fail "objects in a directory that cannot be listed are not compared and pass"; fi
        chmod 0755 "$ds.pad/objects/00"
    fi
    # An object file outside objects/xx/ gives no size to the object of the same checksum
    ds_before=$(R=$ds lib_run 'download_size "$R" ds')
    mkdir "$ds/objects/$(ds_obj /c | cut -c1)"
    head -c 1 /dev/zero > "$ds/objects/$(ds_obj /c | cut -c1)/$(ds_obj /c | cut -c2-).filez"
    assert_eq "a decoy outside objects/xx/ is not taken for the object" "$ds_before" "$(R=$ds lib_run 'download_size "$R" ds')"
    rm -r "$ds/objects/$(ds_obj /c | cut -c1)"
    mv "$ds/objects/$(ds_obj /c | cut -c1-2)/$(ds_obj /c | cut -c3-).filez" "$ds.gone"
    if R=$ds lib_run 'download_size "$R" ds' > /dev/null 2>&1; then fail "the download size of a tree with a missing object is worked out"; fi
    rm -rf "$ds.bare"
    ostree --repo="$ds.bare" init --mode=bare-user
    ostree --repo="$ds.bare" commit -b ds --tree=dir="$ds.t" > /dev/null
    if R=$ds.bare lib_run 'download_size "$R" ds' > /dev/null 2>&1; then fail "the download size of a tree in a bare repository is worked out"; fi
    # the public key file
    cat "$KEYS/K.pub" "$KEYS/A.pub" > "$SIM/two.pub"
    assert_eq "fingerprint of one key" "$FPR_K" "$(lib_run "pubkey_fpr \"$KEYS/K.pub\"")"
    assert_eq "fingerprint of two keys" "" "$(lib_run "pubkey_fpr \"$SIM/two.pub\"")"
    assert_eq "fingerprint of a secret key file" "" "$(lib_run "pubkey_fpr \"$KEYS/K.sec\"")"
    assert_eq "fingerprint of nothing" "" "$(lib_run "pubkey_fpr /dev/null")"
}

# --check-head: the build jobs check the submodule out, the other jobs do not and say so
sc_check_head() {
    commit_release 1.6.0
    tag_release v1.6.0
    job_validate 1 v1.6.0 release
    assert_rc "validate" 0
    commit=$(kv "$LIVE/runs/1/validate.out" commit)
    x=$LIVE/runs/1/bare
    rm -rf "$x"
    git clone -q "$REMOTE" "$x"
    git -C "$x" checkout -q --detach "$commit"
    run "$LIVE/runs/1/ch1.log" in_dir "$x" sh build/release/validate.sh --check-head "$commit"
    assert_rc "check-head without the submodule" 2
    run "$LIVE/runs/1/ch2.log" in_dir "$x" sh build/release/validate.sh --check-head "$commit" --no-submodule
    assert_rc "check-head --no-submodule" 0
    run "$LIVE/runs/1/ch3.log" in_dir "$x" sh build/release/validate.sh --check-head "$(printf 'f%.0s' $(seq 40))" --no-submodule
    assert_rc "check-head --no-submodule on another commit" 2
    git -C "$x" submodule update -q --init
    run "$LIVE/runs/1/ch4.log" in_dir "$x" sh build/release/validate.sh --check-head "$commit"
    assert_rc "check-head with the submodule" 0
}

# The runtime branch and the sandbox permissions: the manifest, the allowlist, release.conf and the built metadata say the same
mut_manifest_runtime() { sed -i "s/^runtime-version: .*/runtime-version: '27.08'/" "$1/build/flatpak/$APP_ID.yml"; }
mut_image_tag() { sed -i 's/freedesktop-26.08@/freedesktop-27.08@/' "$1/build/release/release.conf"; }
mut_runtime_conf() { sed -i 's/^FLATPAK_RUNTIME=.*/FLATPAK_RUNTIME=27.08/' "$1/build/release/release.conf"; }
mut_runtime_bad() { sed -i 's/^FLATPAK_RUNTIME=.*/FLATPAK_RUNTIME=latest/' "$1/build/release/release.conf"; }
mut_runtime_empty() { sed -i 's/^FLATPAK_RUNTIME=.*/FLATPAK_RUNTIME=/' "$1/build/release/release.conf"; }
mut_runtime_twice() { sed -i "s/^runtime-version: .*/&\nruntime-version: '27.08'/" "$1/build/flatpak/$APP_ID.yml"; }
mut_manifest_add() { sed -i 's|^  - --share=network$|&\n  - --filesystem=home|' "$1/build/flatpak/$APP_ID.yml"; }
mut_manifest_drop() { sed -i '/^  - --share=network$/d' "$1/build/flatpak/$APP_ID.yml"; }
mut_manifest_flow() { printf 'finish-args: ["--filesystem=host"]\n' >> "$1/build/flatpak/$APP_ID.yml"; }
mut_manifest_quoted() { sed -i "s|^  - --share=network\$|  - '--share=network'|" "$1/build/flatpak/$APP_ID.yml"; }
mut_allowlist_add() { echo '--socket=ssh-auth' >> "$1/build/flatpak/permissions.txt"; }
mut_allowlist_junk() { echo 'allow everything' >> "$1/build/flatpak/permissions.txt"; }
mut_allowlist_twice() { echo '--share=network' >> "$1/build/flatpak/permissions.txt"; }
mut_manifest_comment() { sed -i 's|^  # The reason for each one.*|  # reworded|' "$1/build/flatpak/$APP_ID.yml"; }
mutated_fresh() {
    restore
    mutated "$@"
}
sc_runtime_pins() {
    mutated_fresh "manifest runtime" v1.6.0 mut_manifest_runtime
    assert_log "$LIVE/runs/1/validate.log" "runtime-version"
    mutated_fresh "image tag" v1.6.0 mut_image_tag
    assert_log "$LIVE/runs/1/validate.log" "freedesktop-26.08"
    mutated_fresh "runtime in release.conf" v1.6.0 mut_runtime_conf
    assert_log "$LIVE/runs/1/validate.log" "FLATPAK_RUNTIME"
    mutated_fresh "runtime that is no branch" v1.6.0 mut_runtime_bad
    assert_log "$LIVE/runs/1/validate.log" "not a runtime branch"
    mutated_fresh "empty runtime" v1.6.0 mut_runtime_empty
    assert_log "$LIVE/runs/1/validate.log" "FLATPAK_RUNTIME is empty"
    mutated_fresh "two runtime-version lines" v1.6.0 mut_runtime_twice
    assert_log "$LIVE/runs/1/validate.log" "runtime-version lines"
}
sc_permissions_manifest() {
    mutated_fresh "permission added to the manifest" v1.6.0 mut_manifest_add
    assert_log "$LIVE/runs/1/validate.log" "flatpak/permissions.txt"
    mutated_fresh "permission dropped from the manifest" v1.6.0 mut_manifest_drop
    mutated_fresh "permission added to the allowlist" v1.6.0 mut_allowlist_add
    mutated_fresh "second finish-args in flow style" v1.6.0 mut_manifest_flow
    mutated_fresh "quoted entry" v1.6.0 mut_manifest_quoted
    mutated_fresh "line that is no finish-arg in the allowlist" v1.6.0 mut_allowlist_junk
    assert_log "$LIVE/runs/1/validate.log" "not a finish-arg"
    mutated_fresh "entry twice in the allowlist" v1.6.0 mut_allowlist_twice
    assert_log "$LIVE/runs/1/validate.log" "twice"
    # a change of a comment is not a change of a permission
    mutated_fresh "comment of the manifest" v1.6.0 mut_manifest_comment 0
}
# the built app is checked against the allowlist, whatever the manifest says
built_permissions() { # NAME RUN: the pipeline up to verify with the fixture environment as it is
    pipeline "$2" v1.6.0 release push verify
    assert_eq "$1: failed job" verify "$PIPE_FAIL"
    assert_rc "$1: verify" 2
    assert_log "$LIVE/runs/$2/verify.log" "permissions of"
    [ ! -f "$LIVE/runs/$2/verified/release-manifest.txt" ] || fail "$1: a manifest was written"
}
sc_permissions_built() {
    commit_release 1.6.0
    tag_release v1.6.0
    FX_SOCKETS='fallback-x11;pulseaudio;ssh-auth;wayland;'
    export FX_SOCKETS
    built_permissions "extra socket" 1
    FX_SOCKETS='fallback-x11;pulseaudio;'
    built_permissions "missing socket" 2
    unset FX_SOCKETS
    FX_METADATA_EXTRA='[Session Bus Policy]\norg.freedesktop.Flatpak=talk'
    export FX_METADATA_EXTRA
    built_permissions "talk name" 3
    FX_METADATA_EXTRA='[Environment]\nLD_PRELOAD=/tmp/x.so'
    built_permissions "environment" 4
    FX_METADATA_EXTRA='[Context]\npersistent=.ssh;'
    built_permissions "persistent folder" 5
    FX_METADATA_EXTRA='[Build]\nbuilt-extensions=x;\n [Context]\nfilesystems=host;'
    built_permissions "indented header" 6
    unset FX_METADATA_EXTRA
    pipeline 7 v1.6.0 release push verify
    assert_eq "no change: failed job" "" "$PIPE_FAIL"
}
sc_build_flatpak_runtime() {
    # the container gets the runtime branch of release.conf, and the script refuses a manifest that names another
    w=$SIM/bf
    rm -rf "$w"
    git clone -q "$REMOTE" "$w"
    mkdir -p "$SIM/fakeeng"
    printf '#!/bin/sh\ncase $1 in info) echo true; exit 0 ;; run) echo "$*" > "$FAKE_LOG"; exit 0 ;; *) exit 1 ;; esac\n' > "$SIM/fakeeng/podman"
    chmod +x "$SIM/fakeeng/podman"
    FAKE_LOG=$SIM/engine.log
    export FAKE_LOG
    # shellcheck disable=SC2329
    bf() { in_dir "$w" env PATH="$SIM/fakeeng:$PATH" WORK="$SIM/bfwork" OUT="$SIM/bfout" BUNDLE=0 "$@"; }
    run "$SIM/bf.log" bf sh build/flatpak/build-flatpak.sh
    assert_log "$SIM/engine.log" "-e FLATPAK_RUNTIME=26.08"
    assert_log "$SIM/engine.log" 'org.freedesktop.Sdk//\$FLATPAK_RUNTIME'
    if grep -q '//26\.' "$SIM/engine.log"; then fail "the container script names a runtime branch"; fi
    mut_runtime_conf "$w"
    rm -f "$SIM/engine.log"
    run "$SIM/bf.log" bf sh build/flatpak/build-flatpak.sh
    assert_rc "release.conf at 27.08, the manifest and the image at 26.08" 2
    [ ! -e "$SIM/engine.log" ] || fail "the container ran with a runtime the manifest does not name"
    mut_manifest_runtime "$w"
    mut_image_tag "$w"
    run "$SIM/bf.log" bf sh build/flatpak/build-flatpak.sh
    assert_log "$SIM/engine.log" "-e FLATPAK_RUNTIME=27.08"
}
sc_pages_summary() {
    # the site serves the new release.txt but an older summary (or signature): the draft stays
    for f in summary summary.sig; do
        restore
        commit_release 1.6.0
        tag_release v1.6.0
        echo "$f" > "$LIVE/stale"
        pipeline 1 v1.6.0 release
        assert_eq "$f: failed job" publish "$PIPE_FAIL"
        assert_rc "$f: publish" 5
        assert_log "$LIVE/runs/1/publish.log" "does not serve the summary of v1.6.0"
        assert_eq "$f: still a draft" true "$(stub_field v1.6.0 draft)"
        rm "$LIVE/stale"
        rm -rf "$LIVE/site"
        mkdir -p "$LIVE/site"
        git -C "$LIVE/origin.git" archive refs/heads/gh-pages | tar -x -C "$LIVE/site"
        job_publish 1 release
        assert_rc "$f: rerun of publish once the site is right" 0
        assert_eq "$f: draft" false "$(stub_field v1.6.0 draft)"
    done
}

# ---- the CI gate: signing and publishing wait for the CI run of the tagged commit -------------------------------------

# ci_run ID STATUS CONCLUSION [SHA EVENT BRANCH PATH]: one run as the API shows it ("-": no conclusion yet)
ci_run() {
    c=null
    [ "$3" = - ] || c="\"$3\""
    printf '{"id":%s,"status":"%s","conclusion":%s,"head_sha":"%s","event":"%s","head_branch":"%s","path":"%s"}' "$1" "$2" "$c" "${4:-$CI_SHA}" "${5:-push}" "${6:-main}" "${7:-.github/workflows/ci.yml}"
}
# ci_answer N RUN...: the Nth answer of the stub to the list of runs (the stub serves them in order, the last one for ever)
ci_answer() {
    n=$1
    shift
    mkdir -p "$GH_STUB_DIR/ci"
    printf '{"total_count":%s,"workflow_runs":[%s]}' "$#" "$(printf '%s,' "$@" | sed 's/,$//')" > "$GH_STUB_DIR/ci/$n.json"
}
ci_init() {
    CI_SHA=$(git -C "$LIVE/work" rev-parse HEAD)
    rm -rf "$GH_STUB_DIR/ci"
}
# ci_gate WAIT: the gate for CI_SHA, from the checkout of the project; sets RC
ci_gate() { run "$SIM/ci-gate.log" in_dir "$LIVE/work" env CI_WAIT="$1" CI_POLL=1 sh build/release/ci-gate.sh --commit "$CI_SHA"; }
sc_ci_gate_result() {
    ci_init
    ci_gate 0
    assert_rc "no run yet, looked once" 2
    assert_log "$SIM/ci-gate.log" "no CI run"
    ci_answer 1 "$(ci_run 11 completed success)"
    ci_gate 0
    assert_rc "green" 0
    assert_log "$SIM/ci-gate.log" "succeeded"
    for c in failure cancelled skipped timed_out; do
        ci_answer 1 "$(ci_run 11 completed "$c")"
        ci_gate 0
        assert_rc "$c" 3
        assert_log "$SIM/ci-gate.log" "ended with $c"
    done
    ci_answer 1 "$(ci_run 11 completed -)"
    ci_gate 0
    assert_rc "completed with no conclusion" 3
    ci_answer 1 "$(ci_run 11 completed failure)" "$(ci_run 12 completed success)"
    ci_gate 0
    assert_rc "an older failure, a newer run that succeeded" 0
    ci_answer 1 "$(ci_run 11 completed success)" "$(ci_run 12 completed failure)"
    ci_gate 0
    assert_rc "an older success, a newer failure" 3
    ci_answer 1 "$(ci_run 11 completed success)" "$(ci_run 12 in_progress -)"
    ci_gate 0
    assert_rc "an older success, a newer run still going" 5
    run "$SIM/ci-gate.log" in_dir "$LIVE/work" sh build/release/ci-gate.sh --commit abc
    assert_rc "not a commit" 2
    run "$SIM/ci-gate.log" in_dir "$LIVE/work" sh build/release/ci-gate.sh
    assert_rc "no commit" 1
}
sc_ci_gate_waiting() {
    ci_init
    ci_answer 01
    ci_answer 02
    ci_answer 03 "$(ci_run 11 completed success)"
    ci_gate 10
    assert_rc "no run, no run, green" 0
    assert_log "$SIM/ci-gate.log" "waited 1s"
    ci_init
    ci_answer 01 "$(ci_run 11 queued -)"
    ci_answer 02 "$(ci_run 11 in_progress -)"
    ci_answer 03 "$(ci_run 11 completed success)"
    ci_gate 10
    assert_rc "queued, running, green" 0
    ci_init
    ci_answer 01 "$(ci_run 11 in_progress -)"
    ci_answer 02 "$(ci_run 11 completed failure)"
    ci_gate 10
    assert_rc "running, red" 3
    ci_init
    ci_answer 01
    ci_gate 2
    assert_rc "no run until the deadline" 2
    assert_log "$SIM/ci-gate.log" "after 2s"
    ci_init
    ci_answer 01 "$(ci_run 11 in_progress -)"
    ci_gate 2
    assert_rc "still running at the deadline" 5
    assert_log "$SIM/ci-gate.log" "still in_progress"
}
sc_ci_gate_malformed() {
    ci_init
    mkdir -p "$GH_STUB_DIR/ci"
    for body in '{}' '{"workflow_runs":5}' '{"workflow_runs":[5]}' '<html>rate limited</html>'; do
        printf '%s' "$body" > "$GH_STUB_DIR/ci/1.json"
        ci_gate 0
        assert_rc "answer $body" 5
    done
    ci_answer 1 "$(ci_run '"x1"' completed success)"
    ci_gate 0
    assert_rc "an id that is no number" 5
    assert_log "$SIM/ci-gate.log" "not readable"
    ci_answer 1 "$(ci_run 11 'in progress!' -)"
    ci_gate 0
    assert_rc "a status with other characters" 5
    ci_answer 1 "$(ci_run 11 completed 'success; rm')"
    ci_gate 0
    assert_rc "a conclusion with other characters" 5
}
sc_ci_gate_decoys() {
    ci_init
    other=$(printf 'e%.0s' $(seq 40))
    # green runs that are not the push of this commit to main in ci.yml
    d1=$(ci_run 21 completed success "$other")
    d2=$(ci_run 22 completed success "" pull_request)
    d3=$(ci_run 23 completed success "" push side)
    d4=$(ci_run 24 completed success "" push main .github/workflows/release.yml)
    d5=$(ci_run 25 completed success "" schedule main)
    d6=$(ci_run 26 completed success "" workflow_dispatch main)
    ci_answer 1 "$d1" "$d2" "$d3" "$d4" "$d5" "$d6"
    ci_gate 1
    assert_rc "only decoys" 2
    ci_answer 1 "$(ci_run 11 completed failure)" "$d1" "$d2" "$d3" "$d4" "$d5" "$d6"
    ci_gate 1
    assert_rc "the real run failed, newer decoys are green" 3
    ci_answer 1 "$(ci_run 11 in_progress -)" "$d1" "$d2" "$d3" "$d4" "$d5" "$d6"
    ci_gate 1
    assert_rc "the real run is going, newer decoys are green" 5
    ci_answer 1 "$(ci_run 11 completed success)" "$d1" "$d2"
    ci_gate 1
    assert_rc "the real run is green among decoys" 0
}
# ---- the attestations: publish makes a release public only for files that the attest job signed ------------------------------

# attest_files RUN: runs `verify.sh files` on the artifacts of a run, with the hashes the jobs pinned; sets RC, output in $d/af
attest_files() {
    d=$LIVE/runs/$1
    stage_in "$1" "$d/in-af"
    rm -rf "$d/af"
    : > "$d/af.gho"
    run "$d/af.log" in_dir "$d/build" env MANIFEST_SHA256="${AF_MANIFEST:-$(kv "$d/verify.gho" manifest_sha256)}" SIGNED_SHA256="${AF_SIGNED:-$(kv "$d/finish.gho" signed_sha256)}" GITHUB_OUTPUT="$d/af.gho" \
        sh build/release/verify.sh files --tag "$(kv "$d/validate.out" tag)" --commit "$(kv "$d/validate.out" commit)" --in "$d/in-af" --out "$d/af"
}

sc_attest_publish() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release
    assert_rc "pipeline" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    commit=$(kv "$d/validate.out" commit)
    assert_eq "files that the attest job copied and signed" 4 "$(find "$d/attest" -type f | wc -l)"
    assert_eq "attest_count" 4 "$(kv "$d/attest.gho" attest_count)"
    assert_eq "attestations of this run (the tag commit, the tag)" 4 "$(grep -c " $commit refs/tags/v1.6.0\$" "$GH_STUB_DIR/attestations")"
    # the call: every file, this repository, release.yml, the commit and ref of the run
    for f in PaletoModkit-x86_64.tar.gz PaletoModkit-x86_64.AppImage PaletoModkit-x86_64.AppImage.zsync PaletoModkit-x86_64.flatpak; do
        grep -q "^attestation verify .*/$f --repo $GH_REPO --cert-identity https://github.com/$GH_REPO/.github/workflows/release.yml@refs/tags/v1.6.0 --source-digest $commit --source-ref refs/tags/v1.6.0\$" "$GH_STUB_DIR/log" ||
            fail "no verification of $f with the expected flags"
    done
    grep -q "SHA256SUMS --repo" "$GH_STUB_DIR/log" && fail "SHA256SUMS was verified, it is not attested"
    # the files of the attest job are the ones that are published
    for f in "$d"/attest/*; do
        cmp -s "$f" "$GH_STUB_DIR/rel/$(stub_rel v1.6.0)/assets/$(basename "$f")" || fail "$(basename "$f") published is not the attested file"
    done
    return 0
}

# a manual run builds the tag from main: the attestation is for main's head, which is not the tagged commit
sc_attest_dispatch() {
    commit_release 1.6.0
    tag_release v1.6.0
    commit_release 1.6.1
    pipeline 1 v1.6.0 release workflow_dispatch
    assert_rc "pipeline" 0
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    [ "$(cat "$d/gh-sha")" != "$(kv "$d/validate.out" commit)" ] || fail "the run is not on a newer commit than the tag"
    assert_eq "attestations of this run (main's head, main)" 4 "$(grep -c " $(cat "$d/gh-sha") refs/heads/main\$" "$GH_STUB_DIR/attestations")"
    assert_eq "published" false "$(stub_field v1.6.0 draft)"
}

sc_attest_missing() {
    commit_release 1.6.0
    tag_release v1.6.0
    before=$(git -C "$LIVE/origin.git" rev-parse gh-pages)
    # no attestation, one file without, one signed for another ref: publish stops with the draft in place and gh-pages untouched
    for how in none zsync ref; do
        case $how in
            none) ATTEST_NONE=1 ATTEST_DROP="" ATTEST_REF="" ;;
            zsync) ATTEST_NONE="" ATTEST_DROP=PaletoModkit-x86_64.AppImage.zsync ATTEST_REF="" ;;
            ref) ATTEST_NONE="" ATTEST_DROP="" ATTEST_REF=refs/heads/other ;;
        esac
        : > "$LIVE/stub/attestations"
        pipeline 1 v1.6.0 release
        ATTEST_NONE="" ATTEST_DROP="" ATTEST_REF=""
        assert_eq "$how: failed job" publish "$PIPE_FAIL"
        assert_rc "$how: publish" 4
        assert_log "$LIVE/runs/1/publish.log" "no valid build attestation"
        assert_eq "$how: still a draft" true "$(stub_field v1.6.0 draft)"
        assert_eq "$how: gh-pages untouched" "$before" "$(git -C "$LIVE/origin.git" rev-parse gh-pages)"
        [ -n "$(stub_rel v1.6.0)" ] || fail "$how: the draft is gone"
        [ "$how" != zsync ] || assert_log "$LIVE/runs/1/publish.log" "AppImage.zsync has no valid"
    done
    # the attest job run again, then publish again
    : > "$LIVE/stub/attestations"
    job_attest 1
    assert_rc "attest again" 0
    job_publish 1 release
    assert_rc "publish again" 0
    assert_eq "published" false "$(stub_field v1.6.0 draft)"
    assert_eq "gh-pages tag" v1.6.0 "$(kv "$LIVE/site/release.txt" tag)"
}

sc_attest_files() {
    commit_release 1.6.0
    tag_release v1.6.0
    pipeline 1 v1.6.0 release push sign
    assert_eq "failed job" "" "$PIPE_FAIL"
    d=$LIVE/runs/1
    attest_files 1
    assert_rc "files" 0
    assert_eq "attest_count" 4 "$(kv "$d/af.gho" attest_count)"
    # a file other than the verified build, a record other than the pinned one, no pin at all
    cp "$d/signed/PaletoModkit-x86_64.flatpak" "$d/bundle.keep"
    echo tampered >> "$d/signed/PaletoModkit-x86_64.flatpak"
    attest_files 1
    assert_rc "a changed bundle" 2
    assert_log "$d/af.log" "recorded hash"
    [ ! -d "$d/af" ] || fail "files of a changed bundle were copied"
    cp "$d/linux/PaletoModkit-x86_64.tar.gz" "$d/tar.keep"
    echo tampered >> "$d/linux/PaletoModkit-x86_64.tar.gz"
    attest_files 1
    assert_rc "a changed tarball" 2
    cp "$d/tar.keep" "$d/linux/PaletoModkit-x86_64.tar.gz"
    cp "$d/bundle.keep" "$d/signed/PaletoModkit-x86_64.flatpak"
    AF_SIGNED=$(printf 'a%.0s' $(seq 64)) attest_files 1
    assert_rc "a signed record that is not the pinned one" 2
    assert_log "$d/af.log" "pinned"
    # the signing job skipped the tag: nothing to attest, and the job output says so
    cp "$d/signed/flatpak-signed.txt" "$d/signed.keep"
    sed -i 's/^skip=.*/skip=1/' "$d/signed/flatpak-signed.txt"
    grep -q '^skip=1$' "$d/signed/flatpak-signed.txt" || echo "skip=1" >> "$d/signed/flatpak-signed.txt"
    AF_SIGNED=$(sha256sum "$d/signed/flatpak-signed.txt" | cut -d' ' -f1) attest_files 1
    assert_rc "a skipped tag" 0
    assert_eq "attest_count of a skipped tag" 0 "$(kv "$d/af.gho" attest_count)"
    [ -d "$d/af" ] && [ -z "$(ls -A "$d/af")" ] || fail "a skipped tag has no empty folder of files to attest"
}

# ---- the world, once ----------------------------------------------------------------------------------------------

make_template() {
    FPR_K=$(fx_key "$KEYS" K)
    fx_key "$KEYS" A > /dev/null
    # keep the test keys out of the real keyring: nothing is imported anywhere but the sign script's own folder
    printf 'fake appimagetool\n' > "$SIM/tools/appimagetool"
    printf 'fake runtime\n' > "$SIM/tools/runtime"
    # a CodeWalker stand-in
    git init -q "$SIM/cw-work"
    echo "codewalker" > "$SIM/cw-work/README"
    git -C "$SIM/cw-work" add README
    git -C "$SIM/cw-work" commit -q -m "CodeWalker"
    git clone -q --bare "$SIM/cw-work" "$CW"
    rm -rf "$LIVE"
    mkdir -p "$LIVE/stub"
    git init -q --bare "$LIVE/origin.git"
    git -C "$LIVE/origin.git" config uploadpack.allowFilter true
    git -C "$LIVE/origin.git" config uploadpack.allowAnySHA1InWant true
    install_hooks
    w=$LIVE/work
    mkdir -p "$w"
    fx_project "$w" 1.5.1 "file://$CW" "$BUILD"
    write_conf "$w/build/release/release.conf"
    git -C "$w" init -q
    git -C "$w" submodule add -q "file://$CW" third_party/codewalker
    git -C "$w" add -A
    git -C "$w" commit -q -m "Release 1.5.1"
    git -C "$w" remote add origin "$REMOTE"
    git -C "$w" push -q origin main
    git -C "$w" tag -a v1.5.1 -m v1.5.1
    git -C "$w" push -q origin v1.5.1
    git -C "$w" fetch -q origin
    BOOTSTRAP=true
    pipeline 0 v1.5.1 release
    if [ "$RC" != 0 ] || [ -n "$PIPE_FAIL" ]; then
        echo "the baseline release failed in $PIPE_FAIL (exit $RC):" >&2
        tail -n 20 "$RUNLOG" >&2
        KEEP=1
        exit 1
    fi
    BOOTSTRAP=false
    rm -rf "$LIVE/runs"
    cp -a "$LIVE" "$TPL"
}

restore() {
    rm -rf "$LIVE" "$SIM/rt"
    mkdir -p "$SIM/rt"
    cp -a "$TPL" "$LIVE"
}

SCENARIOS="valid_stable invalid_tag mismatch_cargo mismatch_lock mismatch_metainfo mismatch_date mismatch_submodule mismatch_extra_submodule mismatch_rc_type mismatch_stable_dev
empty_pin identity_change prerelease main_moved tag_not_on_main build_failure converter_failure missing_zsync zsync_length flipped_appimage tool_pin build_flatpak_script sim_guard
gpg_missing gpg_wrong_key gpg_corrupt tampered_signed interrupted_upload listing_lag interrupted_edit interrupted_push pages_wait rerun_same_tag same_tag_new_content downgrade concurrent
gh_pages_missing another_writer tag_moved legacy_record publish_flatpak sign_fresh_and_verify
pages_second_key pages_other_key pages_record_unreadable pages_symlink pages_budget sign_secret_env gpg_two_keys lib_checks check_head pages_key_bytes sign_prepared_checks
pages_hostile_config sign_hostile_prepared other_compression sign_hostile_result signed_deltas sign_pins check_split check_compromised forged_skip replay_pages
runtime_pins permissions_manifest permissions_built build_flatpak_runtime pages_summary ci_gate_result ci_gate_waiting ci_gate_malformed ci_gate_decoys attest_publish attest_dispatch attest_missing attest_files"
if [ "${1:-}" = -l ]; then echo "$SCENARIOS" | tr '\n' ' '; echo; exit 0; fi

FAILFILE=$SIM/fails
make_template
LIST=${*:-$SCENARIOS}
FAILED=0
PASSED=0
for s in $LIST; do
    s=$(printf '%s' "$s" | tr '-' '_')
    restore
    : > "$FAILFILE"
    rc=0
    ( set -eu; "sc_$s" ) > "$SIM/scenario.log" 2>&1 || rc=$?
    if [ "$rc" != 0 ] || [ -s "$FAILFILE" ]; then
        echo "FAIL $s: $( [ "$rc" = 0 ] || echo "aborted with $rc;") $(tr '\n' ';' < "$FAILFILE")"
        if [ "${VERBOSE:-}" = 1 ]; then
            tail -n 15 "$SIM/scenario.log" | sed 's/^/    | /'
            for l in "$LIVE"/runs/*/*.log; do [ -s "$l" ] && { echo "    == $l"; tail -n 6 "$l" | sed 's/^/    | /'; }; done
        fi
        FAILED=$((FAILED + 1))
    else
        echo "PASS $s"
        PASSED=$((PASSED + 1))
    fi
done
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" = 0 ]
