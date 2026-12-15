#!/bin/sh
# Checks, on the real files of the tree, what validate.sh also checks at tag time: the runtime branch of release.conf,
# the manifest and the build image is one, the finish-args of the manifest are the allowlist build/flatpak/permissions.txt, and
# signing and publishing in release.yml need the green CI gate, publish needs the attest job, and attest can write nothing but
# attestations and holds no environment or secret, and rust-toolchain.toml pins a full Rust version (build-flatpak.sh compares
# it with the rustc of the Flatpak's extension). Then the same checks on altered copies, which must fail.
# Needs no flatpak and no ostree; no network.
#   sh build/release/pins-test.sh
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
BUILD=$(cd "$HERE/.." && pwd)
WF=$BUILD/../.github/workflows/release.yml
ID=io.github.the_beper.PaletoModkit
T=$(mktemp -d "${TMPDIR:-/tmp}/release-pins-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
fail=0

# lib CONF FUNCTION ARG...: a function of lib.sh, run by itself (it exits the shell it runs in when it refuses)
lib() {
    conf=$1
    fn=$2
    shift 2
    RELEASE_CONF=$conf sh -c "BUILD=\"$BUILD\"; . \"\$0\"; $fn \"\$@\"" "$BUILD/release/lib.sh" "$@"
}
# expect_ok NAME CMD...; expect_fail NAME CMD...
expect_ok() {
    n=$1
    shift
    if "$@" > "$T/out" 2>&1; then echo "ok   $n"; else echo "FAIL $n"; sed 's/^/     /' "$T/out"; fail=1; fi
}
expect_fail() {
    n=$1
    shift
    if "$@" > "$T/out" 2>&1; then echo "FAIL $n: accepted"; fail=1; else echo "ok   $n"; fi
}
same_permissions() { # CONF MANIFEST ALLOWLIST
    [ "$(lib "$1" manifest_permissions "$2")" = "$(lib "$1" allowed_permissions "$3")" ]
}

mkdir "$T/m" "$T/a"

expect_ok "runtime of the manifest, release.conf and the image" lib "$BUILD/release/release.conf" check_runtime_pins "$BUILD/flatpak/$ID.yml"
expect_ok "finish-args are the allowlist" same_permissions "$BUILD/release/release.conf" "$BUILD/flatpak/$ID.yml" "$BUILD/flatpak/permissions.txt"

sed "s/^runtime-version: .*/runtime-version: '27.08'/" "$BUILD/flatpak/$ID.yml" > "$T/m/runtime.yml"
expect_fail "manifest at another runtime" lib "$BUILD/release/release.conf" check_runtime_pins "$T/m/runtime.yml"
sed 's/^FLATPAK_RUNTIME=.*/FLATPAK_RUNTIME=27.08/' "$BUILD/release/release.conf" > "$T/m/conf27.conf"
expect_fail "release.conf at another runtime" lib "$T/m/conf27.conf" check_runtime_pins "$BUILD/flatpak/$ID.yml"
sed 's/freedesktop-[0-9.]*@/freedesktop-27.08@/' "$BUILD/release/release.conf" > "$T/m/image.conf"
expect_fail "image of another runtime" lib "$T/m/image.conf" check_runtime_pins "$BUILD/flatpak/$ID.yml"
sed 's/^FLATPAK_RUNTIME=.*/FLATPAK_RUNTIME=/' "$BUILD/release/release.conf" > "$T/m/empty.conf"
expect_fail "empty runtime" lib "$T/m/empty.conf" check_runtime_pins "$BUILD/flatpak/$ID.yml"
expect_fail "lib.sh sourced without BUILD" env -u BUILD sh -c '. "$0"' "$BUILD/release/lib.sh"

sed 's|^  - --share=network$|&\n  - --filesystem=home|' "$BUILD/flatpak/$ID.yml" > "$T/m/add.yml"
expect_fail "permission added to the manifest" same_permissions "$BUILD/release/release.conf" "$T/m/add.yml" "$BUILD/flatpak/permissions.txt"
sed '/^  - --share=network$/d' "$BUILD/flatpak/$ID.yml" > "$T/m/drop.yml"
expect_fail "permission dropped from the manifest" same_permissions "$BUILD/release/release.conf" "$T/m/drop.yml" "$BUILD/flatpak/permissions.txt"
{ cat "$BUILD/flatpak/$ID.yml"; echo 'finish-args: ["--filesystem=host"]'; } > "$T/m/flow.yml"
expect_fail "second finish-args in flow style" same_permissions "$BUILD/release/release.conf" "$T/m/flow.yml" "$BUILD/flatpak/permissions.txt"
{ cat "$BUILD/flatpak/$ID.yml"; printf '"finish-args":\n  - --filesystem=host\n'; } > "$T/m/quoted.yml"
expect_fail "second finish-args under a quoted key" same_permissions "$BUILD/release/release.conf" "$T/m/quoted.yml" "$BUILD/flatpak/permissions.txt"
{ cat "$BUILD/flatpak/permissions.txt"; echo '--socket=ssh-auth'; } > "$T/a/add.txt"
expect_fail "permission added to the allowlist" same_permissions "$BUILD/release/release.conf" "$BUILD/flatpak/$ID.yml" "$T/a/add.txt"
sed 's|^  # The reason.*|  # reworded|' "$BUILD/flatpak/$ID.yml" > "$T/m/comment.yml"
expect_ok "comment of the manifest changed" same_permissions "$BUILD/release/release.conf" "$T/m/comment.yml" "$BUILD/flatpak/permissions.txt"

# The channel as rustc --version prints it, so that build-flatpak.sh can compare the two
rust_pinned() { grep -Eqx 'channel = "(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"' "$1"; }
expect_ok "rust-toolchain.toml pins a full Rust version" rust_pinned "$BUILD/../rust-toolchain.toml"
sed 's/^channel = .*/channel = "1.99"/' "$BUILD/../rust-toolchain.toml" > "$T/m/minor.toml"
expect_fail "rust-toolchain.toml at a minor version" rust_pinned "$T/m/minor.toml"
sed 's/^channel = .*/channel = "stable"/' "$BUILD/../rust-toolchain.toml" > "$T/m/stable.toml"
expect_fail "rust-toolchain.toml on stable" rust_pinned "$T/m/stable.toml"

# ci-gate: sign-flatpak and publish need it and run only when it succeeded
gate_wired() { # JOB WORKFLOW
    needs=$(awk -v j="  $1:" '$0 == j { on = 1; next } on && /^  [a-z]/ { on = 0 } on && /^    needs:/ { print; exit }' "$2")
    cond=$(awk -v j="  $1:" '$0 == j { on = 1; next } on && /^  [a-z]/ { on = 0 } on && /^    if:/ { print; exit }' "$2")
    case $needs in *ci-gate*) ;; *) return 1 ;; esac
    case $cond in *"needs.ci-gate.result == 'success'"*) ;; *) return 1 ;; esac
}
for j in sign-flatpak publish; do
    gate_ok() { gate_wired "$j" "$1"; }
    expect_ok "$j needs the CI gate" gate_ok "$WF"
    sed "/^  $j:/,/^  [a-z]/s/ci-gate//" "$WF" > "$T/m/wf-$j.yml"
    expect_fail "$j without the CI gate" gate_ok "$T/m/wf-$j.yml"
done
gate_job() { awk '$0 == "  ci-gate:" { on = 1; next } on && /^  [a-z]/ { exit } on' "$1" | grep -q 'run: build/release/ci-gate.sh --commit "$COMMIT"'; }
expect_ok "the ci-gate job runs ci-gate.sh" gate_job "$WF"
sed '/^  ci-gate:/,/^  [a-z]/s|run: build/release/ci-gate.sh|run: "true"|' "$WF" > "$T/m/wf-gate.yml"
expect_fail "a ci-gate job that checks nothing" gate_job "$T/m/wf-gate.yml"

# attest: publish needs it and runs only when it succeeded (or was not run: publish-flatpak); the job may write attestations and
# nothing else, and has no environment and no secret
job_field() { # JOB FIELD FILE: the first line "    FIELD:" of the job
    awk -v j="  $1:" -v f="    $2:" '$0 == j { on = 1; next } on && /^  [a-z]/ { on = 0 } on && index($0, f) == 1 { print; exit }' "$3"
}
attest_publish_wired() { # FILE
    case $(job_field publish needs "$1") in *attest*) ;; *) return 1 ;; esac
    case $(job_field publish if "$1") in *"needs.attest.result == 'success'"*) ;; *) return 1 ;; esac
}
attest_job_safe() { # FILE
    block=$(awk '$0 == "  attest:" { on = 1; next } on && /^  [a-z]/ { on = 0 } on { print }' "$1")
    [ -n "$block" ] || return 1
    [ "$(printf '%s\n' "$block" | sed -n 's/^      \([a-z-]*\): write.*/\1/p' | LC_ALL=C sort | tr '\n' ' ')" = "attestations id-token " ] || return 1
    if printf '%s\n' "$block" | grep -Eq 'environment:|secrets\.|write-all'; then return 1; fi
}
expect_ok "publish needs the attest job" attest_publish_wired "$WF"
expect_ok "the attest job writes attestations only" attest_job_safe "$WF"
sed '/^  publish:/,/^  [a-z]/s/ attest,//' "$WF" > "$T/m/wf-noattest.yml"
expect_fail "publish without the attest job" attest_publish_wired "$T/m/wf-noattest.yml"
sed '/^  attest:/,/^  publish:/s/^      contents: read.*/      contents: write/' "$WF" > "$T/m/wf-attest-write.yml"
expect_fail "attest with write access to the repository" attest_job_safe "$T/m/wf-attest-write.yml"
sed '/^  attest:/,/^  publish:/s/^    timeout-minutes: 10$/&\n    environment: flatpak-signing/' "$WF" > "$T/m/wf-attest-env.yml"
expect_fail "attest with an environment" attest_job_safe "$T/m/wf-attest-env.yml"
sed '/^  attest:/,/^  publish:/s/^    permissions:$/    permissions: write-all\n    x-was-permissions:/' "$WF" > "$T/m/wf-attest-all.yml"
expect_fail "attest with write-all" attest_job_safe "$T/m/wf-attest-all.yml"

exit "$fail"
