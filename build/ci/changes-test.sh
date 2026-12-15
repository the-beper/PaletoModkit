#!/bin/sh
# Checks build/ci/changes.sh: which changes make which CI jobs run. No network, no git.
#   sh build/ci/changes-test.sh
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
fail=0

# expect <rust> <release> <file>... : the verdict for a change of exactly these files ("-" for none); the verdict goes to stdout even inside GitHub Actions, which sets GITHUB_OUTPUT for every step
expect() {
    want_rust=$1
    want_release=$2
    shift 2
    got=$(for f in "$@"; do [ "$f" = - ] || printf '%s\n' "$f"; done | GITHUB_OUTPUT=/dev/stdout sh "$HERE/changes.sh")
    want=$(printf 'rust=%s\nrelease=%s' "$want_rust" "$want_release")
    if [ "$got" = "$want" ]; then
        echo "ok   rust=$want_rust release=$want_release: $*"
    else
        echo "FAIL rust=$want_rust release=$want_release: $* (got $(echo "$got" | tr '\n' ' '))"
        fail=1
    fi
}

# documentation and repository files
expect false false README.md
expect false false docs/user-guide.md docs/images/a.png screenshots/main.png LICENSE .gitignore
expect false false crates/gui/NOTES.md
expect false false .editorconfig .github/CODEOWNERS .github/pull_request_template.md
expect false false .github/ISSUE_TEMPLATE/bug_report.yml .github/ISSUE_TEMPLATE/config.yml

# build and release scripts, the release workflow, tools and the submodule
expect false true build/check.sh
expect false true build/flatpak/build-bg.sh
expect false true build/flatpak/sign-repo.sh
expect false true build/ci/changes.sh build/ci/docs-links-test.py
expect false true build/release/lib.sh
expect false true build/release/Containerfile
expect false true build/release/testdata/lib-fixture.sh
expect false true build/release/release-notes.py
expect false true build/release/simulate.sh build/release/testdata/fake-gh
expect false true build/release/release.conf
expect false true build/flatpak/permissions.txt
expect false true build/flatpak/io.github.the_beper.PaletoModkit.yml
expect false true .github/workflows/release.yml
expect false true .github/dependabot.yml
expect false true tools/cwconv/Program.cs
expect false true third_party/codewalker

# everything else, including what the Rust code includes at compile time
expect true true crates/core/src/lib.rs
expect true true Cargo.toml
expect true true Cargo.lock
expect true true rust-toolchain.toml
expect true true deny.toml
expect true true .gitattributes
expect true true .github/workflows/ci.yml
expect true true data/io.github.the_beper.PaletoModkit.desktop
expect true true data/io.github.the_beper.PaletoModkit.metainfo.xml
expect true true data/io.github.the_beper.PaletoModkit.mime.xml
expect true true data/icons/hicolor/256x256/apps/io.github.the_beper.PaletoModkit.png
expect true true some/unknown/path

# mixed changes: the strongest verdict wins
expect true true README.md crates/core/src/lib.rs
expect true true crates/core/src/lib.rs build/release/lib.sh
expect false true README.md build/release/lib.sh
expect false true .editorconfig .github/CODEOWNERS build/release/release.conf

# an empty list runs everything
expect true true -

# every file outside crates/ that the Rust code includes at compile time runs the Rust jobs
cd "$HERE/../.."
grep -rnoE 'include_(str|bytes)!\("[^"]+"' crates | while IFS=: read -r src _ inc; do
    path=$(dirname "$src")/${inc#*\"}
    path=$(realpath -m --relative-to=. "${path%\"}")
    case $path in crates/*) continue ;; esac
    expect true true "$path"
done | grep -v '^ok' && fail=1

exit "$fail"
