#!/bin/sh
# Checks build/smoke-test.sh on install trees of fake programs (shell scripts for paleto, paleto-cwconv and
# paleto-modkit, and a fake ldd first on PATH): a good tree passes; a wrong version, a converter that does not
# exit 2 or lacks its usage, a missing library and a missing program each fail. No network, no build.
#   sh build/tests/smoke-test-test.sh
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
SMOKE=$HERE/../smoke-test.sh

T=$(mktemp -d "${TMPDIR:-/tmp}/smoke-test-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
fail=0

mkdir "$T/bin"
cat > "$T/bin/ldd" <<'STUB'
#!/bin/sh
echo "	libc.so.6 => /lib64/libc.so.6 (0x0)"
[ -z "${FAKE_MISSING:-}" ] || echo "	$FAKE_MISSING => not found"
STUB
chmod +x "$T/bin/ldd"
PATH=$T/bin:$PATH

# tree DIR PALETO_OUTPUT CWCONV_EXIT CWCONV_STDERR: a tree like the tarball's, the Flatpak's /app and AppDir/usr
tree() {
    mkdir -p "$1/bin" "$1/lib/paleto-modkit/cwconv"
    printf '#!/bin/sh\necho "%s"\n' "$2" > "$1/bin/paleto"
    printf '#!/bin/sh\necho "%s" >&2\nexit %s\n' "$4" "$3" > "$1/lib/paleto-modkit/cwconv/paleto-cwconv"
    printf '#!/bin/sh\n' > "$1/bin/paleto-modkit"
    chmod +x "$1/bin/paleto" "$1/bin/paleto-modkit" "$1/lib/paleto-modkit/cwconv/paleto-cwconv"
}

# expect CODE NAME DIR VERSION: the script exits with CODE and, when it fails, says which check
expect() {
    want=$1 name=$2
    shift 2
    got=0
    "$SMOKE" "$@" > "$T/out" 2>&1 || got=$?
    if [ "$got" = "$want" ]; then
        echo "ok   $name"
    else
        echo "FAIL $name: exit $got, wanted $want"
        sed 's/^/     /' "$T/out"
        fail=1
    fi
}
says() {
    if grep -q -- "$2" "$T/out"; then echo "ok   $1"; else echo "FAIL $1: no \"$2\" in the output"; sed 's/^/     /' "$T/out"; fail=1; fi
}

USAGE='usage: paleto-cwconv IN OUT [IN OUT ...]'
tree "$T/good" 'paleto-cli 1.2.3' 2 "$USAGE"
expect 0 "good tree" "$T/good" 1.2.3
if sh -s "$T/good" 1.2.3 < "$SMOKE" > /dev/null 2>&1; then echo "ok   piped to sh -s"; else echo "FAIL piped to sh -s"; fail=1; fi

expect 2 "other version" "$T/good" 1.2.4
says "names the version check" "paleto --version"
expect 2 "version that is only a suffix" "$T/good" 3
tree "$T/rc" 'paleto-cli 1.2.3-rc.1' 2 "$USAGE"
expect 2 "release candidate against the release" "$T/rc" 1.2.3
expect 0 "release candidate" "$T/rc" 1.2.3-rc.1

tree "$T/zero" 'paleto-cli 1.2.3' 0 "$USAGE"
expect 2 "converter exits 0" "$T/zero" 1.2.3
says "names the converter" "paleto-cwconv"
tree "$T/crash" 'paleto-cli 1.2.3' 134 'Failed to load the .NET runtime'
expect 2 "converter crashes" "$T/crash" 1.2.3
tree "$T/nousage" 'paleto-cli 1.2.3' 2 'something else'
expect 2 "converter exits 2 without its usage" "$T/nousage" 1.2.3

FAKE_MISSING='libxkbcommon-x11.so.0'
export FAKE_MISSING
expect 2 "library not found" "$T/good" 1.2.3
says "names the library" "libxkbcommon-x11.so.0 => not found"
unset FAKE_MISSING

tree "$T/noconv" 'paleto-cli 1.2.3' 2 "$USAGE"
rm "$T/noconv/lib/paleto-modkit/cwconv/paleto-cwconv"
expect 2 "converter missing" "$T/noconv" 1.2.3
tree "$T/nogui" 'paleto-cli 1.2.3' 2 "$USAGE"
rm "$T/nogui/bin/paleto-modkit"
expect 2 "GUI binary missing" "$T/nogui" 1.2.3
expect 2 "empty folder" "$T/empty" 1.2.3
expect 1 "no arguments"
expect 1 "one argument" "$T/good"

exit "$fail"
