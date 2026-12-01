#!/bin/sh
# Checks build/dev-run.sh with a stub in place of the GUI (PALETO_DEV_APP), run inside the same bubblewrap sandbox, on a fake game folder made here: writes to the game's original files and to the real data and home folders fail with EROFS, writes to the sandbox's mods folder work, the environment points into the sandbox, the exit code of the app is the script's, and the sandbox is gone afterwards, also after SIGTERM. Stale sandboxes of dead runs are pruned. No build, no desktop, no network. Exit 77 where bwrap cannot create a user namespace.
#   sh build/dev-run-test.sh
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
DEVRUN=$HERE/dev-run.sh

command -v bwrap >/dev/null 2>&1 || { echo "skipped: bwrap is not installed"; exit 77; }
bwrap --ro-bind / / --dev-bind /dev /dev --unshare-pid --proc /proc --tmpfs /tmp true 2>/dev/null || { echo "skipped: bwrap cannot create a user namespace here"; exit 77; }

# Not under /tmp: the sandbox hides it, and the game folder and the fake home must stay in sight.
TARGET=${CARGO_TARGET_DIR:-$ROOT/target}
case $TARGET in /*) ;; *) TARGET=$ROOT/$TARGET ;; esac
case $TARGET in /tmp | /tmp/*) echo "skipped: $TARGET is under /tmp, which the sandbox hides"; exit 77 ;; esac
mkdir -p "$TARGET"
T=$(mktemp -d "$TARGET/dev-run-test.XXXXXX")
trap 'rm -rf "$T" "/tmp/dev-run-test-game.$$" "/tmp/dev-run-test-bus.$$" "/dev/shm/dev-run-test-game.$$" "/dev/shm/dev-run-test-marker-$$" "/dev/shm/dev-run-test-probe-$$"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() {
    echo "FAIL $1"
    fail=1
}
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got \"$2\", wanted \"$3\")"; fi; }
gone() { if [ ! -e "$2" ] && [ ! -L "$2" ]; then ok "$1"; else bad "$1 ($2 is still there)"; fi; }
kept() { if [ -e "$2" ] || [ -L "$2" ]; then ok "$1"; else bad "$1 ($2 is gone)"; fi; }

# The game, the real home and the real data folder: everything the sandbox must not change.
ORIG=$T/orig/mygame
mkdir -p "$ORIG/update" "$ORIG/x64" "$ORIG/mods/leftover" "$T/realhome/.var/app/com.example.App" "$T/realdata/paleto" "$T/box"
: >"$ORIG/GTA5.exe"
echo asi >"$ORIG/OpenIV.asi"
echo dll >"$ORIG/dinput8.dll"
echo common >"$ORIG/common.rpf"
echo x64a >"$ORIG/x64a.rpf"
echo update >"$ORIG/update/update.rpf"
echo readme >"$ORIG/x64/readme"
echo mine >"$ORIG/notes.txt"
echo mod >"$ORIG/mods/leftover/file"
echo keys >"$T/realdata/paleto/keys.bin"
echo app >"$T/realhome/.var/app/com.example.App/state"
snapshot() { (cd "$T" && find orig realhome realdata -printf '%p %y %m %s %T@\n' && find orig realhome realdata -type f -exec cksum {} +) | sort; }
before=$(snapshot)

cat >"$T/stub.sh" <<'STUB'
#!/bin/sh
export LC_ALL=C
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; }
# denied NAME FILE: writing the file fails because the filesystem is read-only
denied() {
    err=$TMPDIR/err
    { echo x >>"$2"; } 2>"$err" && { bad "$1 (the write worked)"; return; }
    if grep -q 'Read-only file system' "$err"; then ok "$1"; else bad "$1 ($(cat "$err"))"; fi
}
# allowed NAME FILE: the write works
allowed() { if echo x >>"$2" 2>/dev/null; then ok "$1"; else bad "$1"; fi; }
inside() { case $2 in "$SANDBOX"/*) ok "$1" ;; *) bad "$1 ($2)" ;; esac; }

SANDBOX=$(dirname "$HOME")
echo "sandbox $SANDBOX"
inside "HOME is in the sandbox" "$HOME"
inside "XDG_CONFIG_HOME is in the sandbox" "$XDG_CONFIG_HOME"
inside "XDG_DATA_HOME is in the sandbox" "$XDG_DATA_HOME"
inside "XDG_CACHE_HOME is in the sandbox" "$XDG_CACHE_HOME"
inside "XDG_STATE_HOME is in the sandbox" "$XDG_STATE_HOME"
inside "TMPDIR is in the sandbox" "$TMPDIR"
case $SANDBOX in "$T_BOX"/paleto-dev.*) ok "the sandbox is in the folder asked for" ;; *) bad "the sandbox is not in $T_BOX: $SANDBOX" ;; esac
[ "$*" = "--flag value" ] && ok "arguments reach the app" || bad "arguments: $*"
[ "$$" -le 10 ] && ok "own pid namespace" || bad "pid $$ is not a pid of a new namespace"

game="$HOME/.local/share/Steam/steamapps/common/Grand Theft Auto V"
[ -f "$game/GTA5.exe" ] && ok "the game is where the app looks for it" || bad "no $game/GTA5.exe"
[ -d "$game/mods" ] && [ -z "$(ls -A "$game/mods")" ] && ok "the game has an empty mods folder of its own" || bad "mods folder: $(ls -A "$game/mods" 2>&1)"

if [ -z "${T_FAKE:-}" ]; then
    for f in GTA5.exe dinput8.dll OpenIV.asi common.rpf x64a.rpf update x64; do
        [ -L "$game/$f" ] || bad "$f is not a link"
    done
    [ -e "$game/notes.txt" ] && bad "notes.txt was copied"
    [ "$(cat "$game/x64a.rpf")" = x64a ] && ok "originals are links to the real files" || bad "x64a.rpf does not read as the original"
    denied "the original archive cannot be written" "$game/x64a.rpf"
    denied "a file of an original folder cannot be written" "$game/update/update.rpf"
    denied "a file cannot be added to an original folder" "$game/update/new.rpf"
    denied "the original executable cannot be written" "$game/GTA5.exe"
    denied "the source game folder cannot be written" "$T_ORIG/notes.txt"
fi
allowed "the mods folder can be written" "$game/mods/probe"
allowed "the game folder can get new files" "$game/probe"
denied "the real data folder cannot be written" "$T_REALDATA/paleto/keys.bin"
denied "the real data folder cannot get new files" "$T_REALDATA/paleto/new"
denied "the real Flatpak data cannot be written" "$T_REALHOME/.var/app/com.example.App/state"
allowed "the data folder of the app can be written" "$XDG_DATA_HOME/paleto/probe"
allowed "TMPDIR can be written" "$TMPDIR/probe"
allowed "/tmp can be written" "/tmp/$T_PROBE"
allowed "/dev/shm can be written" "/dev/shm/$T_PROBE"
[ ! -e "/dev/shm/$T_MARKER" ] && ok "the host's /dev/shm is out of sight" || bad "/dev/shm/$T_MARKER of the host is visible"

if cmp -s "$T_REALDATA/paleto/keys.bin" "$XDG_DATA_HOME/paleto/keys.bin"; then ok "keys.bin is copied"; else bad "keys.bin is not copied"; fi
[ ! -e "$XDG_DATA_HOME/paleto/magic.dat" ] && ok "a file the real data folder lacks is not made up" || bad "magic.dat appeared"

if [ -n "${T_FAKE:-}" ]; then
    # Listed from copies outside the game folder: in it the CLI wants the game's keys, and would download magic.dat to make them.
    cp "$game/update/update.rpf" "$game/x64a.rpf" "$TMPDIR/"
    [ -f "$game/update/update.rpf" ] && [ ! -L "$game/update/update.rpf" ] && [ ! -L "$game/x64a.rpf" ] && ok "the fake archives are files of the game" || bad "the fake archives are missing or links"
    listing=$("$T_CLI" ls "$TMPDIR/update.rpf/common/data" 2>&1) || bad "paleto ls failed: $listing"
    for f in readme.txt notes.txt sample.xml handling.meta; do
        case $listing in *"$f"*) ok "update.rpf holds $f" ;; *) bad "update.rpf lacks $f: $listing" ;; esac
    done
    listing=$("$T_CLI" ls "$TMPDIR/x64a.rpf/data" 2>&1) || bad "paleto ls x64a.rpf failed: $listing"
    case $listing in *credits.txt*config.xml* | *config.xml*credits.txt*) ok "x64a.rpf holds its files" ;; *) bad "x64a.rpf: $listing" ;; esac
fi

echo "stub finished"
[ -z "${STUB_SLEEP:-}" ] || sleep 60
exit "${STUB_EXIT:-0}"
STUB
chmod +x "$T/stub.sh"

PROBE=dev-run-test-probe-$$
# On the host's /dev/shm, where the sandbox must not see it.
MARKER=dev-run-test-marker-$$
: >"/dev/shm/$MARKER" 2>/dev/null || true
run() {
    # run OUTFILE [ENV=value ...] -- ARGS: the script as the user runs it, on a fake home, with the stub for the app
    out=$1
    shift
    env HOME="$T/realhome" XDG_DATA_HOME="$T/realdata" PALETO_DEV_APP="$T/stub.sh" PALETO_DEV_NO_BUILD=1 PALETO_DEV_SANDBOX_DIR="$T/box" \
        T_BOX="$T/box" T_ORIG="$ORIG" T_REALDATA="$T/realdata" T_REALHOME="$T/realhome" T_PROBE="$PROBE" T_MARKER="$MARKER" "$@" >"$out" 2>&1
}
sandbox_of() { sed -n 's/^sandbox //p' "$1" | head -n 1; }
verdict() {
    # verdict NAME OUTFILE: no FAIL line, some ok lines and the stub reached its end
    if grep -q '^FAIL' "$2"; then
        bad "$1: $(grep '^FAIL' "$2" | tr '\n' ';')"
    elif ! grep -q '^stub finished' "$2" || [ "$(grep -c '^ok ' "$2")" -lt 10 ]; then
        bad "$1: the stub did not finish ($(tail -n 3 "$2" | tr '\n' ';'))"
    else
        ok "$1: $(grep -c '^ok ' "$2") checks in the sandbox"
    fi
}

echo "-- a copy of a game folder"
code=0
run "$T/o1" sh "$DEVRUN" --game "$ORIG" --flag value || code=$?
expect "exit code 0" "$code" 0
verdict "linked game" "$T/o1"
sb=$(sandbox_of "$T/o1")
gone "the sandbox is deleted after the run" "$sb"
gone "nothing written to /tmp reaches the host" "/tmp/$PROBE"
gone "nothing written to /dev/shm reaches the host" "/dev/shm/$PROBE"
expect "the real files are unchanged" "$(snapshot)" "$before"

echo "-- the exit code of the app"
code=0
run "$T/o2" STUB_EXIT=3 sh "$DEVRUN" --game "$ORIG" --flag value || code=$?
expect "exit code 3 passes through" "$code" 3
gone "the sandbox is deleted after a failing run" "$(sandbox_of "$T/o2")"

echo "-- the sandbox in /dev/shm by default"
if [ -d /dev/shm ] && [ -w /dev/shm ]; then
    code=0
    run "$T/o3" PALETO_DEV_SANDBOX_DIR=/dev/shm T_BOX=/dev/shm sh "$DEVRUN" --game "$ORIG" --flag value || code=$?
    expect "exit code 0" "$code" 0
    verdict "sandbox in /dev/shm" "$T/o3"
    gone "the sandbox is deleted after the run" "$(sandbox_of "$T/o3")"
else
    echo "skipped: /dev/shm is not writable"
fi

echo "-- SIGTERM"
run "$T/o4" STUB_SLEEP=1 sh "$DEVRUN" --game "$ORIG" --flag value &
bg=$!
n=0
until grep -q '^stub finished' "$T/o4" 2>/dev/null || [ "$n" -ge 100 ]; do
    sleep 0.1
    n=$((n + 1))
done
sb=$(sandbox_of "$T/o4")
kept "the sandbox exists while the app runs" "$sb"
# The script's own pid is in the sandbox's pid file ($bg is the subshell that runs it).
if [ -n "$sb" ] && [ -f "$sb/pid" ]; then
    kill -TERM "$(cat "$sb/pid")"
else
    bad "the stub did not start: $(tail -n 3 "$T/o4" | tr '\n' ';')"
    kill -TERM "$bg" 2>/dev/null || true
fi
code=0
wait "$bg" || code=$?
expect "the script ends with 143" "$code" 143
gone "the sandbox is deleted after SIGTERM" "$sb"

echo "-- stale sandboxes"
mkdir "$T/box/paleto-dev.dead00" "$T/box/paleto-dev.live00" "$T/box/paleto-dev.nopid0" "$T/box/paleto-dev.young0" "$T/box/other-dir" "$T/outside"
echo precious >"$T/outside/file"
ln -s "$T/outside" "$T/box/paleto-dev.link00"
(
    sleep 600 &
    echo $! >"$T/live.pid"
) >/dev/null 2>&1
sh -c 'echo $$' >"$T/box/paleto-dev.dead00/pid"
cp "$T/live.pid" "$T/box/paleto-dev.live00/pid"
touch -d '2 hours ago' "$T/box/paleto-dev.nopid0"
code=0
run "$T/o5" sh "$DEVRUN" --game "$ORIG" --flag value || code=$?
expect "exit code 0" "$code" 0
gone "a sandbox whose run is dead is pruned" "$T/box/paleto-dev.dead00"
gone "an old sandbox without a pid file is pruned" "$T/box/paleto-dev.nopid0"
kept "a sandbox whose run is alive stays" "$T/box/paleto-dev.live00"
kept "a young sandbox without a pid file stays" "$T/box/paleto-dev.young0"
kept "a folder of another name stays" "$T/box/other-dir"
kept "a link named like a sandbox stays" "$T/box/paleto-dev.link00"
kept "and so does what it points to" "$T/outside/file"
kill "$(cat "$T/live.pid")" 2>/dev/null || true
rm -rf "$T/box/paleto-dev.live00" "$T/box/paleto-dev.young0" "$T/box/other-dir"
rm -f "$T/box/paleto-dev.link00"

echo "-- refusals"
mkdir -p "$T/notgame"
mkdir -p /tmp/dev-run-test-game.$$ && : >/tmp/dev-run-test-game.$$/GTA5.exe
refused() {
    # refused NAME TEXT ARGS...: exit 1 with TEXT in the message, and no sandbox left
    name=$1 text=$2
    shift 2
    code=0
    run "$T/o6" sh "$DEVRUN" "$@" || code=$?
    expect "$name: exit code" "$code" 1
    if grep -q -- "$text" "$T/o6"; then ok "$name: says why"; else bad "$name: message lacks \"$text\": $(cat "$T/o6")"; fi
    expect "$name: no sandbox left" "$(find "$T/box" -maxdepth 1 -name 'paleto-dev.*' | wc -l)" 0
}
refused "a folder that is no game" "no GTA5.exe" --game "$T/notgame"
refused "a missing folder" "is not a folder" --game "$T/missing"
refused "--game without a folder" "needs a folder" --game
refused "--fake with --game" "exclude each other" --fake --game "$ORIG"
refused "a game under /tmp" "under /tmp" --game "/tmp/dev-run-test-game.$$"
rm -rf "/tmp/dev-run-test-game.$$"
if mkdir -p "/dev/shm/dev-run-test-game.$$" 2>/dev/null && : >"/dev/shm/dev-run-test-game.$$/GTA5.exe"; then
    refused "a game under /dev" "under /tmp or /dev" --game "/dev/shm/dev-run-test-game.$$"
    rm -rf "/dev/shm/dev-run-test-game.$$"
fi
code=0
run "$T/o7" sh "$DEVRUN" --help || code=$?
expect "--help: exit code" "$code" 0
if grep -q '^usage: build/dev-run.sh' "$T/o7"; then ok "--help prints the usage"; else bad "--help: $(cat "$T/o7")"; fi

echo "-- an app already running on the session bus"
# The real checks, without PALETO_DEV_APP: a stub gdbus answers for the bus and a socket stands for the Wayland session. There is no GUI binary, so a run the checks let through stops at the missing binary and opens no window.
if command -v python3 >/dev/null 2>&1; then
    BUS=/tmp/dev-run-test-bus.$$
    mkdir -p "$BUS/bin" "$BUS/notarget"
    python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$BUS/wayland-test"
    bus_run() {
        # bus_run OUTFILE ANSWER: dev-run.sh with gdbus answering ANSWER to NameHasOwner
        printf '#!/bin/sh\necho "%s"\n' "$2" >"$BUS/bin/gdbus"
        chmod +x "$BUS/bin/gdbus"
        env -u PALETO_DEV_APP PATH="$BUS/bin:$PATH" WAYLAND_DISPLAY="$BUS/wayland-test" XDG_RUNTIME_DIR="$BUS" CARGO_TARGET_DIR="$BUS/notarget" HOME="$T/realhome" PALETO_DEV_NO_BUILD=1 PALETO_DEV_SANDBOX_DIR="$T/box" \
            sh "$DEVRUN" --game "$ORIG" >"$1" 2>&1
    }
    code=0
    bus_run "$T/o9" "(true,)" || code=$?
    expect "a taken bus name: exit code" "$code" 1
    if grep -q "another Paleto Modkit is running" "$T/o9"; then ok "a taken bus name: says why"; else bad "a taken bus name: $(cat "$T/o9")"; fi
    code=0
    bus_run "$T/o10" "(false,)" || code=$?
    if grep -q "is missing" "$T/o10"; then ok "a free bus name lets the run through"; else bad "a free bus name: $(cat "$T/o10")"; fi
    rm -rf "$BUS"
else
    echo "skipped: python3 (to make a socket) is not installed"
fi

echo "-- the fake game"
CLI=$TARGET/debug/paleto
if [ -x "$CLI" ]; then
    code=0
    run "$T/o8" T_FAKE=1 T_CLI="$CLI" sh "$DEVRUN" --fake --flag value || code=$?
    expect "exit code 0" "$code" 0
    verdict "fake game" "$T/o8"
    gone "the sandbox is deleted after the run" "$(sandbox_of "$T/o8")"
else
    echo "skipped: $CLI is not built"
fi

[ "$fail" -eq 0 ] || exit 1
