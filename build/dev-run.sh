#!/bin/sh
# Hand test of a dev build of the GUI in a throwaway sandbox (docs/development.md, Trying a dev build).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TARGET=${CARGO_TARGET_DIR:-$ROOT/target}
# Cargo reads a relative CARGO_TARGET_DIR from the folder it runs in, $ROOT here.
case $TARGET in /*) ;; *) TARGET=$ROOT/$TARGET ;; esac
APP=${PALETO_DEV_APP:-$TARGET/debug/paleto-modkit}
CLI=$TARGET/debug/paleto
BASE=${PALETO_DEV_SANDBOX_DIR:-/dev/shm}
BUS_NAME=io.github.the_beper.PaletoModkit

usage() {
    cat <<'EOF'
usage: build/dev-run.sh [--fake | --game DIR] [--] [app options...]

Builds the GUI (debug) and runs it on this desktop's Wayland session in a throwaway sandbox: the whole filesystem is read-only except the sandbox, a folder in /dev/shm that is deleted when the app exits, and private /tmp and /dev/shm. HOME and the XDG folders point into it, so the app cannot write the real ~/.local/share/paleto, the Flatpak's ~/.var/app or the game's own files. The session bus and the Wayland socket are the real ones (file dialogs go through the portal), so a service of the desktop the app asks to write something is not confined.

The game is a copy made of links to the original files of the installed game (Enhanced if there is one, else Legacy) with an empty mods folder of its own, where the app finds it by itself. keys.bin and magic.dat are copied from the real data folder when it has them.

  --fake      use a small synthetic game (needs no installed game)
  --game DIR  copy the game folder DIR instead of the installed one
  -h, --help  this text

Extra arguments go to the app.

Environment:
  PALETO_DEV_NO_BUILD=1          run what is built
  PALETO_DEV_SANDBOX_DIR=DIR     put the sandbox in DIR (on disk) instead of /dev/shm: editing a big archive copies it into the sandbox's mods folder, which can fill the RAM
  FREE_CPUS=n                    cores left free by the build (default 4)
  PALETO_DEV_APP=PROGRAM         run PROGRAM instead of the GUI, without the Wayland and bus checks (build/dev-run-test.sh)

Examples:
  build/dev-run.sh
  build/dev-run.sh --fake
  PALETO_DEV_NO_BUILD=1 PALETO_DEV_SANDBOX_DIR=~/tmp build/dev-run.sh --game ~/games/gta5
EOF
}

die() {
    echo "dev-run.sh: $*" >&2
    exit 1
}

fake=
game=
while [ $# -gt 0 ]; do
    case $1 in
        --fake) fake=1 ;;
        --game)
            [ $# -ge 2 ] || die "--game needs a folder"
            game=$2
            shift
            ;;
        --game=*) game=${1#--game=} ;;
        -h | --help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        *) break ;;
    esac
    shift
done
[ -z "$fake" ] || [ -z "$game" ] || die "--fake and --game exclude each other"

[ "$(id -u)" -ne 0 ] || die "run as your normal user, without sudo"
command -v bwrap >/dev/null 2>&1 || die "bubblewrap (bwrap) is not installed"
bwrap --ro-bind / / --dev-bind /dev /dev --unshare-pid --proc /proc --tmpfs /tmp true 2>/dev/null ||
    die "bwrap cannot create the sandbox here (no user namespace?)"

if [ -z "${PALETO_DEV_APP:-}" ]; then
    socket=${WAYLAND_DISPLAY:-}
    case $socket in /*) ;; *) socket=${XDG_RUNTIME_DIR:-/nonexistent}/$socket ;; esac
    [ -n "${WAYLAND_DISPLAY:-}" ] && [ -S "$socket" ] || die "needs a Wayland session (WAYLAND_DISPLAY and XDG_RUNTIME_DIR)"

    # The app is one instance per session bus: a running one (the Flatpak, say) would take this one's files over and exit.
    if command -v gdbus >/dev/null 2>&1 && owned=$(gdbus call --session -d org.freedesktop.DBus -o /org/freedesktop/DBus -m org.freedesktop.DBus.NameHasOwner "$BUS_NAME" 2>/dev/null); then
        case $owned in *true*) die "another Paleto Modkit is running on this session ($BUS_NAME is taken): quit it first" ;; esac
    else
        echo "dev-run.sh: cannot ask the session bus whether Paleto Modkit is already running: continuing" >&2
    fi
fi

if [ -z "${PALETO_DEV_NO_BUILD:-}" ] && [ -z "${PALETO_DEV_APP:-}" ]; then
    jobs=$(($(nproc) - ${FREE_CPUS:-4}))
    [ "$jobs" -ge 1 ] || jobs=1
    cargo_packages="-p paleto-modkit"
    [ -z "$fake" ] || cargo_packages="$cargo_packages -p paleto-cli"
    # shellcheck disable=SC2086
    (cd "$ROOT" && nice -n 19 ionice -c3 cargo build -j "$jobs" $cargo_packages)
fi
[ -x "$APP" ] || die "$APP is missing: build it, or drop PALETO_DEV_NO_BUILD"
[ -z "$fake" ] || [ -x "$CLI" ] || die "$CLI is missing (the fake game is made with it): build it, or drop PALETO_DEV_NO_BUILD"

# The game the sandbox copies: the one given, else the installed one found the way the app finds it (core: detect_installs).
edition_name() {
    if [ -f "$1/GTA5_Enhanced.exe" ]; then
        echo "Grand Theft Auto V Enhanced"
    elif [ -f "$1/GTA5.exe" ]; then
        echo "Grand Theft Auto V"
    else
        return 1
    fi
}

steam_libraries() {
    for steam in "$HOME/.local/share/Steam" "$HOME/.steam/steam" "$HOME/.var/app/com.valvesoftware.Steam/data/Steam"; do
        printf '%s\n' "$steam"
        sed -n 's/^[[:space:]]*"path"[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$steam/steamapps/libraryfolders.vdf" 2>/dev/null | sed 's/\\\\/\\/g' || true
    done
}

# Prints the folder of the first install found, Enhanced before Legacy; $1 is a file to list the libraries in.
installed_game() {
    steam_libraries >"$1"
    for name in "Grand Theft Auto V Enhanced" "Grand Theft Auto V"; do
        while IFS= read -r lib; do
            if [ -n "$lib" ] && edition_name "$lib/steamapps/common/$name" >/dev/null; then
                printf '%s\n' "$lib/steamapps/common/$name"
                return 0
            fi
        done <"$1"
    done
    return 1
}

if [ -n "$game" ]; then
    [ -d "$game" ] || die "$game is not a folder"
    game=$(cd "$game" && pwd -P)
    edition_name "$game" >/dev/null || die "$game has no GTA5.exe or GTA5_Enhanced.exe"
fi
# /tmp and /dev/shm are tmpfs of their own in the sandbox: a game there would be out of sight.
case $game in /tmp | /tmp/* | /dev | /dev/*) die "$game is under /tmp or /dev, which the sandbox hides: use a folder elsewhere" ;; esac

# The sandbox: in RAM unless PALETO_DEV_SANDBOX_DIR says otherwise. A run that is gone leaves its folder behind when it is killed hard: the next run deletes it.
[ -d "$BASE" ] && [ -w "$BASE" ] || die "$BASE is not a writable folder"
BASE=$(cd "$BASE" && pwd -P)
SANDBOX=$(mktemp -d "$BASE/paleto-dev.XXXXXX")
echo $$ >"$SANDBOX/pid"
child=
cleanup() {
    status=$?
    trap - EXIT INT TERM HUP
    if [ -n "$child" ]; then
        kill "$child" 2>/dev/null || true
        wait "$child" 2>/dev/null || true
    fi
    case $SANDBOX in "$BASE"/paleto-dev.??????) rm -rf -- "$SANDBOX" || true ;; esac
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# Another run's sandbox is stale when its pid is gone; one without a pid file only when it is older than a minute (its run may be about to write it).
for dir in "$BASE"/paleto-dev.??????; do
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ "$dir" != "$SANDBOX" ] && [ -n "$(find "$dir" -maxdepth 0 -user "$(id -u)")" ] || continue
    if pid=$(cat "$dir/pid" 2>/dev/null) && [ -n "$pid" ]; then
        kill -0 "$pid" 2>/dev/null && continue
    else
        [ -n "$(find "$dir" -maxdepth 0 -mmin -1)" ] && continue
    fi
    rm -rf -- "$dir" || true
done

HOME_BOX=$SANDBOX/home
DATA=$HOME_BOX/.local/share
mkdir -p "$HOME_BOX/.config" "$DATA/paleto" "$HOME_BOX/.local/state" "$HOME_BOX/.cache" "$SANDBOX/tmp"
real_data=${XDG_DATA_HOME:-$HOME/.local/share}/paleto
for file in keys.bin magic.dat; do
    if [ -f "$real_data/$file" ]; then cp "$real_data/$file" "$DATA/paleto/$file"; fi
done

# The one environment of the app and of the CLI that builds the fake game.
box_env() {
    env HOME="$HOME_BOX" XDG_CONFIG_HOME="$HOME_BOX/.config" XDG_DATA_HOME="$DATA" XDG_CACHE_HOME="$HOME_BOX/.cache" XDG_STATE_HOME="$HOME_BOX/.local/state" TMPDIR="$SANDBOX/tmp" "$@"
}

# Where the app's own detection looks first.
libraries=$DATA/Steam/steamapps/common

fake_game() {
    root=$1
    stage=$SANDBOX/stage
    mkdir -p "$stage/u/common/data" "$stage/x/data" "$stage/x/levels" "$root/mods" "$root/update" "$root/x64"
    : >"$root/GTA5.exe"
    cat >"$stage/u/common/data/readme.txt" <<'EOF'
Synthetic game of build/dev-run.sh --fake.
Nothing here is from the real game.
EOF
    printf 'first line\nsecond line\nthird line\n' >"$stage/u/common/data/notes.txt"
    cat >"$stage/u/common/data/sample.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<Sample>
	<Item name="one" value="1"/>
	<Item name="two" value="2"/>
</Sample>
EOF
    cat >"$stage/u/common/data/handling.meta" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<CHandlingDataMgr>
	<HandlingData>
		<Item type="CHandlingData">
			<handlingName>FAKECAR</handlingName>
			<fMass value="1500.000000"/>
		</Item>
	</HandlingData>
</CHandlingDataMgr>
EOF
    printf 'Credits of the synthetic game.\n' >"$stage/x/data/credits.txt"
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<Config>\n\t<Option name="debug" value="false"/>\n</Config>\n' >"$stage/x/data/config.xml"
    printf 'Levels folder.\n' >"$stage/x/levels/readme.txt"
    # Built outside the game folder: a command that edits a file under one writes to its mods copy.
    # From the sandbox's folder, which is no game folder, so the CLI looks for no keys.
    (
        cd "$SANDBOX"
        box_env "$CLI" new "$stage/update.rpf" >/dev/null
        box_env "$CLI" add "$stage/update.rpf" "$stage/u/common" >/dev/null
        box_env "$CLI" new "$stage/x64a.rpf" >/dev/null
        box_env "$CLI" add "$stage/x64a.rpf" "$stage/x/data" "$stage/x/levels" >/dev/null
    )
    mv "$stage/update.rpf" "$root/update/update.rpf"
    mv "$stage/x64a.rpf" "$root/x64a.rpf"
    rm -rf -- "$stage"
}

# Links to the original files only (the rule of the README screenshots in crates/gui/tests/screens.rs): no mods folder of the real game, none of its tools beyond the ASI loader and the plugin.
linked_game() {
    real=$1
    root=$2
    mkdir -p "$root/mods"
    for entry in "$real"/*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        case ${entry##*/} in
            update | x64 | common.rpf | x64*.rpf | GTA5.exe | GTA5_Enhanced.exe | dinput8.dll | xinput1_4.dll | OpenIV.asi | OpenRPF.asi) ln -s "$entry" "$root/${entry##*/}" ;;
        esac
    done
}

if [ -n "$fake" ]; then
    name="Grand Theft Auto V"
    mkdir -p "$libraries/$name"
    fake_game "$libraries/$name"
else
    [ -n "$game" ] || game=$(installed_game "$SANDBOX/libraries") || die "no installed GTA V found in the Steam libraries: use --game DIR or --fake"
    name=$(edition_name "$game")
    rm -f "$SANDBOX/libraries"
    mkdir -p "$libraries/$name"
    linked_game "$game" "$libraries/$name"
fi
echo "dev-run.sh: sandbox $SANDBOX, game $libraries/$name${game:+ (links to $game)}" >&2

# The whole filesystem read-only, the sandbox the only place to write; /dev is shared (graphics), but /dev/shm is a private tmpfs, so the app cannot reach other runs' sandboxes there. Bind sources are read from the host, so a sandbox in /dev/shm is still found.
set -- bwrap --die-with-parent --unshare-pid --new-session \
    --ro-bind / / --dev-bind /dev /dev --tmpfs /dev/shm --proc /proc --tmpfs /tmp --bind "$SANDBOX" "$SANDBOX" \
    --setenv HOME "$HOME_BOX" --setenv XDG_CONFIG_HOME "$HOME_BOX/.config" --setenv XDG_DATA_HOME "$DATA" \
    --setenv XDG_CACHE_HOME "$HOME_BOX/.cache" --setenv XDG_STATE_HOME "$HOME_BOX/.local/state" --setenv TMPDIR "$SANDBOX/tmp" \
    --chdir "$HOME_BOX" -- "$APP" "$@"
"$@" &
child=$!
status=0
wait "$child" || status=$?
child=
exit "$status"
