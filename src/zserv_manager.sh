#!/usr/bin/env bash
#
# Change this before tagging a release. The tag must be v<this number>.
MANAGER_VERSION="1.1.35"
#
# ZDaemon unified server manager and watchdog.
# Keeps servers running, updates itself, updates zserv, and rotates logs.
# First install is zserv_manager_install.sh, not this file.
#
# Originally based on the ZDaemon server invocation script with auto-recovery,
# crash logging, and an upper crash limit.
#
# The original ZDaemon invocation script (2003) is Copyright (C) The ZDaemon Team.
# This manager is Copyright (C) 2015, 2025-2026 doctor[iddqd] / The IDDQD Team
# and is released under the MIT license in LICENSE.
#
# Wad lookup uses GetWAD 2.9, Copyright (C) 2003-2023 Hippocrates Sendoukas,
# which keeps its own license (src/getwad/COPYING).
#
# Each server lives in its own directory under $INSTALL_DIR/cfg/<name>/.
# ZDaemon cannot run two instances from the same directory.

# BEGIN installation helpers
# Shared by the checkout installer and both standalone release commands.
INSTALL_DIR="${INSTALL_DIR:-${HOME}/zserv-hosting}"
USERBIN="${USERBIN:-${HOME}/bin}"
BINDIR="${BINDIR:-${INSTALL_DIR}/bin}"
CFGDIR="${CFGDIR:-${INSTALL_DIR}/cfg}"
WADDIR="${WADDIR:-${INSTALL_DIR}/wads}"
LOGDIR="${LOGDIR:-${INSTALL_DIR}/logs}"
RUNDIR="${RUNDIR:-${INSTALL_DIR}/run}"
DAEMON_SOCK="${RUNDIR}/manager.sock"
DAEMON_PID="${RUNDIR}/manager.pid"
ZSERV_BIN="${ZSERV_BIN:-${BINDIR}/zserv}"
GETWAD_BIN="${GETWAD_BIN:-${BINDIR}/getwad}"
GETWAD_REPO="${GETWAD_REPO:-drkop/zserv-hosting}"
MANAGER_NAME="zserv_manager.sh"
INSTALLER_NAME="zserv_manager_install.sh"

need_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
    done
}

manager_path() {
    printf '%s/%s\n' "$USERBIN" "$MANAGER_NAME"
}

manager_version_of() {
    local file="$1" found
    [[ -f "$file" ]] || return 1
    found="$(grep -m1 -E '^MANAGER_VERSION=' "$file" | cut -d= -f2- | tr -d "'\"[:space:]")" || return 1
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found"
}

version_gt() {
    local winner
    [[ -n "$1" && -n "$2" && "$1" != "$2" ]] || return 1
    winner="$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" || return 1
    [[ "$winner" == "$1" ]]
}

sha256_file() {
    sha256sum <"$1" | awk '{print $1}'
}

# Only replace a missing or stock search list. A release can also recognize
# its own digest when the operator has already installed that exact file.
getwad_ini_is_local() {
    local ini="$1" saved="$2" expected="${3:-}" actual
    [[ -L "$ini" ]] && return 0
    [[ -s "$ini" ]] || return 1
    actual="$(sha256_file "$ini")" || return 0
    [[ "$actual" != "$saved" && "$actual" != "$expected" ]]
}

# Check the PID without waiting on the socket during a WAD download.
daemon_pid() {
    local pid
    [[ -f "$DAEMON_PID" ]] || return 1
    pid="$(tr -d '[:space:]' 2>/dev/null <"$DAEMON_PID")" || return 1
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s\n' "$pid"
}

pid_is_alive() {
    local pid="$1" state
    [[ "$pid" =~ ^[1-9][0-9]*$ && -r "/proc/$pid/stat" ]] || return 1
    state="$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null)" || return 1
    [[ -n "$state" && "$state" != Z ]]
}

daemon_pid_alive() {
    local pid
    pid="$(daemon_pid)" || return 1
    pid_is_alive "$pid"
}

# A busy daemon cannot answer noop. Require its socket as well as a live PID
# so a leftover pid file alone cannot trigger a restart after an upgrade.
daemon_present() {
    [[ -S "$DAEMON_SOCK" ]] && daemon_pid_alive
}

# Use the newly installed script for both operations. The running process
# still has the previous code, and the installer may be reading from stdin.
restart_daemon_if_version_changed() {
    local target="$1" previous="$2" now
    [[ -n "$previous" && "$previous" != - ]] || return 0
    now="$(manager_version_of "$target")" || return 1
    [[ "$previous" != "$now" ]] || return 0
    daemon_present || return 0
    info "🔁 Restarting daemon ($previous → $now)"
    INSTALL_DIR="$INSTALL_DIR" USERBIN="$USERBIN" "$target" daemon restart
}
# END installation helpers

# The checkout installer imports only the definitions above, without running
# the manager, changing the caller's shell options or replacing its traps.
if (return 0 2>/dev/null); then return 0; fi

set -euo pipefail
umask 077

# Web slots and HTTP listener. Set WEB=1 to start the page with the daemon.
# Use a literal bind address. Non-loopback binds require trusted peer IPs or
# CIDRs in WEB_ALLOWED_NETWORKS. Separate multiple entries with commas.
WEB="${WEB:-0}"
WEB_BIND="${WEB_BIND:-127.0.0.1}"
WEB_PORT="${WEB_PORT:-8092}"
WEB_ALLOWED_NETWORKS="${WEB_ALLOWED_NETWORKS:-}"
WEB_ALLOWED_HOSTS="${WEB_ALLOWED_HOSTS:-}"
WEB_TIMEOUT="${WEB_TIMEOUT:-15}"
WEB_MAX_CLIENTS="${WEB_MAX_CLIENTS:-64}"
WEB_CAPTCHA_TTL="${WEB_CAPTCHA_TTL:-300}"
WEB_CFG="${WEB_CFG:-${INSTALL_DIR}/web-cfg}"
WEBDIR="${WEBDIR:-${INSTALL_DIR}/run/web}"

# Server supervision. An empty SESSION_TYPE selects tmux or screen.
SESSION_TYPE="${SESSION_TYPE:-}"
MAXCRASH="${MAXCRASH:-10}"
RESTART_DELAY="${RESTART_DELAY:-10}"
DAEMON_INTERVAL="${DAEMON_INTERVAL:-5}"
CONFIG_SETTLE="${CONFIG_SETTLE:-3}"
DAEMON_REPLY_TIMEOUT="${DAEMON_REPLY_TIMEOUT:-60}"
LOG_DEBUG="${LOG_DEBUG:-0}"

# Update sources and WAD downloads.
ZSERV_DOWNLOADS_URL="${ZSERV_DOWNLOADS_URL:-https://www.zdaemon.org/?CMD=downloads}"
LATEST_BASE="${LATEST_BASE:-https://github.com/${GETWAD_REPO}/releases/latest/download}"
if [[ -n "${RELEASE_PRIMARY_BASE:-}" ]]; then LATEST_BASE="${RELEASE_PRIMARY_BASE%/}/latest"; fi
FREEDOOM_VERSION="${FREEDOOM_VERSION:-0.12.1}"
FREEDOOM_URL="${FREEDOOM_URL:-https://github.com/freedoom/freedoom/releases/download/v${FREEDOOM_VERSION}/freedoom-${FREEDOOM_VERSION}.zip}"
BLASPHEMER_VERSION="${BLASPHEMER_VERSION:-0.1.8}"
BLASPHEMER_URL="${BLASPHEMER_URL:-https://github.com/Blasphemer/blasphemer/releases/download/v${BLASPHEMER_VERSION}/blasphem-${BLASPHEMER_VERSION}.zip}"

# Directories and half-written files a download must not leave behind.
# The in-memory list is what this process removes on EXIT. The same paths are
# appended to run/cleanup the moment they are created, because a KILL of the
# process group does not run the trap. daemon stop reads that file after the
# group is dead and removes whatever the trap did not. A client command such
# as status never writes the file, so its EXIT trap cannot delete a download
# the daemon still has open.
CLEANUP_PATHS=()
# A client update has its own temporary directory. A concurrent daemon stop
# must not remove it through the daemon's shared cleanup list.
RELEASE_STAGE=""

cleanup_list_file() {
    printf '%s\n' "${RUNDIR}/cleanup"
}

cleanup_register_path() {
    local path="$1"
    [[ -n "${RUNDIR:-}" && -n "$path" ]] || return 0
    CLEANUP_PATHS+=("$path")
    mkdir -p "$RUNDIR"
    printf '%s\n' "$path" >> "$(cleanup_list_file)"
}

cleanup_persist_drop() {
    local drop="$1" file tmp line
    [[ -n "${RUNDIR:-}" && -n "$drop" ]] || return 0
    file="$(cleanup_list_file)"
    [[ -f "$file" ]] || return 0
    tmp="$(mktemp "${TMPDIR:-/tmp}/zserv-cleanup.XXXXXX")"
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == "$drop" ]] && continue
        [[ -n "$line" ]] || continue
        printf '%s\n' "$line"
    done <"$file" >"$tmp"
    mv -f -- "$tmp" "$file"
}

# Remove one recorded path. A directory goes with its contents. A file is
# unlinked. Anything else is ignored.
cleanup_remove_path() {
    local path="$1"
    [[ -n "$path" ]] || return 0
    if [[ -d "$path" && ! -L "$path" ]]; then
        rm -rf -- "$path" 2>/dev/null || true
    else
        rm -f -- "$path" 2>/dev/null || true
    fi
}

cleanup_run() {
    local item
    if [[ -n "$RELEASE_STAGE" ]]; then
        cleanup_remove_path "$RELEASE_STAGE"
        RELEASE_STAGE=""
    fi
    for item in "${CLEANUP_PATHS[@]+"${CLEANUP_PATHS[@]}"}"; do
        cleanup_remove_path "$item"
        cleanup_persist_drop "$item"
    done
    CLEANUP_PATHS=()
}

# What a killed daemon could not remove itself from run/cleanup.
# Called only after that daemon's process group is gone.
cleanup_abandoned() {
    local file line
    if [[ -n "${RUNDIR:-}" ]]; then
        file="$(cleanup_list_file)"
        if [[ -f "$file" ]]; then
            while IFS= read -r line || [[ -n "$line" ]]; do
                cleanup_remove_path "$line"
            done <"$file"
            rm -f -- "$file"
        fi
    fi
    clean_wad_downloads || true
}

on_exit_cleanup() {
    trap '' EXIT INT TERM
    cleanup_run
}

on_signal_cleanup() {
    trap '' EXIT INT TERM
    cleanup_run
    # The normal path removes these after the loop. A signal never gets there.
    if [[ "${DAEMON_LEADER:-}" == 1 && -f "$DAEMON_PID" ]] &&
        [[ "$(<"$DAEMON_PID")" == "$BASHPID" ]]; then
        rm -f -- "$DAEMON_SOCK" "$DAEMON_PID" \
            "${RUNDIR}/daemon.to" "${RUNDIR}/daemon.from" \
            "${RUNDIR}/daemon.lock" "${RUNDIR}/activity" 2>/dev/null || true
    fi
    exit 143
}

trap on_exit_cleanup EXIT
trap on_signal_cleanup INT TERM

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

die() {
    log "❌ $*"
    exit 1
}

# One clock for every line. The same line is what cron appends. debug is the
# "nothing changed" chatter, off unless LOG_DEBUG=1.
log() {
    printf '[%s] %s\n' "$(date '+%F %T')" "$*" >&2
}

info() {
    log "$@"
}

debug() {
    [[ "${LOG_DEBUG:-0}" == "1" ]] || return 0
    log "$@"
}

self_path() {
    # $0 is a file for a normal run, for bash <(curl ...), and for the
    # mktemp pipe. realpath cannot see another process's /proc/<pid>/fd.
    if [[ -f "$0" ]]; then
        printf '%s\n' "$0"
        return 0
    fi
    realpath "$0"
}

# Directory names become tmux/screen session names. Keep them boring.
validate_server_name() {
    local name="$1"
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

server_enabled() {
    local name="$1"
    local cfgdir="${CFGDIR}/${name}"
    server_wants_down "$name" && return 1
    [[ -f "${cfgdir}/${name}.cfg" && -f "${cfgdir}/${name}.rsp" ]]
}

# Operator intent. "stopped" records an explicit stop; "nostart" disables
# the server. Either keeps the daemon from bringing the server back.
server_wants_down() {
    local name="$1"
    local cfgdir="${CFGDIR}/${name}"
    [[ -e "${cfgdir}/nostart" || -e "${cfgdir}/stopped" ]]
}

mark_stopped() {
    local name="$1"
    mkdir -p "${CFGDIR}/${name}"
    : >"${CFGDIR}/${name}/stopped"
}

clear_stopped() {
    local name="$1"
    rm -f -- "${CFGDIR}/${name}/stopped"
}

# cfg, rsp, and the two intent files. A change restarts that server only.
server_fingerprint() {
    local name="$1"
    local cfgdir="${CFGDIR}/${name}"
    local cfg="${cfgdir}/${name}.cfg"
    local rsp="${cfgdir}/${name}.rsp"
    local sum=""
    if [[ -f "$cfg" ]]; then
        sum+="$(checksum_file "$cfg")"
    fi
    sum+="|"
    if [[ -f "$rsp" ]]; then
        sum+="$(checksum_file "$rsp")"
    fi
    if [[ -e "${cfgdir}/nostart" ]]; then
        sum+="|nostart"
    fi
    if [[ -e "${cfgdir}/stopped" ]]; then
        sum+="|stopped"
    fi
    printf '%s\n' "$sum"
}

# Newest mtime among the files a fingerprint covers. The daemon waits until
# this is CONFIG_SETTLE seconds old before acting on a new fingerprint.
server_config_mtime() {
    local name="$1"
    local cfgdir="${CFGDIR}/${name}"
    local newest=0 m f
    for f in "${cfgdir}/${name}.cfg" "${cfgdir}/${name}.rsp" "${cfgdir}/nostart" "${cfgdir}/stopped"; do
        [[ -e "$f" ]] || continue
        m="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
        (( m > newest )) && newest="$m"
    done
    printf '%s\n' "$newest"
}

detect_session_type() {
    if [[ -n "${SESSION_TYPE:-}" ]]; then
        case "$SESSION_TYPE" in
            tmux|screen) ;;
            *) die "SESSION_TYPE must be 'tmux' or 'screen' (got: ${SESSION_TYPE})" ;;
        esac
        command -v "$SESSION_TYPE" >/dev/null 2>&1 || die "${SESSION_TYPE} is not installed"
        return 0
    fi
    if command -v tmux >/dev/null 2>&1; then
        SESSION_TYPE="tmux"
    elif command -v screen >/dev/null 2>&1; then
        SESSION_TYPE="screen"
    else
        return 1
    fi
}

require_session() {
    detect_session_type || die "Neither tmux nor screen is installed. Install one, then retry."
}

require_layout() {
    [[ -d "$CFGDIR" ]] || die "Config directory not found: ${CFGDIR}. Run ${INSTALLER_NAME} first."
    [[ -x "$ZSERV_BIN" ]] || die "zserv binary not found: ${ZSERV_BIN}. Run: $0 update"
}

i386_loader_present() {
    [[ -e /lib/ld-linux.so.2 || -e /usr/lib/ld-linux.so.2 || -e /lib32/ld-linux.so.2 ]]
}

print_install_hints() {
    local id="$1"
    case "$id" in
        debian|ubuntu|linuxmint|pop|elementary|kali|raspbian)
            cat <<'EOF' >&2
   Debian family (Debian, Ubuntu, Mint, Pop, Kali):
     sudo apt-get update
     sudo apt-get install tmux curl unzip tar binutils cron gzip python3 util-linux iproute2
     sudo dpkg --add-architecture i386
     sudo apt-get update
     sudo apt-get install libc6-i386 libstdc++6:i386
EOF
            ;;
        fedora|rhel|centos|rocky|almalinux|ol)
            cat <<'EOF' >&2
   RHEL family (Fedora, RHEL, CentOS, Rocky, Alma):
     sudo dnf install tmux curl unzip tar binutils cronie gzip python3 util-linux iproute
     sudo dnf install glibc.i686 libstdc++.i686
EOF
            ;;
        arch|manjaro|endeavouros|garuda)
            cat <<'EOF' >&2
   Arch family:
     sudo pacman -S tmux curl unzip tar binutils cronie gzip python util-linux iproute2
   Enable [multilib] in /etc/pacman.conf, then:
     sudo pacman -S lib32-glibc lib32-gcc-libs
EOF
            ;;
        gentoo)
            cat <<'EOF' >&2
   Gentoo:
     sudo emerge --ask app-misc/tmux net-misc/curl app-arch/unzip app-arch/tar sys-devel/binutils sys-process/cronie app-arch/gzip dev-lang/python sys-apps/util-linux sys-apps/iproute2
     # ABI_X86="32 64" must be set for sys-libs/glibc and sys-devel/gcc
     sudo emerge --ask sys-libs/glibc sys-devel/gcc
EOF
            ;;
        opensuse*|sles|sled)
            cat <<'EOF' >&2
   openSUSE:
     sudo zypper install tmux curl unzip tar binutils cron gzip python3 util-linux iproute2
     sudo zypper install glibc-32bit libstdc++6-32bit
EOF
            ;;
        *)
            cat <<'EOF' >&2
   This distribution was not recognized. Install tmux (or screen), curl,
   unzip, tar, strings, crontab, flock, gzip, python3, ss, and the 32-bit
   glibc dynamic linker. The linker must be /lib/ld-linux.so.2 afterwards.
EOF
            ;;
    esac
}

# One readiness pass for everything the manager and zserv need.
# help is the only command that skips it.
require_system() {
    local -a missing=()
    local tool id="(os-release not found)"
    for tool in curl tar unzip strings crontab flock gzip install python3 setsid; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    if ! command -v tmux >/dev/null 2>&1 && ! command -v screen >/dev/null 2>&1; then
        missing+=("tmux or screen")
    fi
    i386_loader_present || missing+=("32-bit loader /lib/ld-linux.so.2")
    ((${#missing[@]} == 0)) && return 0

    [[ -r /etc/os-release ]] && id="$(. /etc/os-release && printf '%s' "${ID:-unknown}")"
    log "❌ This system is not ready to run zserv-hosting."
    log "   Missing: ${missing[*]}"
    log ""
    print_install_hints "$id"
    exit 1
}

checksum_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256_file "$1"
    else
        md5sum "$1" | awk '{print $1}'
    fi
}

# Held for the life of the daemon. A second daemon exits instead of
# starting its own copy of every server.
daemon_lock_acquire() {
    local lockfile="${RUNDIR}/daemon.lock"
    mkdir -p "$RUNDIR"
    exec 8>"$lockfile"
    if command -v flock >/dev/null 2>&1; then
        flock -n 8 || return 1
    fi
}

list_server_names() {
    local cfgdir name
    [[ -d "$CFGDIR" ]] || return 0
    shopt -s nullglob
    for cfgdir in "${CFGDIR}"/*/; do
        name="${cfgdir%/}"
        name="${name##*/}"
        validate_server_name "$name" || continue
        printf '%s\n' "$name"
    done
    shopt -u nullglob
}

# Match the entire name after the PID literally, including dots. A zombie
# window still occupies its name, even if it has no live zserv child.
screen_session_pid() {
    screen -ls 2>/dev/null | awk -v name="$1" '
        $1 ~ /^[0-9]+\./ && substr($1, index($1, ".") + 1) == name && !found {
            print substr($1, 1, index($1, ".") - 1)
            found = 1
        }
        END { exit !found }
    '
}

session_exists() {
    local name="$1"
    case "$SESSION_TYPE" in
        tmux)
            tmux has-session -t "=$name" 2>/dev/null
            ;;
        screen) screen_session_pid "$name" >/dev/null ;;
    esac
}

# The window can outlive zserv: tmux remain-on-exit and screen zombie keep
# it so the console is still readable. That window is not a running server.
session_running() {
    local name="$1" pane_dead pid cmd
    case "$SESSION_TYPE" in
        tmux)
            session_exists "$name" || return 1
            pane_dead="$(tmux list-panes -t "=$name" -F '#{pane_dead}' 2>/dev/null | head -n 1 || true)"
            [[ "$pane_dead" == "0" ]]
            ;;
        screen)
            pid="$(screen_session_pid "$name")" || return 1
            cmd="$(ps -o comm= --ppid "$pid" 2>/dev/null | head -n 1 || true)"
            [[ "$cmd" == "zserv" || "$cmd" == "launcher.sh" ]]
            ;;
    esac
}

kill_session() {
    case "$SESSION_TYPE" in
        tmux) tmux kill-session -t "=$1" ;;
        screen) screen -S "$1" -X quit ;;
    esac
}

kill_session_if_any() {
    session_exists "$1" || return 0
    kill_session "$1" 2>/dev/null || true
}

# The Linux zserv build is i386. Read the version embedded in the file so
# updates still work on a 64-bit host that cannot execute the binary yet.
zserv_version_of() {
    local bin="$1" found
    [[ -f "$bin" ]] || return 1
    found="$(strings "$bin" 2>/dev/null | grep -Eo 'ZServ/[0-9]+\.[0-9]+\.[0-9]+' || true)"
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found" | head -n 1 | cut -d/ -f2
}

# ---------------------------------------------------------------------------
# Launchers
# ---------------------------------------------------------------------------

write_launcher() {
    local name="$1"
    local fetch_again='"$manager" getwads "$name" || true'
    [[ "${2:-}" != web ]] || fetch_again=':'
    local cfgdir="${CFGDIR}/${name}"
    local launcher="${cfgdir}/launcher.sh"
    local rspfile="${cfgdir}/${name}.rsp"
    local manager
    manager="$(self_path)"

    # Paths are interpolated now. Runtime values stay escaped.
    cat >"$launcher" <<EOF
#!/usr/bin/env bash
# Generated by zserv_manager.sh. Rewritten on each start.
# Drop nounset inherited from the manager. The assignments below are the
# first use of these names, and an inherited set -u exits before them.
set +u
set -u
name=$(printf '%q' "$name")
cfgdir=$(printf '%q' "$cfgdir")
rspfile=$(printf '%q' "$rspfile")
zserv=$(printf '%q' "$ZSERV_BIN")
waddir=$(printf '%q' "$WADDIR")
manager=$(printf '%q' "$manager")
maxcrash=${MAXCRASH}
delay=${RESTART_DELAY}
crashlog="\${cfgdir}/log/crash.log"
crashcount=0

mkdir -p "\${cfgdir}/log"
cd "\$cfgdir" || exit 1
ulimit -c 0

# -iwad, -file and optional_wads are already in waddir. The manager
# refused this session otherwise. getwads here only refreshes the summary.
# Its own lines already carry the time. A quiet getwads adds nothing here.
${fetch_again}

# exec, not a child. The i386 zserv console attaches to the pty only when
# zserv itself is the tmux/screen process. A shell that waits on it keeps the
# pane and the console never shows. A crash ends the process; the daemon
# opens a new session. That is the restart. One line, in crash.log only:
# the daemon log already recorded the start.
printf '[%s] starting\n' "\$(date '+%F %T')" >>"\$crashlog"
exec "\$zserv" -waddir "\$waddir" @"\$rspfile"
EOF
    chmod 700 "$launcher"
    printf '%s\n' "$launcher"
}

# Read the requested RSP switches in file order. Split without expanding
# wildcards against the manager's working directory. Attached values take
# one word, while a separate -file consumes names up to the next switch.
rsp_values() {
    local rsp="$CFGDIR/$1/$1.rsp" line token option active=""
    local -a words
    shift
    [[ -f "$rsp" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line%%//*}"
        IFS=$' \t\r' read -r -a words <<<"$line"
        for token in "${words[@]+"${words[@]}"}"; do
            token="${token%\"}"
            token="${token#\"}"
            if [[ "$token" == -* || "$token" == +* ]]; then
                active=""
                for option in "$@"; do
                    [[ "$token" == "$option"* ]] || continue
                    if [[ "$token" == "$option" ]]; then
                        active="$option"
                    else
                        printf '%s\n' "${token#"$option"}"
                    fi
                    break
                done
            elif [[ -n "$active" ]]; then
                printf '%s\n' "$token"
                [[ "$active" == -file ]] || active=""
            fi
        done
        [[ "$active" == -port ]] || active=""
    done <"$rsp"
}

server_port() {
    local port
    port="$(rsp_values "$1" -port | tail -n 1)" || return 1
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    (( port >= 1 && port <= 65535 )) || return 1
    printf '%s\n' "$port"
}

# zserv serves the game on UDP and its wad/demo pages on TCP, both on -port.
port_is_free() {
    local port="$1" proto
    for proto in tcp udp; do
        if ss -H -l -n "-${proto:0:1}" "sport = :${port}" 2>/dev/null | grep -q .; then
            return 1
        fi
    done
}

check_server_port() {
    local name="$1" port
    if ! command -v ss >/dev/null 2>&1; then
        log "❌ ss is not installed (package iproute2). Cannot check whether the server port is free."
    elif ! port="$(server_port "$name")"; then
        log "❌ Server ${name} has no valid -port in ${name}.rsp"
    elif ! port_is_free "$port"; then
        log "❌ TCP or UDP port ${port} is already in use. ${name} was not started."
    else
        debug "✅ Port ${port} is free for ${name}"
        return 0
    fi
    return 1
}

run_server() {
    local name="$1"
    local launcher

    validate_server_name "$name" || { log "❌ Refusing unsafe server name: ${name}"; return 1; }
    server_enabled "$name" || { log "❌ Server '${name}' is missing files or has nostart"; return 1; }
    [[ -x "$ZSERV_BIN" ]] || { log "❌ zserv binary is not executable: ${ZSERV_BIN}"; return 1; }
    # Every name the config asks for has to be on disk before the session
    # exists. optional_wads is optional for a client, not for this server:
    # it was listed because the server is going to use it.
    set_server_state "$name" "⏳ downloading wads"
    set_activity "Downloading wads for ${name}"
    ensure_wads_for "$name" || true
    # End WAD progress here for both watchdog and requested starts. From
    # this point on the server's own row describes the launch or failure.
    clear_activity
    # A disable can arrive while a download is in progress.
    if ! server_enabled "$name"; then
        clear_server_state "$name"
        return 1
    fi
    if ! required_wads_ready "$name"; then
        set_server_state "$name" "🔴 wads not found"
        log "❌ ${name} was not started. -iwad, -file and optional_wads are not all in ${WADDIR}."
        return 1
    fi
    if ! check_server_port "$name"; then
        set_server_state "$name" "🔴 port unavailable"
        return 1
    fi
    set_server_state "$name" "⏳ starting"

    mkdir -p "${CFGDIR}/${name}/log"
    launcher="$(write_launcher "$name" "${2:-}")" || return 1
    set_server_state "$name" "🟢 started"
    daemon_log "started ${name}"

    case "$SESSION_TYPE" in
        tmux)
            # remain-on-exit keeps the pane after zserv (now the pane process
            # via exec) exits, so the console is still there to read.
            # fd 9 holds the web slot lock, fd 8 the daemon lock.
            # Close both before tmux runs. A redirect on the tmux command
            # itself is too late when that client is the tmux server: the
            # session already inherited the lock, and the next daemon start
            # reports it as busy.
            (
                exec 8>&- 9>&-
                tmux new-session -d -s "$name" -- "$launcher"
            ) || return 1
            tmux set-option -t "$name" remain-on-exit on
            ;;
        screen)
            # zombie: the window stays, showing zserv's last screen, until quit.
            (
                exec 8>&- 9>&-
                screen -dmS "$name" "$launcher"
            ) || return 1
            screen -S "$name" -X zombie fe
            ;;
    esac
}

# One server, or every directory when the selector is --all.
# A directory may itself be named "all". The flag, not the directory, means
# every server. An unknown name is an error.
resolve_server_selector() {
    local selector="${1:-}"
    if [[ -z "$selector" ]]; then
        log "❌ Name the server, or pass --all. Run: $0 help"
        return 1
    fi
    if [[ "$selector" == "--all" ]]; then
        list_server_names
        return 0
    fi
    if ! validate_server_name "$selector"; then
        log "❌ Refusing unsafe server name: ${selector}"
        return 1
    fi
    if [[ ! -d "$CFGDIR/$selector" ]]; then
        log "❌ No server directory: ${CFGDIR}/${selector}"
        return 1
    fi
    printf '%s\n' "$selector"
}

set_servers_enabled() {
    local action="$1" selector="$2" list name marker failed=0
    list="$(resolve_server_selector "$selector")" || return 1
    [[ -n "$list" ]] || die "No server directories in ${CFGDIR}"
    while IFS= read -r name; do
        marker="${CFGDIR}/${name}/nostart"
        if [[ "$action" == enable ]]; then
            rm -f -- "$marker" || { failed=1; continue; }
            info "Enabled ${name}"
        else
            # Do not truncate an existing marker or follow an unopened link.
            if [[ ! -e "$marker" ]] && ! (set -o noclobber; : >"$marker") && [[ ! -e "$marker" ]]; then
                failed=1
                continue
            fi
            info "Disabled ${name}"
        fi
    done <<<"$list"
    (( failed == 0 )) || return 1
    # Apply changes on the daemon's normal passes, including changes made
    # while it is fetching a WAD. Bring it up on enable for a fresh install.
    if [[ "$action" == enable ]] && ! daemon_pid_alive; then
        daemon_start
    fi
}

# True while any process still has the installed zserv binary mapped.
zserv_binary_busy() {
    local exe
    [[ -e "$ZSERV_BIN" ]] || return 1
    shopt -s nullglob
    for exe in /proc/[0-9]*/exe; do
        [[ "$(readlink "$exe" 2>/dev/null || true)" == "$ZSERV_BIN" ]] && { shopt -u nullglob; return 0; }
    done
    shopt -u nullglob
    return 1
}

# Called by update-zserv when no daemon is available to stop the sessions.
stop_all_servers() {
    if ! detect_session_type; then
        debug "ℹ️  No tmux or screen; skipping session stop"
        return 0
    fi
    [[ -d "$CFGDIR" ]] || { debug "ℹ️  No config directory, nothing to stop"; return 0; }
    local name stopped=0
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        if session_exists "$name"; then
            info "❎ Stopping ${name} (${SESSION_TYPE})"
            kill_session "$name"
            stopped=$((stopped + 1))
        fi
    done < <(list_server_names)
    if (( stopped )); then
        info "🛑 Stopped ${stopped} server(s)"
    else
        debug "ℹ️  No servers were running"
    fi
}

status_servers() {
    require_session
    [[ -d "$CFGDIR" ]] || die "Config directory not found: ${CFGDIR}"
    local doing="" note=""
    doing="$(activity_line || true)"
    if [[ -n "$doing" ]]; then
        show "⏳ ${doing}"
    fi
    show "📊 Server status:"
    local name status found=0 port=""
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        found=1
        port="$(server_port "$name" 2>/dev/null || true)"
        note="$(server_state_of "$name" || true)"
        if session_running "$name"; then
            # The recorded note can be from the pass that fetched the wads.
            # A live session is the fact status should print.
            status="🟢 running (${SESSION_TYPE})"
        elif [[ -e "${CFGDIR}/${name}/nostart" ]]; then
            status="⚪ disabled (nostart)"
        elif [[ -e "${CFGDIR}/${name}/stopped" ]]; then
            status="⚪ stopped"
        elif [[ -n "$note" ]]; then
            status="$note"
        elif ! server_enabled "$name"; then
            status="🟡 incomplete (need ${name}.cfg and ${name}.rsp)"
        elif session_exists "$name"; then
            status="🔴 dead session (${SESSION_TYPE})"
        else
            status="🔴 not running"
        fi
        if [[ -n "$port" ]]; then
            show "  ${status}  ${name}  ${port}"
        else
            show "  ${status}  ${name}"
        fi
    done < <(list_server_names)
    if (( found == 0 )); then
        show "  (no server directories in ${CFGDIR})"
    fi
}

# ---------------------------------------------------------------------------
# Daemon
#
# One process owns every tmux/screen session. start, stop, and restart from
# the shell are requests on its socket. The daemon applies them one at a
# time, then keeps the tree in line with cfg/: an enabled server is up, a
# stopped or nostart server is down, and a changed cfg or rsp restarts only
# that server.
# ---------------------------------------------------------------------------

DAEMON_LOG="${LOGDIR}/daemon.log"
# Only the daemon and its subshells publish progress. A separate
# manager invocation can inherit an open fd 3 without being the daemon.
DAEMON_WRITER=0
# What the daemon is doing right now, one line. status reads it. Empty means idle.
DAEMON_ACTIVITY="${RUNDIR}/activity"
# One line per server, written only by the daemon. status prints it next to the name.
DAEMON_STATES="${RUNDIR}/states"
declare -A DAEMON_FP=()
declare -A DAEMON_FAILS=()
declare -A DAEMON_NEXT=()
declare -A DAEMON_PENDING_FP=()
declare -A DAEMON_PENDING_SINCE=()

# One line in daemon.log, and the same line on a terminal. The daemon process
# already has stderr pointed at that file, so printing there would write it
# twice. A command typed at the shell does not, so it prints as well.
daemon_log() {
    local line
    line="$(printf '[%s] %s' "$(date '+%F %T')" "$*")"
    mkdir -p "$LOGDIR"
    if [[ -e /dev/fd/3 ]]; then
        printf '%s\n' "$line" >&2
    else
        printf '%s\n' "$line" >>"$DAEMON_LOG"
        printf '%s\n' "$line" >&2
    fi
}

# WAD progress above the server list. Empty text clears the line.
set_activity() {
    local text="$*"
    (( DAEMON_WRITER )) || return 0
    mkdir -p "$RUNDIR"
    if [[ -z "$text" ]]; then
        : >"$DAEMON_ACTIVITY"
        return 0
    fi
    printf '%s\n' "$text" >"$DAEMON_ACTIVITY"
}

clear_activity() {
    set_activity ""
}

# One line in run/states: "<name><TAB><text>". Rewritten as a whole so a
# half-written line is never what status reads. Only the daemon writes it.
set_server_state() {
    local name="$1" text="$2" tmp line
    (( DAEMON_WRITER )) || return 0
    mkdir -p "$RUNDIR"
    tmp="$(mktemp "${RUNDIR}/states.XXXXXX")"
    if [[ -f "$DAEMON_STATES" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" == "$name"$'\t'* ]] && continue
            [[ -n "$line" ]] || continue
            printf '%s\n' "$line"
        done <"$DAEMON_STATES" >"$tmp"
    fi
    if [[ -n "$text" ]]; then
        printf '%s\t%s\n' "$name" "$text" >>"$tmp"
    fi
    mv -f -- "$tmp" "$DAEMON_STATES"
}

clear_server_state() {
    set_server_state "$1" ""
}

server_state_of() {
    local name="$1" line
    [[ -f "$DAEMON_STATES" ]] || return 0
    daemon_present || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == "$name"$'\t'* ]] || continue
        printf '%s\n' "${line#*$'\t'}"
        return 0
    done <"$DAEMON_STATES"
}

activity_line() {
    local text=""
    [[ -s "$DAEMON_ACTIVITY" ]] || return 0
    daemon_present || return 0
    text="$(head -n 1 "$DAEMON_ACTIVITY" 2>/dev/null || true)"
    text="${text//$'\r'/}"
    [[ -n "$text" ]] || return 0
    printf '%s\n' "$text"
}

# A live peer answers noop. A leftover socket file is not a running daemon.
# Checked with python: bash's /dev/tcp redirection is TCP only, and a unix
# socket path opened that way never connects.
daemon_is_running() {
    [[ -S "$DAEMON_SOCK" ]] || return 1
    daemon_request noop >/dev/null 2>&1
}

# One request, one reply line: "<exitcode>|<text>". Timeout rather than hang
# when the socket is stale or the daemon is wedged. The daemon answers before
# it downloads wads, so this covers a busy daemon, not a getwad run.
daemon_request() {
    local line reply
    [[ -S "$DAEMON_SOCK" ]] || return 1
    line="$*"
    reply="$(python3 - "$DAEMON_SOCK" "$line" "$DAEMON_REPLY_TIMEOUT" <<'PY'
import socket, sys
path, line, timeout = sys.argv[1], sys.argv[2], float(sys.argv[3])
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(timeout)
try:
    s.connect(path)
    s.sendall((line + "\n").encode("utf-8"))
    data = b""
    while b"\n" not in data and len(data) < 65536:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
except OSError:
    sys.exit(1)
finally:
    s.close()
sys.stdout.write(data.split(b"\n", 1)[0].decode("utf-8", "replace"))
PY
    )" || return 1
    printf '%s\n' "$reply"
}

# Mutating commands go to the daemon. If it is down, this starts it and then
# sends the command. The shell does not touch sessions itself.
ensure_daemon_and_request() {
    local reply code
    if ! daemon_is_running; then
        daemon_start quiet || return 1
    fi
    reply="$(daemon_request "$@")" || {
        log "❌ The daemon did not answer"
        return 1
    }
    code="${reply%%|*}"
    reply="${reply#*|}"
    if [[ -n "$reply" ]]; then
        local piece
        while IFS= read -r piece; do
            [[ -n "$piece" ]] || continue
            # The daemon already stamped its own line. Do not stamp it again.
            if [[ "$piece" == \[*\]\ * ]]; then
                printf '%s\n' "$piece" >&2
            else
                log "$piece"
            fi
        done <<< "${reply//$' | '/$'\n'}"
    fi
    [[ "$code" == "0" ]]
}

note_start_failure() {
    local name="$1" now fails
    now="$(date +%s)"
    fails="${DAEMON_FAILS[$name]:-0}"
    fails=$((fails + 1))
    DAEMON_FAILS["$name"]="$fails"
    # The first miss waits too. A wad getwad did not find is not going to
    # appear on the next tick, and retrying every interval is what keeps the
    # daemon inside that one server.
    if (( fails >= MAXCRASH )); then
        DAEMON_NEXT["$name"]=$((now + RESTART_DELAY * fails))
        daemon_log "${name}: ${fails} start failures, backing off"
    else
        DAEMON_NEXT["$name"]=$((now + RESTART_DELAY))
    fi
}

clear_start_failure() {
    local name="$1"
    DAEMON_FAILS["$name"]=0
    DAEMON_NEXT["$name"]=0
}

clear_pending_config() {
    local name="$1"
    unset 'DAEMON_PENDING_FP[$name]' 'DAEMON_PENDING_SINCE[$name]'
}

# Bring one server to where its directory says it should be.
# force restarts it even when the process and the fingerprint match.
reconcile_one() {
    local name="$1" force="${2:-}"
    local fp now next since mtime
    validate_server_name "$name" || return 0
    [[ -d "${CFGDIR}/${name}" ]] || return 0
    now="$(date +%s)"
    fp="$(server_fingerprint "$name")"
    if ! server_enabled "$name"; then
        if session_exists "$name"; then
            kill_session "$name" 2>/dev/null || true
            daemon_log "stopped ${name}"
        fi
        DAEMON_FP["$name"]="$fp"
        clear_server_state "$name"
        clear_start_failure "$name"
        clear_pending_config "$name"
        return 0
    fi

    if [[ "$force" != force ]] && session_running "$name"; then
        # Adopt an existing session on the first pass after a daemon restart.
        if [[ -z "${DAEMON_FP[$name]:-}" ]]; then
            DAEMON_FP["$name"]="$fp"
            clear_start_failure "$name"
        fi
        if [[ "${DAEMON_FP[$name]}" == "$fp" ]]; then
            clear_server_state "$name"
            return 0
        fi
        # Wait until the edit has been quiet, so a half-written cfg is not applied.
        if [[ "${DAEMON_PENDING_FP[$name]:-}" != "$fp" ]]; then
            DAEMON_PENDING_FP["$name"]="$fp"
            DAEMON_PENDING_SINCE["$name"]="$now"
            return 0
        fi
        since="${DAEMON_PENDING_SINCE[$name]:-$now}"
        mtime="$(server_config_mtime "$name")"
        if (( now - since < CONFIG_SETTLE || now - mtime < CONFIG_SETTLE )); then
            return 0
        fi
        daemon_log "config changed, restarting ${name}"
    fi
    clear_pending_config "$name"

    # A live session reaches this point only for a forced restart. A dead
    # pane also has to be removed before its name can be reused.
    kill_session_if_any "$name"

    next="${DAEMON_NEXT[$name]:-0}"
    if (( next > now )); then
        return 0
    fi
    if run_server "$name"; then
        DAEMON_FP["$name"]="$fp"
        clear_start_failure "$name"
        return 0
    fi
    note_start_failure "$name"
    # The caller keeps walking the other servers. A missing wad is this name's
    # failure, not a reason to leave the rest of the queue untouched.
    return 1
}

# start --all and restart --all. One server at a time: its wads are fetched
# and it is started, or left as "wads not found", before the next name is
# touched. The ones still in the queue say "waiting". nostart stays.
# The caller has cleared stopped before acknowledging the request. Recheck
# nostart here because the operator can still disable a server while we work.
start_enabled() {
    local force="$1" list="$2"
    local name rc=0
    local -a queue=()
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        [[ -e "${CFGDIR}/${name}/nostart" ]] && continue
        if [[ "$force" != "force" ]] && session_running "$name"; then
            clear_server_state "$name"
            continue
        fi
        queue+=("$name")
        set_server_state "$name" "⚪ waiting"
    done <<<"$list"
    for name in "${queue[@]+"${queue[@]}"}"; do
        # A missing wad fails this name only. The next name is still started.
        if ! reconcile_one "$name" "$force"; then
            rc=1
        fi
    done
    return "$rc"
}

reconcile_all() {
    local name seen=" " failed=0
    require_session || return 1
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        seen+="${name} "
        if ! reconcile_one "$name"; then
            failed=1
        fi
    done < <(list_server_names)
    # A removed directory does not leave its tmux session behind.
    if [[ "${SESSION_TYPE:-}" == "tmux" ]]; then
        while IFS= read -r name; do
            [[ -n "$name" ]] || continue
            validate_server_name "$name" || continue
            case "$seen" in
                *" ${name} "*) ;;
                *)
                    info "❎ ${name} has no config directory; stopping its session"
                    kill_session_if_any "$name"
                    ;;
            esac
        done < <(tmux list-sessions -F '#{session_name}' 2>/dev/null || true)
    fi
    return "$failed"
}

# Each request writes exactly one response to the listener's reply FIFO.
reply_now() {
    printf '%s\n' "$1" >&6
}

# Resolve the selector once. Bulk commands leave disabled servers' stopped
# markers alone; an explicit command always addresses the named directory.
daemon_server_command() {
    local action="$1" selector="$2" list name force="" rc=0
    [[ -n "$selector" ]] || { reply_now '1|name the server, or pass --all'; return; }
    list="$(resolve_server_selector "$selector")" || {
        reply_now "1|No server directory: $CFGDIR/$selector"
        return
    }
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        [[ "$selector" == --all && -e "$CFGDIR/$name/nostart" ]] && continue
        if [[ "$action" == stop ]]; then
            mark_stopped "$name" || rc=1
        else
            clear_stopped "$name" || rc=1
        fi
    done <<<"$list"
    if (( rc )); then
        reply_now '1|Could not update stopped markers'
    elif [[ "$action" == stop ]]; then
        reconcile_all || rc=1
        reply_now "$rc|"
    else
        # Reply before fetching WADs, which can outlast the client timeout.
        [[ "$action" != restart ]] || force=force
        if [[ "$selector" == --all ]]; then
            reply_now "0|Fetching wads and ${action}ing"
            start_enabled "$force" "$list" || true
        else
            reply_now "0|Fetching wads for $selector"
            reconcile_one "$selector" "$force" || true
        fi
    fi
}

# One daemon command. Prints "<code>|<text>" for the client.
daemon_apply() {
    local line="$1" cmd arg extra rc=0
    # Two fields, no globbing. A third field is a usage error, not a second server.
    read -r cmd arg extra <<<"$line"
    if [[ -n "${extra:-}" ]]; then
        reply_now '1|one server name, or --all'
        return 0
    fi
    case "$cmd" in
        noop|reload|shutdown) reply_now '0|ok' ;;
        reconcile)
            reconcile_all || rc=1
            reply_now "$rc|"
            ;;
        start|stop|restart) daemon_server_command "$cmd" "$arg" ;;
        *) reply_now "1|Unknown daemon command: ${cmd}" ;;
    esac
}

# bash cannot accept() a unix socket. python3 listens. Requests arrive on one
# fifo and replies leave on the other. "TICK" is the interval with no client,
# which is when the tree is reconciled. Both fifos are opened read-write so
# neither side blocks waiting for the other.
daemon_main() {
    local py req reload_after=0 to_py from_py
    py="$(command -v python3 || true)"
    [[ -n "$py" ]] || die "python3 is required to run the daemon socket"
    require_layout
    require_session
    mkdir -p "$RUNDIR" "$LOGDIR"
    if ! daemon_lock_acquire; then
        log "❌ A daemon is already running for ${INSTALL_DIR}"
        return 1
    fi
    rm -f -- "$DAEMON_SOCK"
    # Own process group. curl, sleep, the fifo bash and python stay in it, so
    # one signal stops the download. tmux and screen sessions are a different
    # group: they are started with their own setsid-like detach and are not
    # children we kill. $$ is the setsid parent; BASHPID is the listener.
    if [[ "${DAEMON_LEADER:-}" != "1" ]]; then
        export DAEMON_LEADER=1
        exec setsid "$0" daemon run
    fi
    # Discard progress left by an interrupted daemon before publishing our PID.
    DAEMON_WRITER=1
    clear_activity
    printf '%s\n' "$BASHPID" >"$DAEMON_PID"
    clean_wad_downloads || true
    daemon_log "daemon pid ${BASHPID} listening (${SESSION_TYPE})"
    web_page_start
    # The first reconcile waits for the socket. Doing it here downloads every
    # missing wad before a client can connect, and daemon start looks dead.

    to_py="${RUNDIR}/daemon.to"
    from_py="${RUNDIR}/daemon.from"
    rm -f -- "$to_py" "$from_py"
    mkfifo "$to_py" "$from_py"
    exec 6<>"$to_py"
    exec 7<>"$from_py"
    # python must not inherit fd 8: it would hold the daemon lock after we exit.
    (
        exec 8>&- 9>&-
        "$py" - "$DAEMON_SOCK" "$DAEMON_INTERVAL" "$to_py" "$from_py" <<'PY'
import os, socket, sys
path, interval, to_py, from_py = sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4]
# The shell opened these fifos on 6 and 7. Drop the inherited copies so this
# process is not a second reader, and so it does not keep them after the
# shell has exited.
for fd in (6, 7):
    try:
        os.close(fd)
    except OSError:
        pass
try:
    os.unlink(path)
except FileNotFoundError:
    pass
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(path)
os.chmod(path, 0o600)
srv.listen(16)
srv.settimeout(interval)
inp = open(to_py, "r")
out = open(from_py, "w", buffering=1)
out.write("READY\n")
out.flush()
while True:
    try:
        conn, _ = srv.accept()
    except socket.timeout:
        out.write("TICK\n")
        out.flush()
        if inp.readline() == "":
            break
        continue
    except OSError:
        break
    conn.settimeout(10)
    data = b""
    try:
        while b"\n" not in data and len(data) < 4096:
            chunk = conn.recv(4096)
            if not chunk:
                break
            data += chunk
        line = data.split(b"\n", 1)[0].decode("utf-8", "replace")
    except OSError:
        conn.close()
        continue
    out.write(line + "\n")
    out.flush()
    reply = inp.readline()
    if reply == "":
        break
    try:
        conn.sendall(reply.encode("utf-8"))
    except OSError:
        pass
    conn.close()
    if line.strip() in ("shutdown", "reload"):
        break
PY
    ) &
    while IFS= read -r req <&7; do
        if [[ "$req" == "READY" ]]; then
            daemon_log "socket ready"
            # Clients can connect now. Bring the tree in line before the first
            # timed tick, which is a whole interval away.
            reconcile_all || true
            continue
        fi
        if [[ "$req" == "TICK" ]]; then
            reconcile_all || true
            printf '\n' >&6
            continue
        fi
        # Keep fingerprints and retry counters in the daemon, not a subshell.
        daemon_apply "$req"
        case "$req" in
            shutdown) break ;;
            reload)
                reload_after=1
                break
                ;;
        esac
    done
    exec 6>&- 7>&-
    # The python listener and any download still in this group. A session is
    # not in the group. Negative pid is the process group of this leader.
    kill -TERM -$$ 2>/dev/null || true
    wait || true
    rm -f -- "$DAEMON_SOCK" "$DAEMON_PID" "$to_py" "$from_py"
    clear_activity
    cleanup_run
    daemon_log "daemon stopped"
    if (( reload_after )); then
        local next
        next="$(manager_path)"
        # The installed file is what just changed. $0 is the path this process
        # was started from, which can be the previous copy.
        [[ -f "$next" ]] || next="$0"
        daemon_log "restarting daemon on ${next}"
        exec "$next" daemon run
    fi
}

daemon_start() {
    local quiet="${1:-}" i
    mkdir -p "$RUNDIR" "$LOGDIR"
    if daemon_is_running; then
        [[ "$quiet" == "quiet" ]] || debug "✅ Daemon is already running"
        return 0
    fi
    [[ -S "$DAEMON_SOCK" ]] && rm -f -- "$DAEMON_SOCK"
    require_layout
    require_session
    command -v python3 >/dev/null 2>&1 || die "python3 is required to run the daemon socket"
    # Close the locks this shell may hold. setsid leaves the terminal.
    # The daemon's own output is daemon.log, not the caller's tty.
    (
        exec 8>&- 9>&-
        # stderr is the log. fd 3 is the same file, used when a command reply
        # borrows stderr: stdout of that work still has somewhere to go.
        setsid "$0" daemon run 3>>"$DAEMON_LOG" >>"$DAEMON_LOG" 2>&1 </dev/null &
    )
    # READY is sent before the first reconcile, so the socket and the pid are
    # up within a few ticks. Do not wait for noop: the first reconcile may
    # already be downloading a wad, and that request would sit until it ends.
    for i in $(seq 1 80); do
        if daemon_present; then
            [[ "$quiet" == "quiet" ]] || info "✅ Daemon is running"
            return 0
        fi
        sleep 0.25
    done
    log "❌ Daemon did not come up. See ${DAEMON_LOG}"
    return 1
}

# True while the listener or anything still inside its process group is alive.
# curl and python are in that group. A tmux or screen session is not.
daemon_group_alive() {
    local pid pgid
    pid="$(daemon_pid)" || return 1
    pid_is_alive "$pid" && return 0
    pgid="$(daemon_pgid "$pid")" || return 1
    # A zombie leader still has a pgid. Alive means some member is not Z.
    ps -o stat= -g "$pgid" 2>/dev/null | grep -vq Z
}

daemon_pgid() {
    local pid="$1" pgid
    [[ -n "$pid" ]] || return 1
    pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d '[:space:]')" || return 1
    [[ "$pgid" =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s\n' "$pgid"
}

wait_for_daemon_exit() {
    local ticks="$1" i
    for ((i=0; i<ticks; i++)); do
        daemon_group_alive || return 0
        sleep 0.25
    done
    ! daemon_group_alive
}

daemon_stop() {
    local pid pgid
    if ! daemon_group_alive && ! daemon_is_running; then
        rm -f -- "$DAEMON_SOCK" "$DAEMON_PID"
        clean_wad_downloads || true
        info "ℹ️  Daemon is not running"
        return 0
    fi
    pid="$(daemon_pid || true)"
    # One second for an idle daemon to leave on its own. A download does not
    # read the socket, so do not wait DAEMON_REPLY_TIMEOUT. The signal goes to
    # the process group: listener, python, curl, sleep. Not to server sessions.
    DAEMON_REPLY_TIMEOUT=1 daemon_request shutdown >/dev/null 2>&1 || true
    if ! wait_for_daemon_exit 4; then
        pgid="$(daemon_pgid "$pid" || true)"
        if [[ -n "$pgid" ]]; then kill -TERM -- "-$pgid" 2>/dev/null || true; fi
        if ! wait_for_daemon_exit 8; then
            if [[ -n "$pgid" ]]; then kill -KILL -- "-$pgid" 2>/dev/null || true; fi
            wait_for_daemon_exit 4 || { log "❌ Daemon is still running"; return 1; }
        fi
    fi
    cleanup_abandoned
    rm -f -- "$DAEMON_SOCK" "$DAEMON_PID" \
        "${RUNDIR}/daemon.to" "${RUNDIR}/daemon.from" \
        "${RUNDIR}/activity"
    info "✅ Daemon stopped (server sessions were left as they are)"
}

# A snapshot for the person who asked. Not a log: nothing here is an event,
# and the daemon's own file is not the place for it.
show() {
    printf '%s\n' "$*" >&2
}

daemon_status() {
    local pid
    if daemon_present; then
        pid="$(daemon_pid || true)"
        show "🟢 Daemon running${pid:+ (pid ${pid})}"
    else
        show "🔴 Daemon is not running"
    fi
    status_servers
}

# ---------------------------------------------------------------------------
# Logs
# ---------------------------------------------------------------------------

rotate_logs() {
    [[ -d "$CFGDIR" ]] || die "Config directory not found: ${CFGDIR}"
    need_cmd gzip
    local stamp logfile rotated rotated_any=0
    stamp="$(date '+%Y%m%d-%H%M%S')"
    debug "Rotating logs"
    shopt -s nullglob
    for logfile in "${CFGDIR}"/*/log/crash.log "${CFGDIR}"/*/log/stdout.log "${LOGDIR}"/*.log; do
        [[ -f "$logfile" && -s "$logfile" ]] || continue
        rotated="${logfile}.${stamp}"
        cp -p -- "$logfile" "$rotated"
        : >"$logfile"
        gzip -f -- "$rotated"
        info "rotated ${logfile}"
        rotated_any=1
    done
    shopt -u nullglob
    find "$CFGDIR" "$LOGDIR" -type f \( \
        -name 'crash.log.*.gz' -o -name 'stdout.log.*.gz' -o \
        -name 'update.log.*.gz' -o -name 'rotate.log.*.gz' -o \
        -name 'watchdog.log.*.gz' -o -name 'daemon.log.*.gz' \
    \) -mtime +30 -delete 2>/dev/null || true
    if (( rotated_any )); then
        info "✅ Log rotation complete"
    else
        debug "✅ Log rotation complete (nothing to rotate)"
    fi
}

# ---------------------------------------------------------------------------
# zserv update
# ---------------------------------------------------------------------------

latest_zserv_url() {
    local page url
    page="$(mktemp)"
    download_file "$ZSERV_DOWNLOADS_URL" "$page" || return 1
    url="$(grep -Eo 'https://downloads\.zdaemon\.org/zserv[0-9]+_linux26\.tgz' "$page" | head -n 1 || true)"
    rm -f -- "$page"
    printf '%s\n' "$url"
}

install_unpacked_assets() {
    local unpacked="$1" newver="$2"
    local asset src dst sum_old sum_new
    for asset in zdaemon.wad bots.cfg zserv.cfg; do
        src="${unpacked}/${asset}"
        dst="${BINDIR}/${asset}"
        [[ -f "$src" ]] || continue
        if [[ ! -f "$dst" ]]; then
            cp -p -- "$src" "$dst"
            info "  installed ${asset}"
            continue
        fi
        sum_old="$(checksum_file "$dst")"
        sum_new="$(checksum_file "$src")"
        if [[ "$sum_old" != "$sum_new" ]]; then
            cp -p -- "$dst" "${dst}.${newver}.saved"
            cp -p -- "$src" "$dst"
            info "  updated ${asset} (previous copy kept as ${asset}.${newver}.saved)"
        fi
    done
    find "$unpacked" -maxdepth 1 -type f -name 'history-*.txt' -exec cp -p {} "${BINDIR}/" \;
}

update_zserv() {
    need_cmd curl tar strings
    mkdir -p "$BINDIR" "$LOGDIR"

    local url tmpdir archive new_bin oldver="" newver=""
    debug "🔄 Looking up the latest zserv build..."
    url="$(latest_zserv_url)" || die "Could not download the ZDaemon downloads page"
    [[ -n "$url" ]] || die "Could not find a linux26 zserv archive on the downloads page"

    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/zserv-update.XXXXXX")"
    cleanup_register_path "$tmpdir"

    archive="${tmpdir}/zserv.tgz"
    debug "⬇️  zserv"
    download_file "$url" "$archive" || die "Download failed: ${url}"
    mkdir -p "${tmpdir}/unpacked"
    tar -xzf "$archive" -C "${tmpdir}/unpacked" --strip-components=1 \
        || die "Archive is not a valid gzip tar file"

    new_bin="${tmpdir}/unpacked/zserv"
    [[ -f "$new_bin" ]] || die "Archive does not contain a zserv binary"
    newver="$(zserv_version_of "$new_bin" || true)"
    [[ -n "$newver" ]] || die "Could not read a version string from the downloaded zserv binary"

    if [[ -f "$ZSERV_BIN" ]]; then
        oldver="$(zserv_version_of "$ZSERV_BIN" || true)"
    fi

    if [[ -n "$oldver" && "$oldver" == "$newver" ]]; then
        debug "✅ zserv is already up to date (${newver})"
        return 0
    fi

    local servers_were_stopped=0 tries=0
    local -a bring_back=()
    if [[ -e "$ZSERV_BIN" ]]; then
        # Remember who was actually up. stop marks every server stopped, and
        # start --all clears that, so calling it here would also start servers
        # the operator had already stopped. Only the ones this update stopped
        # come back. A server with nostart, or one already stopped, stays down.
        local name
        while IFS= read -r name; do
            [[ -n "$name" ]] || continue
            server_wants_down "$name" && continue
            bring_back+=("$name")
        done < <(list_server_names)
        # Through the daemon when it is up, so a reconcile tick cannot start
        # a server on the binary this function is about to replace.
        if daemon_is_running; then
            ensure_daemon_and_request stop --all || die "Could not stop servers through the daemon"
        else
            stop_all_servers
        fi
        servers_were_stopped=1
        while zserv_binary_busy && (( tries < 20 )); do
            sleep 0.25
            tries=$((tries + 1))
        done
        if zserv_binary_busy; then
            die "zserv is still running and holds ${ZSERV_BIN} open. Not replacing it."
        fi
        if [[ -n "$oldver" ]]; then
            cp -p -- "$ZSERV_BIN" "${BINDIR}/zserv.${oldver}"
        fi
    else
        info "📦 Installing zserv ${newver}"
    fi

    install_unpacked_assets "${tmpdir}/unpacked" "$newver"
    install -m 755 "$new_bin" "$ZSERV_BIN"

    if (( servers_were_stopped )); then
        local name
        for name in "${bring_back[@]+"${bring_back[@]}"}"; do
            clear_stopped "$name"
        done
        if ((${#bring_back[@]})); then
            # stopped was cleared above for these names only. reconcile starts
            # them and leaves every other stopped or nostart server down.
            ensure_daemon_and_request reconcile
        fi
    fi
    if [[ -n "$oldver" ]]; then
        info "✅ zserv ${oldver} → ${newver}"
    else
        info "✅ zserv ${newver} installed"
    fi
}


# ---------------------------------------------------------------------------
# WAD names
# ---------------------------------------------------------------------------

is_freedoom_name() {
    case "${1,,}" in
        freedoom1.wad|freedoom2.wad|freedm.wad) return 0 ;;
        *) return 1 ;;
    esac
}

optional_wad_values() {
    local cfg="$CFGDIR/$1/$1.cfg" line token
    local -a words
    [[ -f "$cfg" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%//*}"
        [[ "$line" =~ ^[[:space:]]*(set[[:space:]]+)?optional_wads[[:space:]]+ ]] || continue
        IFS=$' \t\r' read -r -a words <<<"${line#*optional_wads}"
        for token in "${words[@]+"${words[@]}"}"; do
            token="${token%\"}"
            printf '%s\n' "${token#\"}"
        done
    done <"$cfg"
}

# Optional for clients, required for the server. Fetch and readiness checks
# must agree on both the order and the destination basename of every file.
server_wads() {
    {
        rsp_values "$1" -iwad -file || return 1
        optional_wad_values "$1"
    } | awk -F/ 'NF && $NF != "" && !seen[$NF]++ {print $NF}'
}

# 1 is a bad WAD; 2 is an I/O failure and must not trigger deletion. Empty
# marker lumps may have meaningless offsets, but data lumps must fit on disk.
wad_structure() {
    python3 - "$1" <<'PY'
import os, struct, sys

def valid(f):
    size = os.fstat(f.fileno()).st_size
    header = f.read(12)
    if len(header) != 12:
        return False
    magic, count, directory = struct.unpack('<4sII', header)
    if magic not in (b'IWAD', b'PWAD') or not 12 <= directory <= size:
        return False
    if count > (size - directory) // 16:
        return False
    f.seek(directory)
    for _ in range(count):
        entry = f.read(16)
        if len(entry) != 16:
            return False
        offset, length = struct.unpack_from('<II', entry)
        if length and (offset < 12 or offset + length > size):
            return False
    return True

try:
    with open(sys.argv[1], 'rb') as f:
        sys.exit(0 if valid(f) else 1)
except OSError:
    sys.exit(2)
PY
}

wad_file_ready() {
    local path="$1" name="$2"
    case "$name" in ''|.|..|*/*) return 2 ;; esac
    [[ -f "$path" && -s "$path" ]] || return 1
    case "${name,,}" in
        *.wad) wad_structure "$path" ;;
        *) return 0 ;;
    esac
}

wad_present() {
    wad_file_ready "${WADDIR}/$1" "$1"
}

# Only remove known-bad entries for the names this server actually requests.
discard_bad_wad() {
    local wad="$1" path="${WADDIR}/$1" rc=0
    case "$wad" in ''|.|..|*/*) return 0 ;; esac
    if [[ -L "$path" && ! -e "$path" ]]; then
        rc=1
    elif [[ -f "$path" ]]; then
        wad_file_ready "$path" "$wad" || rc=$?
    fi
    (( rc == 1 )) || return 0
    if rm -f -- "$path"; then
        rm -f -- "${WADDIR}/.${wad}.version"
        info "  discarded incomplete or invalid ${wad}"
    fi
}

# Manager transactions and standalone GetWAD share a lock per destination.
# Child transfers inherit the manager's lock, so a
# surviving curl or getwad cannot have its staging files removed underneath it.
clean_wad_downloads() (
    [[ -d "$WADDIR" ]] || return 0
    local wad_fd
    exec {wad_fd}>>"${WADDIR}/.zserv-wad.lock" || return 1
    flock -n "$wad_fd" || return 0
    remove_wad_stage
)

remove_wad_stage() {
    rm -rf -- "${WADDIR}/.zserv-wad-download" || return 1
    # Older managers extracted directly under WADDIR with these suffixes.
    find "$WADDIR" -maxdepth 1 -type f -name '*.wad.partial' -delete || return 1
    # Standalone GetWAD uses this sibling directory and the same lock.
    local getwad_stage="${WADDIR}/.getwad-download"
    if [[ -d "$getwad_stage" && ! -L "$getwad_stage" ]]; then
        find "$getwad_stage" -maxdepth 1 -type f -name 'gw??????' -delete || return 1
        rmdir -- "$getwad_stage" 2>/dev/null || true
    fi
}

ensure_wads_for() (
    local name="$1" wad_fd
    local WAD_STAGE="${WADDIR}/.zserv-wad-download"
    mkdir -p -- "$WADDIR" || return 1
    exec {wad_fd}>>"${WADDIR}/.zserv-wad.lock" || return 1
    flock "$wad_fd" || return 1
    # Arm cleanup before creating anything; a later writer recovers after KILL.
    trap 'rm -rf -- "$WAD_STAGE"' EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    remove_wad_stage || return 1
    mkdir -m 700 -- "$WAD_STAGE" || return 1
    fetch_server_wads "$name"
)

extract_wad() {
    local archive="$1" member="$2" name="$3" dest="${WADDIR}/$3"
    local part="${WAD_STAGE}/$3.partial"
    if ! unzip -p "$archive" "$member" >"$part" || ! wad_file_ready "$part" "$name"; then
        rm -f -- "$part"
        return 1
    fi
    replace_live_wad "$dest" "$part"
}

# Names the operator has to copy by hand. Filled while a server's wads are
# fetched, then printed once at the end. Cleared at the start of each server.
MANUAL_WADS=()
MANUAL_WHY=()

manual_add() {
    local wad="$1" why="$2" i
    for i in "${!MANUAL_WADS[@]}"; do
        [[ "${MANUAL_WADS[$i]}" == "$wad" ]] && return 0
    done
    MANUAL_WADS+=("$wad")
    MANUAL_WHY+=("$why")
}

print_wad_summary() {
    local name="$1" i
    if ((${#MANUAL_WADS[@]} == 0)); then
        debug "✅ Wads for ${name} are ready"
        return 0
    fi
    info "⚠️  Put these into ${WADDIR} by hand:"
    for i in "${!MANUAL_WADS[@]}"; do
        info "    ${MANUAL_WADS[$i]}  (${MANUAL_WHY[$i]})"
    done
    return 1
}

# Commercial Doom name zserv looks up, and the FreeDoom file that stands in.
# zserv opens the name in -iwad and wants a regular file, so that name is a
# second hard link to the FreeDoom inode, not a symlink. Replacing the name
# with the real wad drops one link and leaves freedoom itself in place.
# Heretic is not here. zserv does not accept blasphem.wad under the heretic.wad
# name, so no link is made. The summary tells the operator what to change.
free_standin() {
    case "${1,,}" in
        doom.wad|doom1.wad) printf '%s\n' "freedoom1.wad" ;;
        doom2.wad) printf '%s\n' "freedoom2.wad" ;;
        *) return 1 ;;
    esac
}

is_heretic_name() {
    case "${1,,}" in
        heretic.wad|heretic1.wad) return 0 ;;
        *) return 1 ;;
    esac
}

# True when both names are regular files on the same inode. A hard link is the
# stand-in; a different inode is the user's own wad.
same_inode() {
    local a="$1" b="$2"
    [[ -f "$a" && ! -L "$a" && -f "$b" && ! -L "$b" ]] || return 1
    [[ "$(stat -c %d:%i "$a")" == "$(stat -c %d:%i "$b")" ]]
}

# A second directory entry for the free file, under the commercial name.
# Same inode, so it is a regular file of the same bytes. A file already there
# that is not that inode is the user's wad and is left alone. An older symlink
# from a previous release is replaced.
link_commercial_name() {
    local asked="$1" standin="$2" path src
    path="${WADDIR}/${asked}"
    src="${WADDIR}/${standin}"
    [[ -f "$src" && ! -L "$src" ]] || return 1
    if [[ -L "$path" ]]; then
        rm -f -- "$path" || return 1
    elif [[ -e "$path" ]]; then
        if same_inode "$path" "$src"; then
            debug "  ${asked} is ${standin}"
            return 0
        fi
        debug "  ${asked} is a real file, left in place"
        return 0
    fi
    publish_wad_alias "$src" "$path" || return 1
    info "  ${asked} is ${standin} (replace ${asked} with the real wad when you have it)"
}

publish_wad_alias() {
    local src="$1" dest="$2" part="${WAD_STAGE}/alias"
    rm -f -- "$part" && ln -- "$src" "$part" && mv -fT -- "$part" "$dest"
}

# Version last written for a managed wad. Empty when the file was placed by
# hand or by an older manager that did not record one.
recorded_wad_version() {
    local stamp="${WADDIR}/.$1.version"
    [[ -f "$stamp" ]] || return 1
    tr -d '[:space:]' <"$stamp"
}

note_wad_version() {
    local stamp="${WAD_STAGE}/$1.version"
    printf '%s\n' "$2" >"$stamp" && mv -fT -- "$stamp" "${WADDIR}/.$1.version"
}

# Put the new bytes in place of a wad a running zserv may have mapped.
# Rename the verified file onto its final name without first removing it.
# Keep the old bytes for readers with open handles and refresh Doom aliases.
replace_live_wad() {
    local dest="$1" partial="$2" alias name
    local -a aliases=()
    for alias in doom.wad doom1.wad doom2.wad; do
        name="${WADDIR}/${alias}"
        [[ "$name" != "$dest" ]] && same_inode "$name" "$dest" && aliases+=("$name")
    done
    mv -fT -- "$partial" "$dest" || return 1
    for name in "${aliases[@]}"; do
        publish_wad_alias "$dest" "$name" || return 1
    done
}

# A valid unstamped IWAD belongs to the operator. Check again after the
# transfer in case it appeared while the archive was downloading.
iwad_current() {
    local name="$1" version="$2" have="$3"
    [[ -z "$have" || "$have" == "$version" ]] && wad_present "$name"
}

wad_list() {
    local text
    printf -v text '%s, ' "$@"
    printf '%s' "${text%, }"
}

# One download for all requested members. The archive prefix is empty for
# Blasphemer and a versioned subdirectory for FreeDoom.
fetch_iwad_archive() {
    local project="$1" version="$2" url="$3" prefix="$4"
    shift 4
    local zip="$WAD_STAGE/${project,,}.zip" member have description rc=0
    local -a still=()
    for member in "$@"; do
        have="$(recorded_wad_version "$member" || true)"
        if iwad_current "$member" "$version" "$have"; then
            debug "  ${member} already in ${WADDIR}"
        else
            still+=("$member")
        fi
    done
    ((${#still[@]})) || return 0
    need_cmd curl unzip
    description="$(wad_list "${still[@]}") ($project $version)"
    set_activity "Downloading $description"
    info "⬇️  $description"
    if ! download_file "$url" "$zip"; then
        info "❌ $project download failed"
        for member in "${still[@]}"; do
            manual_add "$member" "$project download failed"
        done
        return 1
    fi
    for member in "${still[@]}"; do
        have="$(recorded_wad_version "$member" || true)"
        if iwad_current "$member" "$version" "$have"; then
            debug "  ${member} already in ${WADDIR}"
            continue
        fi
        if ! extract_wad "$zip" "$prefix$member" "$member"; then
            info "❌ Could not extract and install a valid $member from $project"
            manual_add "$member" "$project member missing, invalid or not writable"
            rc=1
            continue
        fi
        note_wad_version "$member" "$version" || rc=1
        if [[ -n "$have" ]]; then
            info "  $member replaced $have → $version"
        else
            info "  installed $member ($project $version)"
        fi
    done
    rm -f -- "$zip"
    return "$rc"
}

# One getwad run for every name still missing. The program receives the whole
# list. An archive found for one name can also hold later names from the list.
# Names are not shortened or rewritten here.
fetch_wads_with_getwad() {
    local -a want=("$@")
    local wad rc=0 stage="${WAD_STAGE}/getwad"
    if [[ ! -x "$GETWAD_BIN" ]]; then
        for wad in "${want[@]}"; do
            info "❌ getwad is not installed (${GETWAD_BIN})"
            manual_add "$wad" "getwad is not installed"
        done
        return 1
    fi
    mkdir -m 700 -- "$stage" || return 1
    set_activity "Downloading $(wad_list "${want[@]}")"
    for wad in "${want[@]}"; do
        info "⬇️  ${wad}"
    done
    # Read as the lines arrive. getwad used to fill a block buffer, so nothing
    # showed until the whole search returned. A short line is what status shows.
    # INSTALLED <name> and NOT FOUND <name> are getwad's report. The summary
    # below is the files on disk, which is what a server can actually start on.
    local line shown=""
    while IFS= read -r line; do
        line="${line//$'\r'/}"
        [[ -n "${line//[[:space:]]/}" ]] || continue
        info "  ${line}"
        shown="$line"
        if ((${#shown} > 160)); then
            shown="${shown:0:157}..."
        fi
        set_activity "$shown"
    done < <("$GETWAD_BIN" -d "$stage" "${want[@]}" 2>&1 || true)
    for wad in "${want[@]}"; do
        if wad_present "$wad"; then
            continue
        elif wad_file_ready "$stage/$wad" "$wad" && replace_live_wad "${WADDIR}/$wad" "$stage/$wad"; then
            info "  installed ${wad}"
        else
            info "❌ ${wad} was not found"
            manual_add "$wad" "not found by getwad"
            rc=1
        fi
    done
    return "$rc"
}



required_wads_ready() {
    local list wad
    list="$(server_wads "$1")" || return 1
    while IFS= read -r wad; do
        [[ -n "$wad" ]] || continue
        wad_present "$wad" || return 1
    done <<<"$list"
    return 0
}

fetch_server_wads() {
    local name="$1"
    local wad why standin blasphemer=0
    local -A queued=()
    local -a needed=() freedoom=() link_from=() link_to=()
    validate_server_name "$name" || die "Refusing unsafe server name: ${name}"
    [[ -d "${CFGDIR}/${name}" ]] || die "Config not found: ${CFGDIR}/${name}"
    mkdir -p "$WADDIR"
    MANUAL_WADS=()
    MANUAL_WHY=()
    local list
    list="$(server_wads "$name")" || return 1
    set_activity "Fetching wads for ${name}"
    debug "📦 Wads for ${name}"
    while IFS= read -r wad; do
        [[ -n "$wad" ]] || continue
        case "$wad" in .|..|*/*) manual_add "$wad" "use a file name"; continue ;; esac
        discard_bad_wad "$wad"
        why=""
        # A hard link shares the FreeDoom inode, so it is not "already the
        # user's wad". Only a different inode (or a name with no free stand-in)
        # is left untouched. A leftover symlink is replaced below.
        if standin="$(free_standin "$wad")"; then
            if wad_present "$wad" && [[ ! -L "${WADDIR}/${wad}" ]] \
                && ! same_inode "${WADDIR}/${wad}" "${WADDIR}/${standin}"; then
                debug "  ${wad} already in ${WADDIR}"
                continue
            fi
            link_from+=("$wad")
            link_to+=("$standin")
            wad="$standin"
            discard_bad_wad "$wad"
        elif ! is_freedoom_name "$wad" && [[ "$wad" != blasphem.wad ]] && wad_present "$wad"; then
            debug "  ${wad} already in ${WADDIR}"
            continue
        elif is_heretic_name "$wad"; then
            # No symlink. zserv will not load blasphem.wad through this name,
            # so the operator changes -iwad or supplies the real Heretic IWAD.
            manual_add "$wad" "set -iwad blasphem.wad, or replace ${wad} with the real Heretic IWAD"
            wad=blasphem.wad
            discard_bad_wad "$wad"
        elif [[ "${wad,,}" == "tnt.wad" || "${wad,,}" == "plutonia.wad" ]]; then
            why="Final Doom has no free IWAD"
        elif [[ "${wad,,}" == "hexen.wad" || "${wad,,}" == "hexdd.wad" || "${wad,,}" == "strife.wad" || "${wad,,}" == "strife1.wad" || "${wad,,}" == "voices.wad" ]]; then
            why="no finished free IWAD"
        fi
        if [[ -n "$why" ]]; then
            info "❌ ${wad} is not in ${WADDIR}"
            manual_add "$wad" "$why"
            continue
        fi
        # An alias and a direct request can resolve to the same member.
        [[ -z "${queued[$wad]:-}" ]] || continue
        queued["$wad"]=1
        if is_freedoom_name "$wad"; then
            freedoom+=("$wad")
        elif [[ "$wad" == blasphem.wad ]]; then
            blasphemer=1
        else
            needed+=("$wad")
        fi
    done <<<"$list"

    # One zip covers every missing FreeDoom member. A failed member is recorded
    # and the other names are still fetched afterwards.
    if ((${#freedoom[@]})); then
        fetch_iwad_archive FreeDoom "$FREEDOOM_VERSION" "$FREEDOOM_URL" "freedoom-$FREEDOOM_VERSION/" "${freedoom[@]}" || true
    fi
    if (( blasphemer )); then
        fetch_iwad_archive Blasphemer "$BLASPHEMER_VERSION" "$BLASPHEMER_URL" "" blasphem.wad || true
    fi
    local -a still=()
    for wad in "${needed[@]+"${needed[@]}"}"; do
        wad_present "$wad" && continue
        still+=("$wad")
    done
    if ((${#still[@]})); then
        fetch_wads_with_getwad "${still[@]}" || true
    fi
    # The commercial name is what -iwad asks for. Link it once the free file
    # is on disk, including when that file was already there and nothing was
    # downloaded. A real file under the commercial name is not replaced.
    local i
    for i in "${!link_from[@]}"; do
        if wad_present "${link_to[$i]}"; then
            link_commercial_name "${link_from[$i]}" "${link_to[$i]}" || true
        else
            manual_add "${link_from[$i]}" "free stand-in ${link_to[$i]} was not installed"
        fi
    done
    print_wad_summary "$name"
}

# BEGIN release helpers
# This block is also embedded in the published installer. Neither command
# needs a second shell script at runtime. Only callers choose the tag.
download_transport_error() {
    # curl handles timeouts and transient HTTP errors itself. Certificate
    # failures, HTTP errors and invalid content must not change the source.
    case "$1" in
        7|18|35|52|55|56) return 0 ;;
        *) return 1 ;;
    esac
}

# download_file URL STAGING_FILE [--attempts N] [curl options...]
# Callers select sources and validate the content before publishing it. Keep
# only the final curl write-out (e.g. the HTTP status) across transport retries.
download_file() {
    local url="$1" dest="$2" attempts=3 delay=1 attempt rc output
    shift 2
    if [[ "${1:-}" == --attempts ]]; then
        [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || return 2
        attempts="$2"
        shift 2
    fi
    for ((attempt=1; attempt<=attempts; attempt++)); do
        # Truncate rather than unlink between retries: mktemp may have
        # reserved this name in a shared temporary directory.
        : >"$dest" || return 1
        if output="$(curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 \
            --speed-limit 100 --speed-time 30 "$@" -o "$dest" -- "$url")"; then
            rc=0
            [[ -s "$dest" ]] && break
            rc=1
        else
            rc=$?
        fi
        download_transport_error "$rc" || break
        (( attempt < attempts )) || break
        info "↻ Retrying ${dest##*/} in ${delay}s (curl exit ${rc})"
        sleep "$delay"
        delay=$((delay * 2))
    done
    if (( rc != 0 )); then rm -f -- "$dest"; fi
    printf '%s' "$output"
    return "$rc"
}

GETWAD_API="${GETWAD_API:-https://api.github.com/repos/${GETWAD_REPO}/releases}"
GETWAD_DOWNLOAD_BASE="${RELEASE_PRIMARY_BASE:-${GETWAD_DOWNLOAD_BASE:-https://github.com/${GETWAD_REPO}/releases/download}}"
RELEASE_MIRROR_BASE="${RELEASE_MIRROR_BASE:-}"
RELEASE_FALLBACK=0
RELEASE_API_AVAILABLE=1

# Read hashes as data, never as filenames to open. Only callers supply the
# asset and destination paths. Duplicate entries make the manifest ambiguous.
declare -A RELEASE_HASH=()
release_manifest() {
    local sums="$RELEASE_STAGE/SHA256SUMS" line asset digest
    [[ "$RELEASE_TAG" =~ ^v[0-9]+[.][0-9]+[.][0-9]+$ ]] || die "Invalid release tag: $RELEASE_TAG"
    RELEASE_BASE="${GETWAD_DOWNLOAD_BASE%/}/$RELEASE_TAG"
    if [[ -n "$RELEASE_BUNDLE" ]]; then
        sums="$RELEASE_BUNDLE/SHA256SUMS"
        [[ -s "$sums" ]] || die "Missing $sums"
    elif [[ ! -f "$sums" ]]; then
        # A mirror supplies payloads, never the checksums used to trust them.
        if ! download_primary_asset SHA256SUMS; then
            (( RELEASE_FALLBACK )) && github_release_endpoints || die "Could not fetch $RELEASE_BASE/SHA256SUMS"
            info "Using published GitHub SHA256 digests ($RELEASE_TAG)"
            github_release_sums "$@" >"$sums" || die "Could not verify release metadata for $RELEASE_TAG"
        fi
    fi
    RELEASE_HASH=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^([0-9a-f]{64})[[:blank:]][[:blank:]]([a-zA-Z0-9][a-zA-Z0-9._-]*)$ ]] ||
            die "Invalid SHA256SUMS for $RELEASE_TAG"
        digest="${BASH_REMATCH[1]}"
        asset="${BASH_REMATCH[2]}"
        [[ -z "${RELEASE_HASH[$asset]:-}" ]] || die "Duplicate checksum for $asset"
        if [[ "$asset" == zserv-hosting-*.tar.gz && "$asset" != "zserv-hosting-$RELEASE_TAG.tar.gz" ]]; then
            die "Archive $asset does not belong to $RELEASE_TAG"
        fi
        RELEASE_HASH[$asset]="$digest"
    done <"$sums"
    for asset in "$@"; do
        [[ -n "${RELEASE_HASH[$asset]:-}" ]] || die "Missing SHA256SUMS entry for $asset"
    done
}

# The staging directory holds only changed files. Validate every download
# before publishing any of them, including when a version number is unchanged.
stage_asset() {
    local asset="$1" target="$2" file="$RELEASE_STAGE/$1" expected="${RELEASE_HASH[$1]}"
    if [[ -f "$target" && -s "$target" && "$(sha256_file "$target")" == "$expected" ]]; then
        return 0
    fi
    if [[ -n "$RELEASE_BUNDLE" ]]; then
        cp -- "$RELEASE_BUNDLE/$asset" "$file" || die "Missing release file: $asset"
    else
        info "⬇️  $asset ($RELEASE_TAG)"
        fetch_release_asset "$asset" "${3:-$RELEASE_MIRROR_BASE}" || die "Download failed: $RELEASE_BASE/$asset"
    fi
    [[ -s "$file" && "$(sha256_file "$file")" == "$expected" ]] || die "SHA256 mismatch: $asset ($RELEASE_TAG)"
}

# Use a sibling temporary file even when TMPDIR is on another filesystem.
publish_asset() {
    local asset="$1" target="$2" mode="$3" tmp
    if [[ ! -f "$RELEASE_STAGE/$asset" ]]; then
        if [[ "$mode" == 755 && ! -x "$target" ]]; then chmod 755 -- "$target"; fi
        return 0
    fi
    tmp="$(mktemp "${target}.new.XXXXXX")" || die "Cannot stage $target"
    if ! install -m "$mode" -- "$RELEASE_STAGE/$asset" "$tmp" || ! mv -fT -- "$tmp" "$target"; then
        rm -f -- "$tmp"
        die "Cannot install $target"
    fi
    info "✅ Installed $target"
}

stage_manager() {
    local target="$1" script got
    stage_asset "$MANAGER_NAME" "$target"
    script="$RELEASE_STAGE/$MANAGER_NAME"
    [[ -f "$script" ]] || script="$target"
    got="$(manager_version_of "$script" || true)"
    [[ "$got" == "${RELEASE_TAG#v}" ]] || die "Manager version ${got:-missing} does not match $RELEASE_TAG"
    bash -n "$script" || die "Invalid manager script: $script"
}

stage_getwad() {
    local stamp="$BINDIR/getwad.version" ini="$BINDIR/getwad.ini" have="" offered
    local baseline="$BINDIR/.getwad.ini.sha256" saved="" expected="${RELEASE_HASH[getwad.ini]}"
    [[ ! -f "$stamp" ]] || have="$(cat "$stamp")"
    stage_asset getwad.version "$stamp"
    offered="$have"
    [[ ! -f "$RELEASE_STAGE/getwad.version" ]] || offered="$(cat "$RELEASE_STAGE/getwad.version")"
    [[ "$offered" =~ ^[0-9]+([.][0-9]+)*$ ]] || die "Invalid getwad.version for $RELEASE_TAG"
    if [[ -x "$GETWAD_BIN" && "$have" =~ ^[0-9]+([.][0-9]+)*$ ]] && version_gt "$have" "$offered"; then
        info "Keeping newer GetWAD $have"
        rm -f -- "$RELEASE_STAGE/getwad.version"
        return 0
    fi
    stage_asset getwad "$GETWAD_BIN" "${GETWAD_MIRROR_BASE:-}"
    # GetWAD itself rewrites the search list. Replace only a known stock ini.
    [[ ! -f "$baseline" ]] || saved="$(cat "$baseline")"
    if getwad_ini_is_local "$ini" "$saved" "$expected"; then
        info "Keeping local settings in $ini"
    else
        stage_asset getwad.ini "$ini"
        if [[ "$saved" != "$expected" ]]; then
            printf '%s\n' "$expected" >"$RELEASE_STAGE/.getwad.ini.sha256"
        fi
    fi
}

publish_getwad() {
    mkdir -p -- "$BINDIR"
    publish_asset getwad "$GETWAD_BIN" 755
    publish_asset getwad.ini "$BINDIR/getwad.ini" 644
    publish_asset .getwad.ini.sha256 "$BINDIR/.getwad.ini.sha256" 600
    publish_asset getwad.version "$BINDIR/getwad.version" 644
}

# Keep explicitly configured API and release servers authoritative.
github_release_endpoints() {
    [[ -z "${RELEASE_PRIMARY_BASE:-}" && "$GETWAD_API" == "https://api.github.com/repos/$GETWAD_REPO/releases" &&
        "${GETWAD_DOWNLOAD_BASE%/}" == "https://github.com/$GETWAD_REPO/releases/download" ]]
}

# Updates reuse the response that selected the release. A standalone installer
# has a tag stamped at packaging time and must never resolve /latest.
github_release_sums() {
    local page="$RELEASE_STAGE/release.json"
    if [[ ! -s "$page" ]]; then
        download_file "$GETWAD_API/tags/$RELEASE_TAG" "$page" \
            -H 'Accept: application/vnd.github+json' -H 'User-Agent: zserv-hosting' || return 1
    fi
    python3 - "$page" "$RELEASE_TAG" "$@" <<'PY'
import json, re, sys

path, tag, *names = sys.argv[1:]
with open(path) as stream:
    release = json.load(stream)
assets = release.get("assets")
if release.get("tag_name") != tag or not isinstance(assets, list):
    sys.exit(f"Invalid GitHub release metadata for {tag}")
for name in names:
    matches = [a.get("digest") for a in assets if isinstance(a, dict) and a.get("name") == name]
    digest = matches[0] if len(matches) == 1 else None
    if not isinstance(digest, str) or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        sys.exit(f"Missing or invalid GitHub SHA256 digest for {name} ({tag})")
    print(f"{digest[7:]}  {name}")
PY
}

# Only verbatim copies in the release can come from the tagged source tree.
declare -A RELEASE_SOURCE=(
    [zserv_manager.sh]=src/zserv_manager.sh
    [template.cfg]=templates/server/template.cfg
    [template.rsp]=templates/server/template.rsp
    [coop.cfg]=examples/servers/coop/coop.cfg
    [coop.rsp]=examples/servers/coop/coop.rsp
    [getwad.version]=src/getwad/VERSION
    [getwad.ini]=templates/getwad/getwad.ini
    [getwad-COPYING]=src/getwad/COPYING
    [LICENSE]=LICENSE
)

# Remember a transport failure for the rest of this release only. Files with
# no alternative still need the primary, even when another transfer failed.
download_primary_asset() {
    local rc
    download_file "$RELEASE_BASE/$1" "$RELEASE_STAGE/$1" && return 0
    rc=$?
    download_transport_error "$rc" && RELEASE_FALLBACK=1
    return "$rc"
}

fetch_release_asset() {
    local asset="$1" file="$RELEASE_STAGE/$1" mirror="$2" rc
    local source="${RELEASE_SOURCE[$1]:-}"
    # A build product without a mirror gets both rounds on the primary.
    if [[ -z "$mirror" && -z "$source" ]]; then
        download_file "$RELEASE_BASE/$asset" "$file" --attempts 6
        return
    fi
    if (( ! RELEASE_API_AVAILABLE )) || ! github_release_endpoints; then
        if [[ -z "$mirror" ]]; then download_primary_asset "$asset"; return; fi
        source=""
    fi
    if (( ! RELEASE_FALLBACK )); then
        download_primary_asset "$asset" && return 0
        rc=$?
        (( RELEASE_FALLBACK )) || return "$rc"
    fi
    if [[ -n "$mirror" ]]; then
        info "Using the release mirror for $asset ($RELEASE_TAG)"
        download_file "${mirror%/}/$RELEASE_TAG/$asset" "$file" && return 0
        rc=$?
        [[ -n "$source" ]] || return "$rc"
        download_transport_error "$rc" || return "$rc"
    fi
    info "Using the GitHub API for $asset ($RELEASE_TAG)"
    download_file "${GETWAD_API%/releases}/contents/$source?ref=$RELEASE_TAG" "$file" \
        -H 'Accept: application/vnd.github.raw+json' -H 'User-Agent: zserv-hosting'
}
# END release helpers

# A trusted static server exposes the public manifest at latest/SHA256SUMS.
# Read it once, then use its archive tag for all subsequent downloads.
latest_manifest_tag() {
    local sums="$RELEASE_STAGE/SHA256SUMS"
    download_file "${LATEST_BASE%/}/SHA256SUMS" "$sums" || return 1
    sed -nE 's/^[0-9a-f]{64}  zserv-hosting-(v[0-9]+\.[0-9]+\.[0-9]+)\.tar\.gz$/\1/p' "$sums"
}

latest_manager_tag() {
    local page="$RELEASE_STAGE/release.json" code tag rc
    if [[ -n "${RELEASE_PRIMARY_BASE:-}" ]]; then
        tag="$(latest_manifest_tag)" || return 1
    elif code="$(download_file "$GETWAD_API/latest" "$page" -w '%{http_code}' \
        -H 'Accept: application/vnd.github+json' -H 'User-Agent: zserv-hosting')"; then
        tag="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])' <"$page")" || return 1
    else
        rc=$?
        if [[ "$code" == 403 || "$code" == 429 ]]; then
            info "GitHub API returned $code; resolving the release from SHA256SUMS"
        elif download_transport_error "$rc" && github_release_endpoints; then
            info "GitHub API download failed (curl exit $rc); resolving the release from SHA256SUMS"
        else
            return 1
        fi
        tag="$(latest_manifest_tag)" || return 1
    fi
    [[ "$tag" =~ ^v[0-9]+[.][0-9]+[.][0-9]+$ ]] || return 1
    printf '%s\n' "$tag"
}

update_release() {
    local target current="" version update_manager=0 update_wad=0
    local RELEASE_TAG RELEASE_BUNDLE="" RELEASE_BASE
    local -a required=()
    need_cmd sha256sum
    target="$(manager_path)"
    if [[ "$1" != update-getwad ]]; then
        [[ -f "$target" ]] || die "No installed script at $target. Run the installer first."
        current="$(manager_version_of "$target" || true)"
        [[ "$current" =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]] || die "Invalid installed MANAGER_VERSION"
    fi
    RELEASE_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/zserv-release.XXXXXX")"
    RELEASE_TAG="$(latest_manager_tag)" || die "Could not determine the latest release for ${RELEASE_PRIMARY_BASE:-$GETWAD_REPO}"
    # The latest manifest is already staged when the API is unavailable.
    [[ -s "$RELEASE_STAGE/release.json" ]] || RELEASE_API_AVAILABLE=0
    version="${RELEASE_TAG#v}"
    if [[ -n "$current" ]] && ! version_gt "$current" "$version"; then
        update_manager=1
        required+=("$MANAGER_NAME")
    fi
    if [[ "$1" != update-self ]]; then
        update_wad=1
        required+=(getwad.version getwad getwad.ini)
    fi
    (( ${#required[@]} )) || return 0
    release_manifest "${required[@]}"
    if (( update_manager )); then stage_manager "$target"; fi
    if (( update_wad )); then stage_getwad; fi

    # No live files change until all selected downloads have passed validation.
    if [[ -f "$RELEASE_STAGE/$MANAGER_NAME" ]]; then
        cp -p -- "$target" "$target.$current"
        info "Manager $current → $version (backup: $target.$current)"
    fi
    if (( update_wad )); then publish_getwad; fi
    if (( update_manager )); then
        publish_asset "$MANAGER_NAME" "$target" 755
        restart_daemon_if_version_changed "$target" "$current"
    fi
}

# ---------------------------------------------------------------------------
# Public slots
#
# A slot is a directory under WEBDIR, written by the page. These commands
# fetch its wads and open or close its session. They never read CFGDIR, so a
# name that exists only as a permanent server is not a slot.
# ---------------------------------------------------------------------------

web_slot_dir() {
    local name="$1"
    validate_server_name "$name" || return 1
    [[ -f "${WEB_CFG}/slots/${name}" && ! -L "${WEB_CFG}/slots/${name}" ]] || return 1
    [[ -d "${WEBDIR}/${name}" && ! -L "${WEBDIR}/${name}" ]] || return 1
    printf '%s\n' "${WEBDIR}/${name}"
}

web_note() {
    local name="$1" text="$2"
    mkdir -p "${WEBDIR}/${name}"
    printf '%s\n' "$text" > "${WEBDIR}/${name}/state"
}

web_start() {
    # Scope the server helpers to the validated slot, including port checks.
    local name="$1" dir="$2" CFGDIR="$WEBDIR"
    [[ -f "$dir/$name.cfg" && ! -L "$dir/$name.cfg" && -f "$dir/$name.rsp" && ! -L "$dir/$name.rsp" ]] || return 1
    if session_running "$name"; then
        printf 'already running\n'
        return 0
    fi
    if [[ ! -x "$ZSERV_BIN" ]]; then
        web_note "$name" "zserv binary missing"
        return 1
    fi
    if ! check_server_port "$name"; then
        web_note "$name" "port unavailable"
        return 1
    fi
    kill_session_if_any "$name"
    web_note "$name" "downloading wads"
    if ! run_server "$name" web; then
        web_note "$name" "not started"
        return 1
    fi
    web_note "$name" "running"
    printf 'running\n'
}

web_stop() {
    local name="$1"
    kill_session_if_any "$name"
    web_note "$name" "stopped"
    printf 'stopped\n'
}

web_status() {
    local name="$1" note=""
    if session_running "$name"; then
        printf 'running\n'
        return 0
    fi
    [[ -f "${WEBDIR}/${name}/state" ]] && note="$(head -n 1 "${WEBDIR}/${name}/state")"
    [[ "$note" != running ]] || note="not running"
    printf '%s\n' "${note:-free}"
}

web_console() {
    local name="$1" pane_text="" hard=""
    case "$SESSION_TYPE" in
        screen)
            hard="${WEBDIR}/${name}/hardcopy"
            screen -S "$name" -X hardcopy -h "$hard" >/dev/null 2>&1 || true
            [[ -f "$hard" ]] && pane_text="$(cat "$hard")"
            rm -f -- "$hard"
            ;;
        tmux)
            pane_text="$(tmux capture-pane -p -t "=$name" -S -200 2>/dev/null || true)"
            ;;
    esac
    printf '%s\n' "$pane_text"
}

# zserv_web.py next to this script, or the installed copy under USERBIN.
web_page_script() {
    local dir candidate
    dir="$(dirname "$(self_path)")"
    for candidate in "${dir}/zserv_web.py" "${USERBIN}/zserv_web.py"; do
        [[ -f "$candidate" ]] || continue
        printf '%s\n' "$candidate"
        return 0
    done
    return 1
}

# Started inside the daemon's process group, so daemon stop's signal reaches
# it. The page binds the configured address. WEB=0 leaves it down.
web_page_start() {
    local script py
    [[ "$WEB" == "1" ]] || return 0
    script="$(web_page_script)" || {
        daemon_log "web page is not installed"
        return 0
    }
    py="$(command -v python3 || true)"
    [[ -n "$py" ]] || return 0
    (
        exec 8>&- 9>&-
        INSTALL_DIR="$INSTALL_DIR" WEB_RUN="$WEBDIR" WEB_CFG="$WEB_CFG" WADDIR="$WADDIR" \
            ZSERV_BIN="$ZSERV_BIN" ZSERV_MANAGER="$(self_path)" \
            WEB_BIND="$WEB_BIND" WEB_PORT="$WEB_PORT" SESSION_TYPE="$SESSION_TYPE" \
            WEB_ALLOWED_NETWORKS="$WEB_ALLOWED_NETWORKS" WEB_ALLOWED_HOSTS="$WEB_ALLOWED_HOSTS" \
            WEB_TIMEOUT="$WEB_TIMEOUT" WEB_MAX_CLIENTS="$WEB_MAX_CLIENTS" WEB_CAPTCHA_TTL="$WEB_CAPTCHA_TTL" \
            exec "$py" "$script" --serve
    ) >>"${LOGDIR}/web.log" 2>&1 &
    daemon_log "starting web page on ${WEB_BIND}:${WEB_PORT}; see ${LOGDIR}/web.log"
}

web_main() {
    local sub="${1:-}" name="${2:-}" dir
    [[ -z "${3:-}" ]] || die "Usage: $0 web start|stop|status|console <slot>"
    case "$sub" in
        start|stop|status|console)
            [[ -n "$name" ]] || die "Usage: $0 web ${sub} <slot>"
            ;;
        *)
            die "Usage: $0 web start|stop|status|console <slot>"
            ;;
    esac
    dir="$(web_slot_dir "$name")" || { printf 'no such slot\n'; return 1; }
    require_session
    # A separate multiplexer namespace keeps a matching permanent name out
    # of web status, stop and console operations.
    case "$SESSION_TYPE" in
        tmux)
            unset TMUX
            tmux() { command tmux -S "${WEBDIR}/tmux.sock" "$@"; }
            ;;
        screen)
            export SCREENDIR="${WEBDIR}/screen"
            mkdir -p -- "$SCREENDIR"
            chmod 700 -- "$SCREENDIR"
            ;;
    esac
    if [[ "$sub" == start || "$sub" == stop ]]; then
        exec 9>"$dir/.operation.lock"
        flock -n 9 || { printf 'slot busy\n'; return 1; }
    fi
    case "$sub" in
        start) web_start "$name" "$dir" ;;
        stop) web_stop "$name" ;;
        status) web_status "$name" ;;
        console) web_console "$name" ;;
    esac
}

# ---------------------------------------------------------------------------
# Help and entrypoint
# ---------------------------------------------------------------------------

print_help() {
    local hint
    hint="$(manager_path)"
    cat <<EOF
zserv-hosting $MANAGER_VERSION
Usage: ${MANAGER_NAME} <command> [options]

This script does not install itself. First install is:
  curl -fsSL ${LATEST_BASE}/${INSTALLER_NAME} | bash
From the root of a checkout:
  ./src/${INSTALLER_NAME}

Commands:
  daemon start        Run the manager as a daemon if it is not already running
  daemon stop         Stop the daemon and leave server sessions as they are
  daemon restart      Stop the daemon, then start it again
  daemon status       Say whether the daemon is up, then list the servers
  enable <name>|--all   Remove nostart; start the daemon if needed
  disable <name>|--all  Create nostart; the daemon stops disabled servers
  start <name>        Fetch wads, then start that server if it is down
  start --all         Delete stopped, then start every server that is down
  stop <name>         Stop that server and keep the daemon from starting it
  stop --all          Stop every server and keep them down
  restart <name>      Stop that server, then start it if its wads are in place
  restart --all       Delete stopped, restart servers that are up, start the ones that are down
  status              Show each server directory and its session state
                      A start still fetching wads prints that line first
  update              Update the manager, zserv, and getwad
  update-self         Check and refresh the installed manager against the latest release SHA256SUMS
                      Restarts the daemon when the installed version changes
  update-zserv        Download the latest linux26 zserv and replace it if newer
  update-getwad       Fetch changed GetWAD files from the latest manager release
  getwads --all       Download missing wads for every server. Skip files already present. One failure does not stop the rest. Prints what to copy by hand
  getwads <name>      Same, for one server, then return
  rotate              Copytruncate logs, gzip the copies, drop archives older than 30 days
  web start <slot>    Fetch wads and start the slot under ${WEBDIR}/<slot>
  web stop <slot>     Stop that slot's session
  web status <slot>   Print one line: running, or the note left by the last start
  web console <slot>  Print the session pane
  help                Show this message

A server is a directory ${CFGDIR}/<name>/ containing <name>.cfg and <name>.rsp.
Enable and disable apply to servers in ${CFGDIR} and preserve stopped.
Use start or restart to clear stopped on an enabled server.
Names may contain letters, digits, '.', '_' and '-'.

Environment (all optional):
  INSTALL_DIR     Root directory (default: ${INSTALL_DIR})
  USERBIN         Where the manager is installed (default: ${USERBIN})
  MAXCRASH        Start failures before the daemon backs off (default: ${MAXCRASH})
  RESTART_DELAY   Seconds of backoff per failure after that (default: ${RESTART_DELAY})
  DAEMON_INTERVAL Seconds between config checks (default: ${DAEMON_INTERVAL})
  DAEMON_REPLY_TIMEOUT  Seconds to wait for a daemon reply (default: ${DAEMON_REPLY_TIMEOUT})
  CONFIG_SETTLE   Seconds a config edit must sit still (default: ${CONFIG_SETTLE})
  LOG_DEBUG       1 also logs checks that changed nothing (default: ${LOG_DEBUG})
  SESSION_TYPE    Force 'tmux' or 'screen' (default: tmux if present, else screen)
  WEB             1 starts the slot page with the daemon (default: 0)
  WEB_CFG         Web slot templates and definitions (default: ${WEB_CFG})
  WEBDIR          Web slot runtime directory (default: ${WEBDIR})
  WEB_BIND        Address the page listens on (default: 127.0.0.1)
  WEB_PORT        Port of the page (default: 8092)
  WEB_ALLOWED_NETWORKS  Comma-separated client IPs or CIDRs; required off loopback
  WEB_ALLOWED_HOSTS     Extra HTTP hostnames, comma-separated
  WEB_TIMEOUT           Inactive HTTP socket timeout (default: 15 seconds)
  WEB_MAX_CLIENTS       Simultaneous HTTP connections (default: 64)
  WEB_CAPTCHA_TTL       Captcha token lifetime (default: 300 seconds)
  ZSERV_BIN       zserv binary (default: ${ZSERV_BIN})
  GETWAD_BIN      getwad binary (default: ${GETWAD_BIN})
  GETWAD_REPO     GitHub repo of the v* releases (default: ${GETWAD_REPO})
  RELEASE_PRIMARY_BASE Trusted release root with latest/ and vX.Y.Z/ directories instead of GitHub
  RELEASE_MIRROR_BASE Optional fallback directory containing vX.Y.Z release files
  GETWAD_MIRROR_BASE  Optional GetWAD binary mirror (overrides RELEASE_MIRROR_BASE for getwad)

A server starts only when every -iwad, -file and optional_wads file is ready
in ${WADDIR}. Each .wad is checked before use.

Cron, written by ${INSTALLER_NAME} for the current user:
  @reboot          daemon start
  every 10 minutes daemon start
  Wednesday 00:00  update
  Wednesday 01:00  rotate

start, stop, and restart are handled by the daemon. A daemon start while
one is already running does nothing. The daemon watches cfg/ and restarts
a server whose cfg or rsp changed.

Examples:
  ${hint} status
  ${hint} update
  ${hint} update-self
EOF
}

main() {
    local cmd="${1:-help}"
    case "$cmd" in
        help|--help|-h) print_help; return 0 ;;
        install)
            die "Install lives in ${INSTALLER_NAME}, not here. Run: curl -fsSL ${LATEST_BASE}/${INSTALLER_NAME} | bash"
            ;;
    esac
    require_system
    case "$cmd" in
        daemon)
            [[ $# -eq 2 ]] || die "Usage: $0 daemon start|stop|restart|status"
            case "${2:-}" in
                start) daemon_start ;;
                stop) daemon_stop ;;
                restart) daemon_stop; daemon_start ;;
                status) daemon_status ;;
                run) daemon_main ;; # Internal detached process.
                *) die "Usage: $0 daemon start|stop|restart|status" ;;
            esac
            ;;
        enable|disable)
            [[ $# -eq 2 && -n "${2:-}" ]] || die "Usage: $0 ${cmd} <server-name>|--all"
            set_servers_enabled "$cmd" "$2"
            ;;
        start-all|stop-all)
            # Keep the no-argument cron aliases on the normal daemon path.
            [[ $# -eq 1 ]] || die "Usage: $0 ${cmd%-all} <server-name> | $0 ${cmd%-all} --all"
            ensure_daemon_and_request "${cmd%-all}" --all
            ;;
        start|stop|restart|getwads)
            [[ $# -eq 2 && -n "${2:-}" ]] || die "Usage: $0 $cmd <server-name> | $0 $cmd --all"
            if [[ "$cmd" == getwads ]]; then
                local list name failed=0
                list="$(resolve_server_selector "$2")" || return 1
                [[ -n "$list" ]] || die "No server directories in ${CFGDIR}"
                while IFS= read -r name; do
                    ensure_wads_for "$name" || failed=1
                done <<<"$list"
                return "$failed"
            fi
            ensure_daemon_and_request "$cmd" "$2"
            ;;
        status) status_servers ;;
        update) update_release update; update_zserv ;;
        update-self|update-getwad) update_release "$cmd" ;;
        update-zserv) update_zserv ;;
        rotate) rotate_logs ;;
        web) web_main "${@:2}" ;;
        *)
            log "❌ Unknown command: ${cmd}"
            log "Run: $0 help"
            return 1
            ;;
    esac
}

main "$@"


