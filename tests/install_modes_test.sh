#!/usr/bin/env bash
# Exercise the three installer entry points as a disposable user in zserv-deb13.
set -euo pipefail

if (( $# != 1 || EUID != 0 )); then
    printf 'Usage (as root in zserv-deb13): %s <freshly-built-static-getwad>\n' "$0" >&2
    exit 2
fi

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
version="$(sed -n 's/^MANAGER_VERSION="\([0-9.]*\)"$/\1/p' "$root/src/zserv_manager.sh")"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/zserv-install-test.XXXXXX")"
user="zservtest${BASHPID}"
user_created=0
http_pid=""
first_start=()
cleanup() {
    local rc=$? mode
    if (( rc != 0 )); then
        for mode in checkout archive pipe transport; do
            if [[ -f "$scratch/$mode.log" ]]; then tail -30 "$scratch/$mode.log" >&2; fi
        done
        if [[ -f "$scratch/home/checkout/data/logs/daemon.log" ]]; then
            tail -40 "$scratch/home/checkout/data/logs/daemon.log" >&2
        fi
    fi
    if [[ -n "$http_pid" ]]; then
        kill "$http_pid" 2>/dev/null || true
        wait "$http_pid" 2>/dev/null || true
    fi
    if (( user_created )); then
        if (( ${#first_start[@]} )); then
            "${first_start[@]}" daemon stop >&2 || true
            runuser -u "$user" -- env -u TMUX tmux kill-session -t '=example' 2>/dev/null || true
            runuser -u "$user" -- env -u TMUX tmux kill-session -t '=coop' 2>/dev/null || true
        fi
        crontab -u "$user" -r 2>/dev/null || true
        userdel "$user"
    fi
    rm -rf -- "$scratch"
}
trap cleanup EXIT

chmod 755 "$scratch"
useradd --no-create-home --home-dir "$scratch/home" --shell /bin/bash "$user"
user_created=1
install -d -o "$user" -g "$user" "$scratch/home"
bash "$root/scripts/package-release.sh" "v$version" "$1" "$scratch/release"
tar -C "$scratch" -xzf "$scratch/release/zserv-hosting-v$version.tar.gz"
mv "$scratch/zserv-hosting" "$scratch/src"

python3 - "$scratch/release" "$scratch/port" <<'PY' >"$scratch/http.log" 2>&1 &
import functools, http.server, pathlib, sys

handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=sys.argv[1])
with http.server.ThreadingHTTPServer(('127.0.0.1', 0), handler) as server:
    pathlib.Path(sys.argv[2]).write_text(str(server.server_port))
    server.serve_forever()
PY
http_pid=$!
for _ in $(seq 1 50); do
    [[ ! -s "$scratch/port" ]] || break
    sleep 0.1
done
url="http://127.0.0.1:$(cat "$scratch/port")"
cd /tmp

for mode in checkout archive pipe; do
    data="$scratch/home/$mode/data"
    userbin="$scratch/home/$mode/userbin"
    vars=(env HOME="$scratch/home" INSTALL_DIR="$data" USERBIN="$userbin" SESSION_TYPE=tmux WEB=0)
    # Fetch the upstream engine only once. The later cases exercise the
    # installer against an already provisioned engine in each separate tree.
    if [[ "$mode" != checkout ]]; then
        runuser -u "$user" -- mkdir -p -- "$data/bin"
        runuser -u "$user" -- cp -p -- "$scratch/home/checkout/data/bin/"* "$data/bin/"
    fi
    release_url=http://127.0.0.1:1
    case "$mode" in
        checkout) cmd=("$root/src/zserv_manager_install.sh") ;;
        archive) cmd=("$scratch/src/zserv_manager_install.sh") ;;
        pipe)
            release_url="$url"
            # The child shell expands its own first argument.
            # shellcheck disable=SC2016
            cmd=(bash -o pipefail -c 'curl -fsS "$1" | bash' bash "$release_url/zserv_manager_install.sh")
            ;;
    esac
    # The installer fetches the real ZDaemon binary. Retry transient upstream errors.
    installed=0
    for _ in 1 2 3 4 5; do
        if timeout 60 runuser -u "$user" -- "${vars[@]}" LATEST_BASE="$release_url" \
            "${cmd[@]}" >>"$scratch/$mode.log" 2>&1; then
            installed=1
            break
        fi
    done
    test "$installed" = 1
    test -x "$data/bin/zserv"
    cmp "$root/src/zserv_manager.sh" "$userbin/zserv_manager.sh"
    cmp "$root/templates/server/template.cfg" "$data/cfg/example/example.cfg"
    cmp "$root/templates/server/template.rsp" "$data/cfg/example/example.rsp"
    cmp "$root/examples/servers/coop/coop.cfg" "$data/cfg/coop/coop.cfg"
    cmp "$root/examples/servers/coop/coop.rsp" "$data/cfg/coop/coop.rsp"
    cmp "$root/templates/getwad/getwad.ini" "$data/bin/getwad.ini"
    cmp "$root/src/getwad/VERSION" "$data/bin/getwad.version"
    test -f "$data/cfg/example/nostart"
    test -f "$data/cfg/coop/nostart"
    test -z "$(find "$data/wads" -mindepth 1 -print -quit)"
    test ! -e "$userbin/zserv_web.py"
    test ! -e "$data/web-cfg"
    grep -F "$userbin/zserv_manager.sh enable coop" "$scratch/$mode.log" >/dev/null
    grep -F "$userbin/zserv_manager.sh start coop" "$scratch/$mode.log" >/dev/null
    case "$mode" in
        checkout) grep -F 'Building getwad from ' "$scratch/$mode.log" >/dev/null ;;
        archive) grep -F 'Installing from the unpacked release' "$scratch/$mode.log" >/dev/null ;;
        pipe) grep -F "Installing from $url/" "$scratch/$mode.log" >/dev/null ;;
    esac
    crontab -u "$user" -l >"$scratch/crontab"
    grep -F "$userbin/zserv_manager.sh daemon start" "$scratch/crontab" >/dev/null
    printf 'ok  %s installs core files and leaves WAD and web deployment to runtime or the operator\n' "$mode"
done

# Simulate transport failures at the curl boundary; all successful transfers
# still use the real clients against the staged release over loopback.
real_curl="$(command -v curl)"
real_wget="$(command -v wget)"
mkdir "$scratch/clients"
cat >"$scratch/clients/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
args=("$@")
url="${args[-1]}"
asset="${url##*/}"
for ((index=0; index<${#args[@]}-1; index++)); do
    if [[ "${args[index]}" == -o ]]; then dest="${args[index+1]}"; break; fi
done
printf 'curl %s\n' "$asset" >>"$CLIENT_LOG"
case "$TRANSPORT_CASE:$asset" in
    recover:zserv_manager.sh)
        if [[ "$(grep -cx 'curl zserv_manager.sh' "$CLIENT_LOG")" == 1 ]]; then exit 35; fi
        ;;
    recover:coop.rsp) exit 35 ;;
    partial:coop.rsp) printf 'incomplete response\n' >"$dest"; exit 18 ;;
    getwad:getwad.version)
        # Advertise a newer version while retaining the real staged binary.
        printf '99.0.0\n' >"$dest"
        exit 0
        ;;
    getwad:getwad.ini|certificate:coop.rsp) exit 60 ;;
    missing:coop.rsp) args[-1]="${url%/*}/not-found.rsp" ;;
esac
exec "$REAL_CURL" "${args[@]}"
SH
cat >"$scratch/clients/wget" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
url="${!#}"
printf 'wget %s\n' "${url##*/}" >>"$CLIENT_LOG"
[[ "$TRANSPORT_CASE" != partial ]] || exit 4
exec "$REAL_WGET" "$@"
SH
chmod 755 "$scratch/clients/curl" "$scratch/clients/wget"

data="$scratch/home/pipe/data"
userbin="$scratch/home/pipe/userbin"
client_log="$scratch/home/client.log"
installer="$scratch/release/zserv_manager_install.sh"
run_transport() {
    rm -f -- "$client_log"
    timeout 60 runuser -u "$user" -- env HOME="$scratch/home" INSTALL_DIR="$data" USERBIN="$userbin" \
        TMPDIR="$scratch/home" LATEST_BASE="$url" PATH="$scratch/clients:$PATH" \
        REAL_CURL="$real_curl" REAL_WGET="$real_wget" CLIENT_LOG="$client_log" TRANSPORT_CASE="$1" \
        bash <"$installer" >>"$scratch/transport.log" 2>&1
}
coop_rsp="$data/cfg/coop/coop.rsp"
rm -- "$coop_rsp"
run_transport recover
test "$(grep -cx 'curl zserv_manager.sh' "$client_log")" = 2
test "$(grep -cx 'curl coop.rsp' "$client_log")" = 3
test "$(grep -cx 'wget coop.rsp' "$client_log")" = 1
cmp "$scratch/release/coop.rsp" "$coop_rsp"
printf 'ok  TLS failures retry with curl and fall back to wget for a release asset\n'

for failure in partial certificate missing; do
    rm -f -- "$coop_rsp"
    if run_transport "$failure"; then
        printf 'Unexpected success in %s transport case\n' "$failure" >&2
        exit 1
    fi
    test ! -e "$coop_rsp"
    test -z "$(find "$scratch/home" -name '*.download.*' -print -quit)"
    if [[ "$failure" == partial ]]; then
        test "$(grep -cx 'curl coop.rsp' "$client_log")" = 3
        test "$(grep -cx 'wget coop.rsp' "$client_log")" = 1
    else
        test "$(grep -cx 'curl coop.rsp' "$client_log")" = 1
        test "$(grep -c '^wget ' "$client_log" || true)" = 0
    fi
done
run_transport normal
cmp "$scratch/release/coop.rsp" "$coop_rsp"
printf 'ok  partial files are discarded, certificate errors and HTTP 404 do not trigger fallback, and reinstall recovers\n'

# Use the freshly built checkout binary and a local config so replacing either
# with the release file would be detectable even before the version changes.
cp -- "$scratch/home/checkout/data/bin/getwad" "$scratch/installed-getwad"
runuser -u "$user" -- cp -- "$scratch/home/checkout/data/bin/getwad" "$data/bin/getwad"
printf '\n; operator setting\n' >>"$data/bin/getwad.ini"
cp -- "$data/bin/getwad.ini" "$scratch/installed-getwad.ini"
if run_transport getwad; then
    printf 'Unexpected success in GetWAD transport case\n' >&2
    exit 1
fi
cmp "$scratch/installed-getwad" "$data/bin/getwad"
cmp "$scratch/installed-getwad.ini" "$data/bin/getwad.ini"
cmp "$scratch/release/getwad.version" "$data/bin/getwad.version"
test -z "$(find "$scratch/home" -maxdepth 1 -name 'getwad.*' -print -quit)"
printf 'ok  failed GetWAD asset download leaves the installed set intact\n'

data="$scratch/home/checkout/data"
userbin="$scratch/home/checkout/userbin"
# Exercise the shipped FreeDoom download settings rather than the caller's.
first_start=(runuser -u "$user" -- env -u TMUX -u FREEDOOM_VERSION -u FREEDOOM_URL
    HOME="$scratch/home" INSTALL_DIR="$data" USERBIN="$userbin" SESSION_TYPE=tmux
    WEB=0 DAEMON_INTERVAL=1 "$userbin/zserv_manager.sh")
ports="$(python3 - <<'PY'
from contextlib import ExitStack
import socket

with ExitStack() as stack:
    ports = []
    for _ in range(20):
        tcp = stack.enter_context(socket.socket())
        udp = stack.enter_context(socket.socket(type=socket.SOCK_DGRAM))
        tcp.bind(('0.0.0.0', 0))
        port = tcp.getsockname()[1]
        try:
            udp.bind(('0.0.0.0', port))
        except OSError:
            continue
        ports.append(port)
        if len(ports) == 2:
            print(*ports)
            break
    else:
        raise SystemExit('Could not find two free TCP and UDP ports')
PY
)"
read -r coop_port example_port <<<"$ports"

wait_running() {
    local name="$1" port="$2" attempts="$3" map_pattern="$4" attempt
    for ((attempt=0; attempt<attempts; attempt++)); do
        if [[ -s "$data/wads/freedoom2.wad" && -n "$(ss -H -lun "sport = :$port")" ]] &&
            runuser -u "$user" -- env -u TMUX tmux capture-pane -pt "$name" -S -80 2>/dev/null |
                grep -i "$map_pattern" >/dev/null; then
            return 0
        fi
        sleep 1
    done
    printf 'Server %s did not open UDP %s and load the expected map\n' "$name" "$port" >&2
    runuser -u "$user" -- env -u TMUX tmux capture-pane -pt "$name" -S -80 >&2 || true
    return 1
}

wait_down() {
    local name="$1" port="$2" attempt
    for attempt in {1..15}; do
        if [[ -z "$(ss -H -lun "sport = :$port")" ]] &&
            ! runuser -u "$user" -- env -u TMUX tmux has-session -t "=$name" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    printf 'Server %s is still running\n' "$name" >&2
    return 1
}

runuser -u "$user" -- sed -i "s/^-port .*/-port $example_port/" "$data/cfg/example/example.rsp"
runuser -u "$user" -- sed -i "s/^-port .*/-port $coop_port/" "$data/cfg/coop/coop.rsp"
"${first_start[@]}" daemon start
"${first_start[@]}" start --all
# Stop waits for the daemon to finish the start --all pass and leaves a
# separate marker we can use to test enable without clearing stopped.
"${first_start[@]}" stop example
test ! -e "$data/wads/freedoom2.wad"
test ! -e "$data/wads/.zserv-wad-download"
if grep -Fq 'freedoom2.wad (FreeDoom' "$data/logs/daemon.log"; then
    printf 'The daemon fetched an IWAD for a disabled sample\n' >&2
    exit 1
fi
wait_down coop "$coop_port"
wait_down example "$example_port"
"${first_start[@]}" daemon stop
printf 'ok  daemon startup and start --all skip both disabled samples without fetching an IWAD\n'

if "${first_start[@]}" enable missing || "${first_start[@]}" disable coop --all ||
    "${first_start[@]}" disable; then
    printf 'An invalid enable or disable command was accepted\n' >&2
    exit 1
fi
test ! -e "$data/cfg/missing"
test ! -e "$data/run/manager.sock"
test -f "$data/cfg/coop/nostart"
printf 'ok  invalid selectors and argument counts are rejected without starting the daemon\n'

"${first_start[@]}" enable coop
test ! -e "$data/cfg/coop/nostart"
test -f "$data/cfg/example/nostart"
# The first start fetches FreeDoom from upstream; later starts use the cache.
wait_running coop "$coop_port" 300 'map01: MAP01'
grep -Fx '0.12.1' "$data/wads/.freedoom2.wad.version" >/dev/null
test ! -e "$data/wads/.zserv-wad-download"
printf 'ok  enable coop starts the daemon, fetches FreeDoom 0.12.1 on first launch, and loads MAP01\n'

"${first_start[@]}" disable coop
test -f "$data/cfg/coop/nostart"
test ! -e "$data/cfg/coop/stopped"
wait_down coop "$coop_port"
"${first_start[@]}" enable --all
test ! -e "$data/cfg/coop/nostart"
test ! -e "$data/cfg/example/nostart"
test -f "$data/cfg/example/stopped"
wait_running coop "$coop_port" 15 'map0[12]: MAP0[12]'
wait_down example "$example_port"
"${first_start[@]}" start example
wait_running example "$example_port" 15 'map01: MAP01'
printf 'ok  enable --all preserves stopped; start resumes an explicitly stopped server\n'

timeout 60 runuser -u "$user" -- env HOME="$scratch/home" INSTALL_DIR="$data" USERBIN="$userbin" \
    LATEST_BASE=http://127.0.0.1:1 "$root/src/zserv_manager_install.sh" >>"$scratch/checkout.log" 2>&1
test ! -e "$data/cfg/coop/nostart"
test ! -e "$data/cfg/example/nostart"
wait_running coop "$coop_port" 15 'map0[12]: MAP0[12]'
wait_running example "$example_port" 15 'map01: MAP01'
printf 'ok  reinstall keeps the existing samples enabled\n'

"${first_start[@]}" disable --all
test -f "$data/cfg/coop/nostart"
test -f "$data/cfg/example/nostart"
wait_down coop "$coop_port"
wait_down example "$example_port"
"${first_start[@]}" daemon restart
"${first_start[@]}" start --all
"${first_start[@]}" daemon stop
wait_down coop "$coop_port"
wait_down example "$example_port"
printf 'ok  disable --all stops both servers and survives a daemon restart\n'
first_start=()