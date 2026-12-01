#!/bin/sh
# Starts what an install tree holds, before it is packed: paleto --version, the converter without arguments (the
# .NET runtime it bundles must start), and ldd on the GUI binary, which is not started. DIR is the tree of the
# tarball, AppDir/usr or the Flatpak's /app: bin/ and lib/paleto-modkit/cwconv/ have the same places in all three.
# The AppImage's libraries are in DIR/lib: set LD_LIBRARY_PATH=DIR/lib, as AppRun does. ldd sees only the linked
# libraries, not those loaded with dlopen (libxkbcommon-x11 and the GPU and sound libraries).
# Exit codes: 0 ok, 1 usage, 2 a check failed. Nothing is read from stdin, so build-flatpak.sh can pipe it to sh -s
# inside the Flatpak sandbox, which does not see the source tree.
#   build/smoke-test.sh DIR VERSION
set -eu

[ $# -eq 2 ] || { echo "usage: smoke-test.sh DIR VERSION" >&2; exit 1; }
DIR=$1
VERSION=$2
CWCONV=$DIR/lib/paleto-modkit/cwconv/paleto-cwconv
USAGE="usage: paleto-cwconv IN OUT [IN OUT ...]"
# timeout: a hung program would otherwise hold the build until the job limit (exit 124 is a failure like any other).
fail=0
bad() {
    echo "smoke-test: FAIL $*" >&2
    fail=1
}

if [ -x "$DIR/bin/paleto" ]; then
    rc=0
    out=$(timeout 60 "$DIR/bin/paleto" --version 2>&1 < /dev/null) || rc=$?
    # clap prints "<name> <version>"
    case $rc:$out in
        0:*" $VERSION") echo "ok   paleto --version: $out" ;;
        *) bad "$DIR/bin/paleto --version gave exit $rc and \"$out\", wanted a line ending in \"$VERSION\"" ;;
    esac
else
    bad "$DIR/bin/paleto is missing or not executable"
fi

if [ -x "$CWCONV" ]; then
    rc=0
    err=$(timeout 60 "$CWCONV" 2>&1 > /dev/null < /dev/null) || rc=$?
    case $rc:$err in
        2:*"$USAGE"*) echo "ok   paleto-cwconv without arguments: exit 2 and its usage" ;;
        *) bad "$CWCONV without arguments gave exit $rc and \"$err\", wanted exit 2 and \"$USAGE\"" ;;
    esac
else
    bad "$CWCONV is missing or not executable"
fi

if [ -x "$DIR/bin/paleto-modkit" ]; then
    rc=0
    out=$(timeout 60 ldd "$DIR/bin/paleto-modkit" 2>&1 < /dev/null) || rc=$?
    case $rc:$out in
        *"not found"*) bad "ldd $DIR/bin/paleto-modkit has libraries that are not found:$(printf '\n%s' "$out" | grep 'not found')" ;;
        0:*) echo "ok   paleto-modkit: no missing library" ;;
        *) bad "ldd $DIR/bin/paleto-modkit exited $rc: $out" ;;
    esac
else
    bad "$DIR/bin/paleto-modkit is missing or not executable"
fi

[ "$fail" = 0 ] || exit 2
