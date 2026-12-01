#!/bin/sh
# Decides which CI jobs have work to do. Reads the changed file names, one per line, on stdin and writes "rust=<bool>" and "release=<bool>" to $GITHUB_OUTPUT (stdout when it is not set).
#   git diff --name-only "$BASE" HEAD | sh build/ci/changes.sh
# rust: clippy, the tests and the MSRV build. release: the release scripts and their tests, the desktop file checks and the workflow lint.
# Documentation and repository files set neither, build and release scripts only `release`, anything else both. An empty list sets both: when in doubt, run everything.
set -eu

out=${GITHUB_OUTPUT:-/dev/stdout}
rust=false
release=false
seen=false

while IFS= read -r f || [ -n "$f" ]; do
    [ -n "$f" ] || continue
    seen=true
    case $f in
        *.md | docs/* | screenshots/* | LICENSE | .gitignore | .editorconfig | .github/ISSUE_TEMPLATE/* | .github/CODEOWNERS) ;;
        build/*.sh | build/*.py | build/release/Containerfile | build/release/testdata/* | build/release/release.conf | build/flatpak/permissions.txt | build/flatpak/io.github.the_beper.PaletoModkit.yml | .github/workflows/release.yml | .github/dependabot.yml | tools/* | third_party/*) release=true ;;
        *)
            rust=true
            release=true
            ;;
    esac
done
if [ "$seen" != true ]; then
    rust=true
    release=true
fi

echo "rust=$rust" >>"$out"
echo "release=$release" >>"$out"
