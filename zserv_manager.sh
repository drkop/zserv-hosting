#!/usr/bin/env bash
#
# Change this before tagging a release. The tag must be v<this number>.
MANAGER_VERSION="1.0.10"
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
# which keeps its own license (getwad/COPYING).
#
# Each server lives in its own directory under $INSTALL_DIR/cfg/<name>/.
# ZDaemon cannot run two instances from the same directory.

set -euo pipefail

umask 077

# ---------------------------------------------------------------------------
# Paths and defaults. Override any of these in the environment.
# ---------------------------------------------------------------------------

INSTALL_DIR="${INSTALL_DIR:-${HOME}/zserv-hosting}"
BINDIR="${BINDIR:-${INSTALL_DIR}/bin}"
CFGDIR="${CFGDIR:-${INSTALL_DIR}/cfg}"
WADDIR="${WADDIR:-${INSTALL_DIR}/wads}"
LOGDIR="${LOGDIR:-${INSTALL_DIR}/logs}"
RUNDIR="${RUNDIR:-${INSTALL_DIR}/run}"
ZSERV_BIN="${ZSERV_BIN:-${BINDIR}/zserv}"
GETWAD_BIN="${GETWAD_BIN:-${BINDIR}/getwad}"
MAXCRASH="${MAXCRASH:-10}"
RESTART_DELAY="${RESTART_DELAY:-10}"
USERBIN="${USERBIN:-${HOME}/bin}"
MANAGER_NAME="zserv_manager.sh"
INSTALLER_NAME="zserv_manager_install.sh"
ZSERV_DOWNLOADS_URL="${ZSERV_DOWNLOADS_URL:-https://www.zdaemon.org/?CMD=downloads}"
# GitHub repo that publishes the v* release. getwad is one file of that release.
GETWAD_REPO="${GETWAD_REPO:-drkop/zserv-hosting}"
GETWAD_API="${GETWAD_API:-https://api.github.com/repos/${GETWAD_REPO}/releases}"
# releases/latest/download/<file> follows the release GitHub marks latest.
# releases/download/latest/<file> is a 404: "latest" is a flag, not a tag.
LATEST_BASE="${LATEST_BASE:-https://github.com/${GETWAD_REPO}/releases/latest/download}"
# FreeDoom is the free stand-in for commercial id Software IWADs.
FREEDOOM_VERSION="${FREEDOOM_VERSION:-0.12.1}"
FREEDOOM_URL="${FREEDOOM_URL:-https://github.com/freedoom/freedoom/releases/download/v${FREEDOOM_VERSION}/freedoom-${FREEDOOM_VERSION}.zip}"
# Blasphemer is the free Heretic IWAD. zserv only accepts it under its own name.
BLASPHEMER_VERSION="${BLASPHEMER_VERSION:-0.1.8}"
# Extensions a downloaded archive may contribute. zserv loads wad.
# pk3 is a Skulltag package and is not in this list. Override with a
# space-separated list, for example WAD_EXTENSIONS=".wad .deh".
WAD_EXTENSIONS="${WAD_EXTENSIONS:-.wad}"
BLASPHEMER_URL="${BLASPHEMER_URL:-https://github.com/Blasphemer/blasphemer/releases/download/v${BLASPHEMER_VERSION}/blasphem-${BLASPHEMER_VERSION}.zip}"

# Populated by detect_session_type. An inherited empty value is "auto".
SESSION_TYPE="${SESSION_TYPE:-}"

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

die() {
    echo "❌ $*" >&2
    exit 1
}

info() {
    echo "$*" >&2
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

manager_path() {
    printf '%s/%s\n' "$USERBIN" "$MANAGER_NAME"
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
    [[ -d "$cfgdir" ]] || return 1
    [[ -e "${cfgdir}/nostart" ]] && return 1
    [[ -f "${cfgdir}/${name}.cfg" && -f "${cfgdir}/${name}.rsp" ]]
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
     sudo apt-get install tmux curl unzip tar binutils cron gzip util-linux iproute2
     sudo dpkg --add-architecture i386
     sudo apt-get update
     sudo apt-get install libc6-i386 libstdc++6:i386
EOF
            ;;
        fedora|rhel|centos|rocky|almalinux|ol)
            cat <<'EOF' >&2
   RHEL family (Fedora, RHEL, CentOS, Rocky, Alma):
     sudo dnf install tmux curl unzip tar binutils cronie gzip util-linux iproute
     sudo dnf install glibc.i686 libstdc++.i686
EOF
            ;;
        arch|manjaro|endeavouros|garuda)
            cat <<'EOF' >&2
   Arch family:
     sudo pacman -S tmux curl unzip tar binutils cronie gzip util-linux iproute2
   Enable [multilib] in /etc/pacman.conf, then:
     sudo pacman -S lib32-glibc lib32-gcc-libs
EOF
            ;;
        gentoo)
            cat <<'EOF' >&2
   Gentoo:
     sudo emerge --ask app-misc/tmux net-misc/curl app-arch/unzip app-arch/tar sys-devel/binutils sys-process/cronie app-arch/gzip sys-apps/util-linux sys-apps/iproute2
     # ABI_X86="32 64" must be set for sys-libs/glibc and sys-devel/gcc
     sudo emerge --ask sys-libs/glibc sys-devel/gcc
EOF
            ;;
        opensuse*|sles|sled)
            cat <<'EOF' >&2
   openSUSE:
     sudo zypper install tmux curl unzip tar binutils cron gzip util-linux iproute2
     sudo zypper install glibc-32bit libstdc++6-32bit
EOF
            ;;
        *)
            cat <<'EOF' >&2
   This distribution was not recognized. Install tmux (or screen), curl,
   unzip, tar, strings, crontab, flock, gzip, ss, and the 32-bit glibc dynamic
   linker. The linker must be /lib/ld-linux.so.2 afterwards.
EOF
            ;;
    esac
}

# One readiness pass for everything the manager and zserv need.
# help is the only command that skips it.
require_system() {
    local -a missing=()
    local tool id="(os-release not found)"
    for tool in curl tar unzip strings crontab flock gzip install; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    if ! command -v tmux >/dev/null 2>&1 && ! command -v screen >/dev/null 2>&1; then
        missing+=("tmux or screen")
    fi
    i386_loader_present || missing+=("32-bit loader /lib/ld-linux.so.2")
    ((${#missing[@]} == 0)) && return 0

    [[ -r /etc/os-release ]] && id="$(. /etc/os-release && printf '%s' "${ID:-unknown}")"
    echo "❌ This system is not ready to run zserv-hosting." >&2
    echo "   Missing: ${missing[*]}" >&2
    echo >&2
    print_install_hints "$id"
    exit 1
}

checksum_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        md5sum "$1" | awk '{print $1}'
    fi
}

with_lock() {
    local lockfile="${RUNDIR}/manager.lock"
    mkdir -p "$RUNDIR"
    exec 9>"$lockfile"
    if command -v flock >/dev/null 2>&1; then
        flock -n 9 || die "Another zserv_manager operation is already running"
    fi
}

list_server_names() {
    local cfgdir name
    [[ -d "$CFGDIR" ]] || return 0
    shopt -s nullglob
    for cfgdir in "${CFGDIR}"/*/; do
        name="$(basename "$cfgdir")"
        validate_server_name "$name" || continue
        printf '%s\n' "$name"
    done
    shopt -u nullglob
}

session_running() {
    local name="$1"
    case "$SESSION_TYPE" in
        tmux)
            tmux has-session -t "=$name" 2>/dev/null
            ;;
        screen)
            # Match the session name exactly, not as a substring.
            screen -ls 2>/dev/null | grep -Eq "(^|[[:space:]])${name}[[:space:]]"
            ;;
    esac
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
echo "[\$(date '+%F %T')] Ensuring wads for \$name"
"\$manager" getwads "\$name" || true

# exec, not a child. The i386 zserv console attaches to the pty only when
# zserv itself is the tmux/screen process. A shell that waits on it keeps the
# pane and the console never shows. A crash ends the session; the next start,
# including the ten-minute watchdog, opens a new one. That is the restart.
echo "[\$(date '+%F %T')] Starting \$name" | tee -a "\$crashlog"
exec "\$zserv" -waddir "\$waddir" @"\$rspfile"
EOF
    chmod 700 "$launcher"
    printf '%s\n' "$launcher"
}

server_port() {
    local name="$1"
    local rsp="${CFGDIR}/${name}/${name}.rsp"
    local line token prev="" port=""
    [[ -f "$rsp" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line%%//*}"
        # shellcheck disable=SC2086
        for token in $line; do
            token="${token%\"}"
            token="${token#\"}"
            if [[ "$prev" == "-port" ]]; then
                port="$token"
            elif [[ "$token" == -port?* ]]; then
                port="${token#-port}"
            fi
            prev="$token"
        done
    done <"$rsp"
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

require_server_port() {
    local name="$1" port
    command -v ss >/dev/null 2>&1 || die "ss is not installed (package iproute2). Cannot check whether the server port is free."
    port="$(server_port "$name")" || die "Server ${name} has no valid -port in ${name}.rsp"
    if ! port_is_free "$port"; then
        die "TCP or UDP port ${port} is already in use. ${name} was not started."
    fi
    info "✅ Port ${port} is free for ${name}"
}

run_server() {
    local name="$1"
    local launcher

    validate_server_name "$name" || { echo "❌ Refusing unsafe server name: ${name}" >&2; return 1; }
    server_enabled "$name" || { echo "❌ Server '${name}' is missing files or has nostart" >&2; return 1; }
    [[ -x "$ZSERV_BIN" ]] || die "zserv binary is not executable: ${ZSERV_BIN}"
    # Every name the config asks for has to be on disk before the session
    # exists. optional_wads is optional for a client, not for this server:
    # it was listed because the server is going to use it.
    ensure_wads_for "$name" || true
    if ! required_wads_ready "$name"; then
        echo "❌ ${name} was not started. -iwad, -file and optional_wads are not all in ${WADDIR}." >&2
        return 1
    fi
    require_server_port "$name"

    mkdir -p "${CFGDIR}/${name}/log"
    launcher="$(write_launcher "$name")"
    info "🚀 Launching '${name}' using ${SESSION_TYPE}"

    case "$SESSION_TYPE" in
        tmux)
            # remain-on-exit keeps the pane after zserv (now the pane process
            # via exec) exits, so the console is still there to read.
            # fd 9 holds flock for the whole start pass. Close it before tmux
            # runs. A redirect on the tmux command itself is too late when that
            # client is the tmux server: the session already inherited 9, and
            # the next start, including the watchdog, reports the lock as busy.
            (
                exec 9>&-
                tmux new-session -d -s "$name" -- "$launcher"
            )
            tmux set-option -t "$name" remain-on-exit on
            ;;
        screen)
            # zombie: the window stays, showing zserv's last screen, until quit.
            (
                exec 9>&-
                screen -dmS "$name" "$launcher"
            )
            screen -S "$name" -X zombie fe
            ;;
    esac
}

# One server, or every directory when the selector is --all.
# A directory may itself be named "all". The flag, not the directory, means
# every server. An unknown name is an error; a disabled one is skipped.
resolve_server_selector() {
    local selector="${1:-}"
    local name found=0
    if [[ -z "$selector" ]]; then
        echo "❌ Name the server, or pass --all. Run: $0 help" >&2
        return 1
    fi
    if [[ "$selector" == "--all" ]]; then
        list_server_names
        return 0
    fi
    if ! validate_server_name "$selector"; then
        echo "❌ Refusing unsafe server name: ${selector}" >&2
        return 1
    fi
    while IFS= read -r name; do
        [[ "$name" == "$selector" ]] && found=1
    done < <(list_server_names)
    if (( ! found )); then
        echo "❌ No server directory: ${CFGDIR}/${selector}" >&2
        return 1
    fi
    printf '%s\n' "$selector"
}

start_missing_servers() {
    local only="${1:-}"
    require_layout
    require_session
    # Resolve before the lock. A process substitution would swallow the
    # refusal: die only exits that subshell, and the start would look successful.
    local list name started=0 failed=0
    list="$(resolve_server_selector "$only")" || return 1
    with_lock
    info "🔍 Checking servers to start..."
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        if ! server_enabled "$name"; then
            if [[ -n "$only" && "$only" != "--all" ]]; then
                info "⏩ ${name} is disabled (nostart) or incomplete"
            fi
            continue
        fi
        if session_running "$name"; then
            info "⏩ ${name} is already running (${SESSION_TYPE})"
            continue
        fi
        if run_server "$name"; then
            started=$((started + 1))
        else
            failed=$((failed + 1))
        fi
    done <<<"$list"
    info "✅ Start pass finished (${started} launched)"
    (( failed == 0 ))
}

# True while any process still has the installed zserv binary mapped.
zserv_binary_busy() {
    local pid exe
    [[ -e "$ZSERV_BIN" ]] || return 1
    shopt -s nullglob
    for exe in /proc/[0-9]*/exe; do
        [[ "$(readlink "$exe" 2>/dev/null || true)" == "$ZSERV_BIN" ]] && { shopt -u nullglob; return 0; }
    done
    shopt -u nullglob
    return 1
}

stop_servers() {
    local only="${1:-}"
    if ! detect_session_type; then
        info "ℹ️  No tmux or screen; skipping session stop"
        return 0
    fi
    [[ -d "$CFGDIR" ]] || { info "ℹ️  No config directory, nothing to stop"; return 0; }
    if [[ -z "$only" || "$only" == "--all" ]]; then
        info "🛑 Stopping running servers..."
    else
        info "🛑 Stopping ${only}..."
    fi
    local list name
    list="$(resolve_server_selector "$only")" || return 1
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        if session_running "$name"; then
            info "❎ Stopping ${name} (${SESSION_TYPE})"
            case "$SESSION_TYPE" in
                tmux) tmux kill-session -t "=$name" ;;
                screen) screen -S "$name" -X quit ;;
            esac
        elif [[ -n "$only" && "$only" != "--all" ]]; then
            info "⏩ ${name} is not running"
        fi
    done <<<"$list"
}

# update-zserv still stops every session before it replaces the binary.
stop_all_servers() {
    stop_servers --all
}

status_servers() {
    require_session
    [[ -d "$CFGDIR" ]] || die "Config directory not found: ${CFGDIR}"
    info "📊 Server status:"
    local name status found=0
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        found=1
        if [[ -e "${CFGDIR}/${name}/nostart" ]]; then
            status="⚪ disabled (nostart)"
        elif ! server_enabled "$name"; then
            status="🟡 incomplete (need ${name}.cfg and ${name}.rsp)"
        elif session_running "$name"; then
            status="🟢 running (${SESSION_TYPE})"
        else
            status="🔴 not running"
        fi
        printf '  %s  %s\n' "$status" "$name"
    done < <(list_server_names)
    if (( found == 0 )); then
        info "  (no server directories in ${CFGDIR})"
    fi
}

# ---------------------------------------------------------------------------
# Logs
# ---------------------------------------------------------------------------

rotate_logs() {
    [[ -d "$CFGDIR" ]] || die "Config directory not found: ${CFGDIR}"
    need_cmd gzip
    local stamp logfile rotated
    stamp="$(date '+%Y%m%d-%H%M%S')"
    info "[$(date '+%F %T')] Rotating logs..."
    shopt -s nullglob
    for logfile in "${CFGDIR}"/*/log/crash.log "${CFGDIR}"/*/log/stdout.log "${LOGDIR}"/*.log; do
        [[ -f "$logfile" && -s "$logfile" ]] || continue
        rotated="${logfile}.${stamp}"
        cp -p -- "$logfile" "$rotated"
        : >"$logfile"
        gzip -f -- "$rotated"
        info "  rotated ${logfile}"
    done
    shopt -u nullglob
    find "$CFGDIR" "$LOGDIR" -type f \( \
        -name 'crash.log.*.gz' -o -name 'stdout.log.*.gz' -o \
        -name 'update.log.*.gz' -o -name 'rotate.log.*.gz' -o \
        -name 'watchdog.log.*.gz' \
    \) -mtime +30 -delete 2>/dev/null || true
    info "✅ Log rotation complete"
}

# ---------------------------------------------------------------------------
# zserv update
# ---------------------------------------------------------------------------

latest_zserv_url() {
    local page url
    page="$(mktemp)"
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 60 -o "$page" "$ZSERV_DOWNLOADS_URL"; then
        rm -f -- "$page"
        return 1
    fi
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
    need_cmd curl
    need_cmd tar
    need_cmd strings
    mkdir -p "$BINDIR" "$LOGDIR"

    local url tmpdir archive new_bin oldver="" newver=""
    info "🔄 Looking up the latest zserv build..."
    url="$(latest_zserv_url)" || die "Could not download the ZDaemon downloads page"
    [[ -n "$url" ]] || die "Could not find a linux26 zserv archive on the downloads page"

    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/zserv-update.XXXXXX")"
    # shellcheck disable=SC2064 # expand now so cleanup sees this directory
    trap "rm -rf -- $(printf '%q' "$tmpdir")" RETURN

    archive="${tmpdir}/zserv.tgz"
    info "⬇️  zserv"
    curl -fsSL --retry 3 --retry-delay 2 --max-time 180 -o "$archive" "$url" \
        || die "Download failed: ${url}"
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
        info "✅ zserv is already up to date (${newver})"
        return 0
    fi

    local servers_were_stopped=0 tries=0
    if [[ -e "$ZSERV_BIN" ]]; then
        info "🛑 Stopping servers before replacing zserv${oldver:+ (${oldver} → ${newver})}"
        stop_all_servers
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
        info "🚀 Restarting servers"
        start_missing_servers
    fi
    info "✅ zserv is now ${newver}"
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

is_blasphemer_name() {
    case "${1,,}" in
        blasphem.wad|blasphemer.wad) return 0 ;;
        *) return 1 ;;
    esac
}

# -iwad and -file. zserv will not load the map without these.
wads_required_by() {
    local name="$1"
    local cfgdir="${CFGDIR}/${name}"
    local rsp="${cfgdir}/${name}.rsp"
    local -a raw=()
    local line token prev=""

    if [[ -f "$rsp" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%%#*}"
            line="${line%%//*}"
            [[ -n "${line//[[:space:]]/}" ]] || continue
            # shellcheck disable=SC2086
            for token in $line; do
                token="${token%\"}"
                token="${token#\"}"
                if [[ "$prev" == "-iwad" || "$prev" == "-file" ]]; then
                    raw+=("$(basename "$token")")
                    [[ "$prev" == "-iwad" ]] && prev=""
                    continue
                fi
                if [[ "$token" == -file* && "$token" != "-file" ]]; then
                    raw+=("$(basename "${token#-file}")")
                    prev=""
                    continue
                fi
                if [[ "$token" == -iwad* && "$token" != "-iwad" ]]; then
                    raw+=("$(basename "${token#-iwad}")")
                    prev=""
                    continue
                fi
                case "$token" in
                    -iwad|-file) prev="$token" ;;
                    -*) prev="" ;;
                    *)
                        if [[ "$prev" == "-file" ]]; then
                            raw+=("$(basename "$token")")
                        else
                            prev=""
                        fi
                        ;;
                esac
            done
            prev=""
        done <"$rsp"
    fi

    local wad seen=" "
    for wad in "${raw[@]+"${raw[@]}"}"; do
        [[ -n "$wad" ]] || continue
        case "$seen" in
            *" ${wad} "*) continue ;;
        esac
        seen+="${wad} "
        printf '%s\n' "$wad"
    done
}

# optional_wads from the config. A client may join without these files.
# The server listed them, so they are fetched and required before start.
wads_optional_by() {
    local name="$1"
    local cfg="${CFGDIR}/${name}/${name}.cfg"
    local -a raw=()
    local line token opt=""

    [[ -f "$cfg" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%//*}"
        [[ "$line" =~ ^[[:space:]]*(set[[:space:]]+)?optional_wads[[:space:]]+ ]] || continue
        opt="${line#*optional_wads}"
        opt="${opt#\"}"
        opt="${opt%\"}"
        # shellcheck disable=SC2086
        for token in $opt; do
            token="${token%\"}"
            token="${token#\"}"
            [[ -n "$token" ]] && raw+=("$(basename "$token")")
        done
    done <"$cfg"

    local wad seen=" "
    for wad in "${raw[@]+"${raw[@]}"}"; do
        [[ -n "$wad" ]] || continue
        case "$seen" in
            *" ${wad} "*) continue ;;
        esac
        seen+="${wad} "
        printf '%s\n' "$wad"
    done
}

# A regular file or a symlink with a target. An empty leftover is not "present":
# it is removed so the download can replace it.
wad_present() {
    local path="${WADDIR}/$1"
    if [[ -L "$path" && ! -e "$path" ]]; then
        rm -f -- "$path"
        return 1
    fi
    [[ -e "$path" && -s "$path" ]]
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
        info "✅ Wads for ${name} are ready"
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
            info "  ${asked} is ${standin}"
            return 0
        fi
        info "  ${asked} is a real file, left in place"
        return 0
    fi
    ln -- "$src" "$path" || return 1
    info "  ${asked} is ${standin} (replace ${asked} with the real wad when you have it)"
}

# Version last written for a managed wad. Empty when the file was placed by
# hand or by an older manager that did not record one.
recorded_wad_version() {
    local stamp="${WADDIR}/.$1.version"
    [[ -f "$stamp" ]] || return 1
    tr -d '[:space:]' <"$stamp"
}

note_wad_version() {
    printf '%s\n' "$2" >"${WADDIR}/.$1.version"
}

# Put the new bytes in place of a wad a running zserv may have mapped.
# The open file keeps the old inode. The name then points at the new one, so
# the next start of that server loads it. A plain mv is what ETXTBSY rejects.
replace_live_wad() {
    local dest="$1" partial="$2" dir name old=""
    if [[ -e "$dest" && ! -L "$dest" ]]; then
        # A spare name keeps the inode a running server already has open.
        # Every published name of that inode (doom.wad hard-linked to freedoom)
        # is dropped too, or it would keep serving the old bytes after this swap.
        # The spare name is new each time. Reusing freedoom1.wad.replaced would
        # unlink a file the previous server may still have mapped, which is the
        # ETXTBSY case this function exists to avoid. It is removed only after
        # the new file owns dest, so a failed mv still leaves the old bytes.
        dir="$(dirname "$dest")"
        old="$(mktemp "${dir}/.$(basename "$dest").replaced.XXXXXX")" || return 1
        ln -f -- "$dest" "$old" || { rm -f -- "$old"; return 1; }
        for name in "$dir"/*; do
            [[ -f "$name" && ! -L "$name" ]] || continue
            [[ "$name" == "$old" ]] && continue
            [[ "$(stat -c %d:%i "$name")" == "$(stat -c %d:%i "$old")" ]] || continue
            rm -f -- "$name" || return 1
        done
    elif [[ -L "$dest" || -e "$dest" ]]; then
        rm -f -- "$dest" || return 1
    fi
    if [[ -e "$dest" || -L "$dest" ]]; then
        rm -f -- "$partial"
        return 1
    fi
    mv -f -- "$partial" "$dest" || return 1
    # Best effort. A server that still has this inode mapped keeps it either way.
    if [[ -n "$old" ]]; then
        rm -f -- "$old" || true
    fi
}

# One FreeDoom zip for every missing member. A member that appeared while the
# zip was downloading is left untouched. Failure is reported, not fatal: the
# caller keeps going with the next wad.
fetch_freedoom_members() {
    local -a wanted=("$@")
    local -a still=()
    local tmp zip member have=""
    local rc=0
    for member in "${wanted[@]}"; do
        have="$(recorded_wad_version "$member" || true)"
        # A file with no stamp was put here by hand. Leave it.
        if wad_present "$member" && [[ -z "$have" ]]; then
            info "  ${member} already in ${WADDIR}"
        elif wad_present "$member" && [[ "$have" == "$FREEDOOM_VERSION" ]]; then
            info "  ${member} already at FreeDoom ${FREEDOOM_VERSION}"
        else
            still+=("$member")
        fi
    done
    ((${#still[@]})) || return 0
    need_cmd curl || return 1
    need_cmd unzip || return 1
    mkdir -p "$WADDIR"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/freedoom.XXXXXX")"
    # shellcheck disable=SC2064
    trap "rm -rf -- $(printf '%q' "$tmp")" RETURN
    zip="${tmp}/freedoom.zip"
    info "⬇️  FreeDoom ${FREEDOOM_VERSION}"
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 180 -o "$zip" "$FREEDOOM_URL"; then
        info "❌ FreeDoom download failed"
        for member in "${still[@]}"; do
            manual_add "$member" "FreeDoom download failed"
        done
        return 1
    fi
    for member in "${still[@]}"; do
        have="$(recorded_wad_version "$member" || true)"
        if wad_present "$member" && [[ -z "$have" || "$have" == "$FREEDOOM_VERSION" ]]; then
            info "  ${member} already in ${WADDIR}"
            continue
        fi
        if ! unzip -p "$zip" "freedoom-${FREEDOOM_VERSION}/${member}" >"${WADDIR}/${member}.partial"; then
            rm -f -- "${WADDIR}/${member}.partial"
            info "❌ FreeDoom archive has no ${member}"
            manual_add "$member" "not in the FreeDoom archive"
            rc=1
            continue
        fi
        if [[ ! -s "${WADDIR}/${member}.partial" ]]; then
            rm -f -- "${WADDIR}/${member}.partial"
            info "❌ FreeDoom archive has no ${member}"
            manual_add "$member" "not in the FreeDoom archive"
            rc=1
            continue
        fi
        if ! replace_live_wad "${WADDIR}/${member}" "${WADDIR}/${member}.partial"; then
            info "❌ ${member} is in use and could not be replaced"
            manual_add "$member" "could not replace the running file with FreeDoom ${FREEDOOM_VERSION}"
            rc=1
            continue
        fi
        note_wad_version "$member" "$FREEDOOM_VERSION"
        if [[ -n "$have" ]]; then
            info "  ${member} replaced ${have} → ${FREEDOOM_VERSION}"
        else
            info "  installed ${member} (FreeDoom ${FREEDOOM_VERSION})"
        fi
    done
    return "$rc"
}

fetch_blasphemer() {
    local tmp zip have=""
    have="$(recorded_wad_version "blasphem.wad" || true)"
    if wad_present "blasphem.wad" && [[ -z "$have" ]]; then
        info "  blasphem.wad already in ${WADDIR}"
        return 0
    fi
    if wad_present "blasphem.wad" && [[ "$have" == "$BLASPHEMER_VERSION" ]]; then
        info "  blasphem.wad already at Blasphemer ${BLASPHEMER_VERSION}"
        return 0
    fi
    need_cmd curl || return 1
    need_cmd unzip || return 1
    mkdir -p "$WADDIR"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/blasphemer.XXXXXX")"
    # shellcheck disable=SC2064
    trap "rm -rf -- $(printf '%q' "$tmp")" RETURN
    zip="${tmp}/blasphem.zip"
    info "⬇️  Blasphemer ${BLASPHEMER_VERSION}"
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 180 -o "$zip" "$BLASPHEMER_URL"; then
        rm -f -- "${WADDIR}/blasphem.wad.partial"
        info "❌ Blasphemer download failed"
        return 1
    fi
    if ! unzip -p "$zip" "blasphem.wad" >"${WADDIR}/blasphem.wad.partial" \
        || [[ ! -s "${WADDIR}/blasphem.wad.partial" ]]; then
        rm -f -- "${WADDIR}/blasphem.wad.partial"
        info "❌ Blasphemer archive has no blasphem.wad"
        return 1
    fi
    if ! replace_live_wad "${WADDIR}/blasphem.wad" "${WADDIR}/blasphem.wad.partial"; then
        info "❌ blasphem.wad is in use and could not be replaced"
        return 1
    fi
    note_wad_version "blasphem.wad" "$BLASPHEMER_VERSION"
    if [[ -n "$have" ]]; then
        info "  blasphem.wad replaced ${have} → ${BLASPHEMER_VERSION}"
    else
        info "  installed blasphem.wad (Blasphemer ${BLASPHEMER_VERSION})"
    fi
}

# One getwad run for every name still missing. The program receives the whole
# list. An archive found for one name can also hold later names from the list.
# Names are not shortened or rewritten here.
fetch_wads_with_getwad() {
    local -a want=("$@")
    local wad log rc=0
    if [[ ! -x "$GETWAD_BIN" ]]; then
        for wad in "${want[@]}"; do
            info "❌ getwad is not installed (${GETWAD_BIN})"
            manual_add "$wad" "getwad is not installed"
        done
        return 1
    fi
    for wad in "${want[@]}"; do
        info "⬇️  ${wad}"
    done
    log="$(mktemp "${TMPDIR:-/tmp}/getwad.XXXXXX.log")"
    "$GETWAD_BIN" -d "$WADDIR" "${want[@]}" >"$log" 2>&1 || true
    rm -f -- "$log"
    for wad in "${want[@]}"; do
        if wad_present "$wad"; then
            info "  installed ${wad}"
        else
            info "❌ ${wad} was not found"
            manual_add "$wad" "not found by getwad"
            rc=1
        fi
    done
    return "$rc"
}



# True when every -iwad, -file and optional_wads name is a non-empty file
# in WADDIR. A client can join without an optional wad; this server cannot
# start while a name it asked for is still missing.
required_wads_ready() {
    local name="$1" wad
    while IFS= read -r wad; do
        [[ -n "$wad" ]] || continue
        wad_present "$wad" || return 1
    done < <(wads_required_by "$name")
    while IFS= read -r wad; do
        [[ -n "$wad" ]] || continue
        wad_present "$wad" || return 1
    done < <(wads_optional_by "$name")
}

ensure_wads_for() {
    local name="$1"
    local wad why="" standin="" have=""
    local -a needed=() freedoom=() link_from=() link_to=()
    validate_server_name "$name" || die "Refusing unsafe server name: ${name}"
    [[ -d "${CFGDIR}/${name}" ]] || die "Config not found: ${CFGDIR}/${name}"
    mkdir -p "$WADDIR"
    MANUAL_WADS=()
    MANUAL_WHY=()
    local list optional
    if ! list="$(wads_required_by "$name")"; then
        return 1
    fi
    optional="$(wads_optional_by "$name" || true)"
    if [[ -n "$optional" ]]; then
        list="${list}"$'\n'"${optional}"
    fi
    info "📦 Wads for ${name}"
    while IFS= read -r wad; do
        [[ -n "$wad" ]] || continue
        why=""
        standin=""
        # A hard link shares the FreeDoom inode, so it is not "already the
        # user's wad". Only a different inode (or a name with no free stand-in)
        # is left untouched. A leftover symlink is replaced below.
        if standin="$(free_standin "$wad")"; then
            if [[ -e "${WADDIR}/${wad}" && ! -L "${WADDIR}/${wad}" ]] \
                && ! same_inode "${WADDIR}/${wad}" "${WADDIR}/${standin}"; then
                info "  ${wad} already in ${WADDIR}"
                continue
            fi
        elif [[ -e "${WADDIR}/${wad}" && ! -L "${WADDIR}/${wad}" ]]; then
            info "  ${wad} already in ${WADDIR}"
            continue
        fi
        if is_heretic_name "$wad"; then
            # No symlink. zserv will not load blasphem.wad through this name,
            # so the operator changes -iwad or supplies the real Heretic IWAD.
            manual_add "$wad" "set -iwad blasphem.wad, or replace ${wad} with the real Heretic IWAD"
            have="$(recorded_wad_version blasphem.wad || true)"
            if ! wad_present "blasphem.wad" || { [[ -n "$have" && "$have" != "$BLASPHEMER_VERSION" ]]; }; then
                needed+=("blasphem.wad")
            else
                info "  blasphem.wad already in ${WADDIR}"
            fi
            continue
        elif standin="$(free_standin "$wad")"; then
            link_from+=("$wad")
            link_to+=("$standin")
            wad="$standin"
            if wad_present "$wad" && { [[ -z "$(recorded_wad_version "$wad" || true)" ]] || [[ "$(recorded_wad_version "$wad" || true)" == "$FREEDOOM_VERSION" ]]; }; then
                info "  ${wad} already in ${WADDIR}"
                continue
            fi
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
        needed+=("$wad")
        if is_freedoom_name "$wad"; then
            freedoom+=("$wad")
        fi
    done <<<"$list"

    # One zip covers every missing FreeDoom member. A failed member is recorded
    # and the other names are still fetched afterwards.
    if ((${#freedoom[@]})); then
        fetch_freedoom_members "${freedoom[@]}" || true
    fi
    local -a still=()
    for wad in "${needed[@]+"${needed[@]}"}"; do
        is_freedoom_name "$wad" && continue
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

installed_getwad_version() {
    local stamp="${BINDIR}/getwad.version"
    [[ -f "$stamp" ]] || return 1
    tr -d '[:space:]' <"$stamp"
}

# getwad.version from the release GitHub currently marks latest.
# Prints "<tag> <version>". The tag is a real v* name, never the word latest:
# download URLs do not expand that alias. The version file is fetched by that
# tag, so the JSON field order does not matter.
latest_getwad_release() {
    local page tag ver url
    need_cmd curl
    page="$(mktemp)"
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 60 \
        -H "Accept: application/vnd.github+json" \
        -o "$page" "${GETWAD_API}/latest"; then
        rm -f -- "$page"
        return 1
    fi
    tag="$(grep -m1 -Eo '"tag_name"[[:space:]]*:[[:space:]]*"v[^"]+"' "$page" \
        | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')"
    rm -f -- "$page"
    [[ "$tag" =~ ^v[0-9]+([.][0-9]+)*$ ]] || return 1
    url="https://github.com/${GETWAD_REPO}/releases/download/${tag}/getwad.version"
    page="$(mktemp)"
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 60 -o "$page" "$url"; then
        rm -f -- "$page"
        return 1
    fi
    ver="$(tr -d '[:space:]' <"$page")"
    rm -f -- "$page"
    [[ "$ver" =~ ^[0-9]+([.][0-9]+)*$ ]] || return 1
    printf '%s %s\n' "$tag" "$ver"
}

version_gt() {
    local winner
    winner="$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)"
    [[ "$winner" == "$1" && "$1" != "$2" ]]
}

update_getwad() {
    local current="" tag="" latest="" pair tmp url
    mkdir -p "$BINDIR"
    need_cmd curl
    current="$(installed_getwad_version || true)"
    info "🔄 Looking up the latest getwad release..."
    pair="$(latest_getwad_release)" || die "Could not read getwad releases from ${GETWAD_API}"
    tag="${pair%% *}"
    latest="${pair#* }"
    if [[ -n "$current" && -x "$GETWAD_BIN" ]] && ! version_gt "$latest" "$current"; then
        info "✅ getwad is already up to date (${current})"
        return 0
    fi
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/getwad-release.XXXXXX")"
    # shellcheck disable=SC2064
    trap "rm -rf -- $(printf '%q' "$tmp")" RETURN
    url="https://github.com/${GETWAD_REPO}/releases/download/${tag}/getwad"
    info "⬇️  getwad ${latest} (${tag})"
    curl -fsSL --retry 3 --retry-delay 2 --max-time 180 -o "${tmp}/getwad" "$url" \
        || die "Download failed: ${url}"
    [[ -s "${tmp}/getwad" ]] || die "Downloaded getwad is empty"
    url="https://github.com/${GETWAD_REPO}/releases/download/${tag}/getwad.ini"
    curl -fsSL --retry 3 --retry-delay 2 --max-time 60 -o "${tmp}/getwad.ini" "$url" \
        || die "Download failed: ${url}"
    [[ -s "${tmp}/getwad.ini" ]] || die "Downloaded getwad.ini is empty"
    install -m 755 "${tmp}/getwad" "$GETWAD_BIN"
    install -m 644 "${tmp}/getwad.ini" "${BINDIR}/getwad.ini"
    printf '%s\n' "$latest" >"${BINDIR}/getwad.version"
    if [[ -n "$current" ]]; then
        info "✅ getwad updated ${current} → ${latest}"
    else
        info "✅ getwad ${latest} installed at ${GETWAD_BIN}"
    fi
}

# ---------------------------------------------------------------------------
# Self-update
#
# Installation lives in zserv_manager_install.sh. This file only replaces an
# already installed copy, and only after GitHub says the release marked latest
# is newer than MANAGER_VERSION. The download goes to a temp file first.
# ---------------------------------------------------------------------------

manager_version_of() {
    local file="$1" found=""
    [[ -f "$file" ]] || return 1
    found="$(grep -m1 -E '^MANAGER_VERSION=' "$file" | cut -d= -f2- | tr -d "'\"[:space:]")"
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found"
}

# Tag of the newest project release (v1.2.3), not a getwad-v* release.
latest_manager_tag() {
    local page tag
    need_cmd curl
    page="$(mktemp)"
    curl -fsSL --retry 3 --retry-delay 2 --max-time 60 \
        -H "Accept: application/vnd.github+json" \
        "${GETWAD_API}/latest" -o "$page" || { rm -f -- "$page"; return 1; }
    tag="$(grep -m1 -Eo '"tag_name"[[:space:]]*:[[:space:]]*"v[^"]+"' "$page" \
        | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')"
    rm -f -- "$page"
    [[ "$tag" =~ ^v[0-9]+([.][0-9]+)*$ ]] || return 1
    printf '%s\n' "$tag"
}

# Replace the installed script when the release marked latest is newer.
# The version is checked against GitHub before anything is downloaded. The new
# script lands in a temp file, is checked, and only then replaces ~/bin.
# Servers are left running: the manager is not the process they execute.
update_self() {
    local target current="" tag="" remote="" tmp got=""
    target="$(manager_path)"
    [[ -f "$target" ]] || die "No installed script at ${target}. Run the installer first."
    current="$(manager_version_of "$target" || true)"
    [[ -n "$current" ]] || die "Installed script has no MANAGER_VERSION"
    info "🔄 Looking up the latest manager release..."
    tag="$(latest_manager_tag)" || die "Could not read the latest release from ${GETWAD_API}"
    if ! version_gt "${tag#v}" "$current"; then
        info "✅ zserv_manager.sh is already up to date (${current})"
        return 0
    fi
    tmp="$(mktemp "${TMPDIR:-/tmp}/zserv-manager.XXXXXX.sh")"
    remote="${LATEST_BASE}/${MANAGER_NAME}"
    info "⬇️  ${MANAGER_NAME} (${tag})"
    curl -fsSL --retry 3 --retry-delay 2 --max-time 60 -o "$tmp" "$remote" \
        || { rm -f -- "$tmp"; die "Could not download ${remote}"; }
    got="$(manager_version_of "$tmp" || true)"
    [[ "$got" == "${tag#v}" ]] \
        || { rm -f -- "$tmp"; die "Downloaded script is ${got:-empty}, not ${tag#v}"; }
    bash -n "$tmp" || { rm -f -- "$tmp"; die "Downloaded script does not parse"; }
    cp -p -- "$target" "${target}.${current}"
    install -m 755 "$tmp" "$target"
    rm -f -- "$tmp"
    info "✅ zserv_manager.sh updated ${current} → ${tag#v} (previous copy kept as ${MANAGER_NAME}.${current})"
}

# ---------------------------------------------------------------------------
# Help and entrypoint
# ---------------------------------------------------------------------------

print_help() {
    local hint
    hint="$(manager_path)"
    cat <<EOF
Usage: ${MANAGER_NAME} <command> [options]

This script does not install itself. First install is:
  curl -fsSL ${LATEST_BASE}/${INSTALLER_NAME} | bash
From a checkout, the installer sits next to this file:
  ./${INSTALLER_NAME}

Commands:
  start <name>        Fetch wads, then start that server if it is down
  start --all         Start every enabled server that is not already running
  stop <name>         Stop that server session
  stop --all          Stop every running server session
  restart <name>      Stop that server, then start it if its wads are in place
  restart --all       Stop running servers, then start the enabled ones
  status              Show each server directory and its session state
  update              Update the manager, zserv, and getwad
  update-self         Ask GitHub if the release marked latest is newer, then replace this script via a temp file
  update-zserv        Download the latest linux26 zserv and replace it if newer
  update-getwad       Download a newer getwad release from GitHub when one exists
  getwads --all       Download missing wads for every server. Skip files already present. One failure does not stop the rest. Prints what to copy by hand
  getwads <name>      Same, for one server, then return
  rotate              Copytruncate logs, gzip the copies, drop archives older than 30 days
  help                Show this message

A server is a directory ${CFGDIR}/<name>/ containing <name>.cfg and <name>.rsp.
Create ${CFGDIR}/<name>/nostart to keep it from starting. Names may contain
letters, digits, '.', '_' and '-'.

Environment (all optional):
  INSTALL_DIR     Root directory (default: ${INSTALL_DIR})
  USERBIN         Where the manager is installed (default: ${USERBIN})
  MAXCRASH        Restart attempts inside one launcher (default: ${MAXCRASH})
  RESTART_DELAY   Seconds between restarts (default: ${RESTART_DELAY})
  SESSION_TYPE    Force 'tmux' or 'screen' (default: tmux if present, else screen)
  ZSERV_BIN       zserv binary (default: ${ZSERV_BIN})
  GETWAD_BIN      getwad binary (default: ${GETWAD_BIN})
  GETWAD_REPO     GitHub repo of the v* releases (default: ${GETWAD_REPO})
  WAD_EXTENSIONS  Archive members to install (default: ${WAD_EXTENSIONS})

A server starts only when every -iwad, -file and optional_wads name is a
non-empty file in ${WADDIR}.

Cron, written by ${INSTALLER_NAME} for the current user:
  @reboot          start --all
  every 10 minutes start --all       (watchdog)
  Wednesday 00:00  update
  Wednesday 01:00  rotate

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
        start|start-all)
            # start-all with no argument is the cron form. It means every server.
            if [[ "$cmd" == "start-all" && -z "${2:-}" ]]; then
                start_missing_servers --all
            elif [[ "$cmd" == "start" && -n "${2:-}" && -z "${3:-}" ]]; then
                start_missing_servers "$2"
            else
                die "Usage: $0 start <server-name> | $0 start --all"
            fi
            ;;
        stop|stop-all)
            if [[ "$cmd" == "stop-all" && -z "${2:-}" ]]; then
                stop_servers --all
            elif [[ "$cmd" == "stop" && -n "${2:-}" && -z "${3:-}" ]]; then
                stop_servers "$2"
            else
                die "Usage: $0 stop <server-name> | $0 stop --all"
            fi
            ;;
        restart)
            [[ -n "${2:-}" && -z "${3:-}" ]] \
                || die "Usage: $0 restart <server-name> | $0 restart --all"
            require_layout
            require_session
            stop_servers "$2"
            sleep 1
            start_missing_servers "$2"
            ;;
        status) status_servers ;;
        update)
            local failed=0
            update_self || failed=1
            update_zserv || failed=1
            update_getwad || failed=1
            return "$failed"
            ;;
        update-self) update_self ;;
        update-zserv) update_zserv ;;
        update-getwad) update_getwad ;;
        getwads)
            if [[ "${2:-}" == "--all" && -z "${3:-}" ]]; then
                local name failed=0
                local found=0
                while IFS= read -r name; do
                    [[ -n "$name" ]] || continue
                    found=1
                    ensure_wads_for "$name" || failed=1
                done < <(list_server_names)
                (( found )) || die "No server directories in ${CFGDIR}"
                return "$failed"
            elif [[ -n "${2:-}" && -z "${3:-}" ]]; then
                ensure_wads_for "$2"
            else
                die "Usage: $0 getwads --all | $0 getwads <server-name>"
            fi
            ;;
        rotate) rotate_logs ;;
        *)
            echo "❌ Unknown command: ${cmd}" >&2
            echo "Run: $0 help" >&2
            return 1
            ;;
    esac
}

main "$@"


