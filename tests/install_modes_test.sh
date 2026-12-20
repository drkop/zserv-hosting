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
mkdir -p "$scratch/mirror/download" "$scratch/mirror/api"
printf '{"tag_name":"v%s"}\n' "$version" >"$scratch/mirror/api/latest"
ln -s "$scratch/release" "$scratch/mirror/download/v$version"
tar -C "$scratch" -xzf "$scratch/release/zserv-hosting-v$version.tar.gz"
mv "$scratch/zserv-hosting" "$scratch/src"

python3 - "$scratch/mirror" "$scratch/port" <<'PY' >"$scratch/http.log" 2>&1 &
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
        runuser -u "$user" -- cp -p -- "$scratch/home/checkout/data/bin/"{zserv,zdaemon.wad,bots.cfg,zserv.cfg} "$data/bin/"
    fi
    release_url=http://127.0.0.1:1
    case "$mode" in
        checkout) cmd=("$root/src/zserv_manager_install.sh") ;;
        archive) cmd=("$scratch/src/zserv_manager_install.sh") ;;
        pipe)
            release_url="$url/download"
            # The child shell expands its own first argument.
            # shellcheck disable=SC2016
            cmd=(bash -o pipefail -c 'curl -fsS "$1" | bash' bash "$release_url/v$version/zserv_manager_install.sh")
            ;;
    esac
    # The installer fetches the real ZDaemon binary. Retry transient upstream errors.
    installed=0
    for _ in 1 2 3 4 5; do
        if timeout 60 runuser -u "$user" -- "${vars[@]}" GETWAD_DOWNLOAD_BASE="$release_url" \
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
        pipe) grep -F "Installing from $url/download/v$version/" "$scratch/$mode.log" >/dev/null ;;
    esac
    if [[ "$mode" != checkout ]]; then cmp "$scratch/release/getwad" "$data/bin/getwad"; fi
    crontab -u "$user" -l >"$scratch/crontab"
    grep -F "$userbin/zserv_manager.sh daemon start" "$scratch/crontab" >/dev/null
    printf 'ok  %s installs core files and leaves WAD and web deployment to runtime or the operator\n' "$mode"
done

# Even with a valid manager, a damaged last asset must stop a fresh archive
# installation before creating a manager, settings or crontab entries.
printf '\ncorrupted\n' >>"$scratch/src/getwad.ini"
if runuser -u "$user" -- env HOME="$scratch/home" INSTALL_DIR="$scratch/home/bad/data" \
    USERBIN="$scratch/home/bad/userbin" GETWAD_DOWNLOAD_BASE=http://127.0.0.1:1 \
    "$scratch/src/zserv_manager_install.sh" >"$scratch/bad.log" 2>&1; then
    echo 'Unexpected success with a damaged archive' >&2
    exit 1
fi
grep -Fq 'SHA256 mismatch: getwad.ini' "$scratch/bad.log"
test ! -e "$scratch/home/bad"
crontab -u "$user" -l | cmp - "$scratch/crontab"
printf 'ok  a corrupt archive is rejected before installation or crontab changes\n'

# Simulate transport failures at the curl boundary; all successful transfers
# still use the real curl against the staged release over loopback.
real_curl="$(command -v curl)"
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
    recover:SHA256SUMS)
        if [[ "$(grep -cx 'curl SHA256SUMS' "$CLIENT_LOG")" == 1 ]]; then exit 35; fi
        ;;
    recover:coop.rsp)
        if [[ "$(grep -cx 'curl coop.rsp' "$CLIENT_LOG")" -lt 3 ]]; then exit 35; fi
        ;;
    partial:coop.rsp) printf 'incomplete response\n' >"$dest"; exit 18 ;;
    corrupt:coop.rsp|getwad:getwad) printf 'bad content\n' >"$dest"; exit 0 ;;
    certificate:coop.rsp) exit 60 ;;
    missing:coop.rsp) args[-1]="${url%/*}/not-found.rsp" ;;
esac
exec "$REAL_CURL" "${args[@]}"
SH
chmod 755 "$scratch/clients/curl"

data="$scratch/home/pipe/data"
userbin="$scratch/home/pipe/userbin"
client_log="$scratch/home/client.log"
installer="$scratch/release/zserv_manager_install.sh"
run_transport() {
    rm -f -- "$client_log"
    timeout 60 runuser -u "$user" -- env HOME="$scratch/home" INSTALL_DIR="$data" USERBIN="$userbin" \
        TMPDIR="$scratch/home" GETWAD_DOWNLOAD_BASE="$url/download" PATH="$scratch/clients:$PATH" \
        REAL_CURL="$real_curl" CLIENT_LOG="$client_log" TRANSPORT_CASE="$1" \
        bash -s -- "${@:2}" <"$installer" >>"$scratch/transport.log" 2>&1
}
run_transport normal
test "$(cat "$client_log")" = 'curl SHA256SUMS'
printf 'ok  reinstall fetches only the pinned manifest when all files match\n'
coop_rsp="$data/cfg/coop/coop.rsp"
rm -- "$coop_rsp"
run_transport recover
test "$(grep -cx 'curl SHA256SUMS' "$client_log")" = 2
test "$(grep -cx 'curl coop.rsp' "$client_log")" = 3
cmp "$scratch/release/coop.rsp" "$coop_rsp"
printf 'ok  curl retries TLS failures for the manifest and missing sample\n'

for failure in partial certificate missing corrupt; do
    rm -f -- "$coop_rsp"
    if run_transport "$failure"; then
        printf 'Unexpected success in %s transport case\n' "$failure" >&2
        exit 1
    fi
    test ! -e "$coop_rsp"
    test -z "$(find "$scratch/home" -name 'zserv-install.*' -print -quit)"
    if [[ "$failure" == partial ]]; then
        test "$(grep -cx 'curl coop.rsp' "$client_log")" = 3
    else
        test "$(grep -cx 'curl coop.rsp' "$client_log")" = 1
    fi
done
run_transport normal
cmp "$scratch/release/coop.rsp" "$coop_rsp"
printf 'ok  partial and corrupt files are discarded, certificate errors and HTTP 404 fail immediately\n'

# Use the freshly built checkout binary and a local config so replacing either
# with the release file would be detectable even before the version changes.
cp -- "$scratch/home/checkout/data/bin/getwad" "$scratch/installed-getwad"
runuser -u "$user" -- cp -- "$scratch/home/checkout/data/bin/getwad" "$data/bin/getwad"
printf '\n; operator setting\n' >>"$data/bin/getwad.ini"
cp -- "$data/bin/getwad.ini" "$scratch/installed-getwad.ini"
printf '\n# Local customization\n' >>"$userbin/zserv_manager.sh"
cp -- "$userbin/zserv_manager.sh" "$scratch/installed-manager"
if run_transport getwad --force; then
    printf 'Unexpected success in GetWAD transport case\n' >&2
    exit 1
fi
cmp "$scratch/installed-manager" "$userbin/zserv_manager.sh"
grep -qx 'curl getwad' "$client_log"
cmp "$scratch/installed-getwad" "$data/bin/getwad"
cmp "$scratch/installed-getwad.ini" "$data/bin/getwad.ini"
cmp "$scratch/release/getwad.version" "$data/bin/getwad.version"
test -z "$(find "$scratch/home" -maxdepth 1 -name 'zserv-install.*' -print -quit)"
printf 'ok  a failed GetWAD hash check preserves the manager and all GetWAD files\n'
if run_transport normal; then exit 1; fi
cmp "$scratch/installed-manager" "$userbin/zserv_manager.sh"
run_transport normal --force
cmp "$scratch/release/zserv_manager.sh" "$userbin/zserv_manager.sh"
cmp "$scratch/installed-manager" "$userbin/zserv_manager.sh.$version"
cmp "$scratch/release/getwad" "$data/bin/getwad"
cmp "$scratch/installed-getwad.ini" "$data/bin/getwad.ini"
test "$(cat "$client_log")" = $'curl SHA256SUMS\ncurl zserv_manager.sh\ncurl getwad'
printf 'ok  force repairs changed executables while preserving local GetWAD settings\n'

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

check_idle_status() {
    local servers daemon
    servers="$("${first_start[@]}" status 2>&1)"
    daemon="$("${first_start[@]}" daemon status 2>&1)"
    if [[ -s "$data/run/activity" || "$servers" != '📊 Server status:'$'\n'* ||
          "$daemon" != "🟢 Daemon running (pid $(<"$data/run/manager.pid"))"$'\n'"$servers" ]] ||
        ! grep -Fxq "  $1" <<<"$servers"; then
        printf 'Expected idle daemon and server row %s\n%s\n%s\n' "$1" "$servers" "$daemon" >&2
        return 1
    fi
}

runuser -u "$user" -- sed -i "s/^-port .*/-port $example_port/" "$data/cfg/example/example.rsp"
runuser -u "$user" -- sed -i "s/^-port .*/-port $coop_port/" "$data/cfg/coop/coop.rsp"
# A daemon killed mid-start can leave its last activity behind.
printf 'Starting coop\n' | runuser -u "$user" -- tee "$data/run/activity" >/dev/null
"${first_start[@]}" daemon start
check_idle_status "⚪ disabled (nostart)  coop  $coop_port"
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

# Hold the WAD lock so both status commands see the same in-progress start.
runuser -u "$user" -- touch "$data/wads/.zserv-wad.lock"
exec 5>>"$data/wads/.zserv-wad.lock"
flock 5
"${first_start[@]}" enable coop 5>&-
test ! -e "$data/cfg/coop/nostart"
test -f "$data/cfg/example/nostart"
for _ in {1..50}; do
    [[ ! -s "$data/run/activity" ]] || break
    sleep 0.1
done
progress="$("${first_start[@]}" status 2>&1)"
grep -q '^⏳ ' <<<"$progress"
grep -Fxq "  ⏳ downloading wads  coop  $coop_port" <<<"$progress"
busy="$(timeout 5 "${first_start[@]}" daemon status 2>&1)"
[[ "$busy" == "🟢 Daemon running (pid $(<"$data/run/manager.pid"))"$'\n'"$progress" ]]
flock -u 5
exec 5>&-
# The first start fetches FreeDoom from upstream; later starts use the cache.
wait_running coop "$coop_port" 300 'map01: MAP01'
check_idle_status "🟢 running (tmux)  coop  $coop_port"
printf 'ok  both status commands show WAD progress and clear it after automatic startup\n'
# Clients can inherit file descriptors also used by the daemon for logging.
"${first_start[@]}" getwads coop 3>/dev/null
check_idle_status "🟢 running (tmux)  coop  $coop_port"
printf 'ok  a separate getwads client leaves daemon activity alone\n'
grep -Fx '0.12.1' "$data/wads/.freedoom2.wad.version" >/dev/null
test ! -e "$data/wads/.zserv-wad-download"
printf 'ok  enable coop starts the daemon, fetches FreeDoom 0.12.1 on first launch, and loads MAP01\n'

# Exercise a genuine self-replacement with the running daemon and server intact.
old_pid="$(cat "$data/run/manager.pid")"
game_pid="$(runuser -u "$user" -- tmux list-panes -t coop: -F '#{pane_pid}')"
runuser -u "$user" -- sed -i 's/^MANAGER_VERSION=.*/MANAGER_VERSION="0.0.1"/' "$userbin/zserv_manager.sh"
upgrade=(runuser -u "$user" -- env HOME="$scratch/home" INSTALL_DIR="$data" USERBIN="$userbin"
    SESSION_TYPE=tmux WEB=0 DAEMON_INTERVAL=1 GETWAD_API="$url/api" GETWAD_DOWNLOAD_BASE="$url/download"
    LATEST_BASE=http://127.0.0.1:1 "$userbin/zserv_manager.sh" update-self)
timeout 45 "${upgrade[@]}"
new_pid="$(cat "$data/run/manager.pid")"
test "$new_pid" != "$old_pid"
cmp "$scratch/release/zserv_manager.sh" "$userbin/zserv_manager.sh"
grep -qx 'MANAGER_VERSION="0.0.1"' "$userbin/zserv_manager.sh.0.0.1"
timeout 45 "${upgrade[@]}"
test "$(cat "$data/run/manager.pid")" = "$new_pid"
test "$(runuser -u "$user" -- tmux list-panes -t coop: -F '#{pane_pid}')" = "$game_pid"
wait_running coop "$coop_port" 15 'map01: MAP01'
printf 'ok  self-update restarts only a changed manager version and keeps the live coop process\n'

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
check_idle_status "🟢 running (tmux)  coop  $coop_port"
"${first_start[@]}" start example
wait_running example "$example_port" 15 'map01: MAP01'
check_idle_status "🟢 running (tmux)  example  $example_port"
printf 'ok  watchdog and explicit starts leave no global activity\n'
printf 'ok  enable --all preserves stopped; start resumes an explicitly stopped server\n'

timeout 60 runuser -u "$user" -- env HOME="$scratch/home" INSTALL_DIR="$data" USERBIN="$userbin" \
    GETWAD_DOWNLOAD_BASE=http://127.0.0.1:1 "$root/src/zserv_manager_install.sh" >>"$scratch/checkout.log" 2>&1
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