#!/usr/bin/env bash
#
# Change this before tagging a release. The tag must be v<this number>.
MANAGER_VERSION="1.0.1"
#
# ZDaemon unified server manager and watchdog.
# Installs itself, keeps servers running, updates zserv, and rotates logs.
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
ZSERV_DOWNLOADS_URL="${ZSERV_DOWNLOADS_URL:-https://www.zdaemon.org/?CMD=downloads}"
# GitHub repo that publishes the v* release. getwad is one file of that release.
GETWAD_REPO="${GETWAD_REPO:-drkop/zserv-hosting}"
GETWAD_API="${GETWAD_API:-https://api.github.com/repos/${GETWAD_REPO}/releases}"
# Release assets are addressed by a real tag (v1.2.3). GitHub's "latest" is only
# a flag on the newest v* release: /releases/latest and the API follow it, but
# /releases/download/latest/<file> is a 404. The tag baked into this script is
# the one its own files were published under. RELEASE_TAG overrides that.
RELEASE_TAG="${RELEASE_TAG:-v${MANAGER_VERSION}}"
RELEASE_BASE="${RELEASE_BASE:-https://github.com/${GETWAD_REPO}/releases/download/${RELEASE_TAG}}"
RAW_BASE="${RAW_BASE:-https://raw.githubusercontent.com/${GETWAD_REPO}}"
# FreeDoom is the free stand-in for commercial id Software IWADs.
FREEDOOM_VERSION="${FREEDOOM_VERSION:-0.13.0}"
FREEDOOM_URL="${FREEDOOM_URL:-https://github.com/freedoom/freedoom/releases/download/v${FREEDOOM_VERSION}/freedoom-${FREEDOOM_VERSION}.zip}"
# Blasphemer is the free Heretic IWAD. zserv only accepts it under its own name.
BLASPHEMER_VERSION="${BLASPHEMER_VERSION:-0.1.8}"
BLASPHEMER_URL="${BLASPHEMER_URL:-https://github.com/Blasphemer/blasphemer/releases/download/v${BLASPHEMER_VERSION}/blasphem-${BLASPHEMER_VERSION}.zip}"

CRON_MARK_BEGIN="# BEGIN zserv-hosting"
CRON_MARK_END="# END zserv-hosting"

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
    [[ -d "$CFGDIR" ]] || die "Config directory not found: ${CFGDIR}. Run: $0 install"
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

cleanup() {
    if [[ -n "\${child:-}" ]] && kill -0 "\$child" 2>/dev/null; then
        kill -TERM "\$child" 2>/dev/null || true
        wait "\$child" 2>/dev/null || true
    fi
}
trap cleanup TERM INT HUP

echo "[\$(date '+%F %T')] Ensuring wads for \$name" >>"\$crashlog"
if ! "\$manager" getwads "\$name" >>"\$crashlog" 2>&1; then
    echo "[\$(date '+%F %T')] Wad fetch failed. Not starting zserv." >>"\$crashlog"
    exit 1
fi

while true; do
    echo "[\$(date '+%F %T')] Starting \$name" >>"\$crashlog"
    "\$zserv" -waddir "\$waddir" @"\$rspfile" </dev/null >>"\${cfgdir}/log/stdout.log" 2>&1 &
    child=\$!
    wait "\$child"
    code=\$?
    child=""
    echo "[\$(date '+%F %T')] zserv exited with code \$code" >>"\$crashlog"
    crashcount=\$((crashcount + 1))
    if (( crashcount >= maxcrash )); then
        echo "[\$(date '+%F %T')] Max crash count (\$maxcrash) reached. Giving up." >>"\$crashlog"
        exit 1
    fi
    echo "[\$(date '+%F %T')] Restarting in \${delay}s (attempt \$crashcount)" >>"\$crashlog"
    sleep "\$delay"
done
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
    require_server_port "$name"

    mkdir -p "${CFGDIR}/${name}/log"
    launcher="$(write_launcher "$name")"
    info "🚀 Launching '${name}' using ${SESSION_TYPE}"

    case "$SESSION_TYPE" in
        tmux)
            tmux new-session -d -s "$name" -- "$launcher"
            ;;
        screen)
            screen -dmS "$name" "$launcher"
            ;;
    esac
}

start_missing_servers() {
    require_layout
    require_session
    with_lock
    info "🔍 Checking servers to start..."
    local name started=0
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        if ! server_enabled "$name"; then
            continue
        fi
        if session_running "$name"; then
            info "⏩ ${name} is already running (${SESSION_TYPE})"
            continue
        fi
        run_server "$name"
        started=$((started + 1))
    done < <(list_server_names)
    info "✅ Start pass finished (${started} launched)"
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

stop_all_servers() {
    if ! detect_session_type; then
        info "ℹ️  No tmux or screen; skipping session stop"
        return 0
    fi
    [[ -d "$CFGDIR" ]] || { info "ℹ️  No config directory, nothing to stop"; return 0; }
    info "🛑 Stopping all running servers..."
    local name
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        if session_running "$name"; then
            info "❎ Stopping ${name} (${SESSION_TYPE})"
            case "$SESSION_TYPE" in
                tmux) tmux kill-session -t "=$name" ;;
                screen) screen -S "$name" -X quit ;;
            esac
        fi
    done < <(list_server_names)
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
    info "⬇️  ${url}"
    curl -fL --retry 3 --retry-delay 2 --max-time 180 -o "$archive" "$url" \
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

wads_required_by() {
    local name="$1"
    local cfgdir="${CFGDIR}/${name}"
    local rsp="${cfgdir}/${name}.rsp"
    local cfg="${cfgdir}/${name}.cfg"
    local -a raw=()
    local line token prev="" opt=""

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

    if [[ -f "$cfg" ]]; then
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

# A commercial IWAD the user already placed in WADDIR is kept and used.
# FreeDoom is only the stand-in when that file is absent. Final Doom has none.
freedoom_standin() {
    case "${1,,}" in
        doom.wad|doom1.wad) printf '%s\n' "freedoom1.wad" ;;
        doom2.wad) printf '%s\n' "freedoom2.wad" ;;
        *) return 1 ;;
    esac
}

fetch_freedoom_members() {
    local -a wanted=("$@")
    local tmp zip member
    need_cmd curl
    need_cmd unzip
    mkdir -p "$WADDIR"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/freedoom.XXXXXX")"
    # shellcheck disable=SC2064
    trap "rm -rf -- $(printf '%q' "$tmp")" RETURN
    zip="${tmp}/freedoom.zip"
    info "⬇️  FreeDoom ${FREEDOOM_VERSION}"
    curl -fL --retry 3 --retry-delay 2 --max-time 180 -o "$zip" "$FREEDOOM_URL" \
        || die "FreeDoom download failed: ${FREEDOOM_URL}"
    for member in "${wanted[@]}"; do
        [[ -e "${WADDIR}/${member}" ]] && continue
        unzip -p "$zip" "freedoom-${FREEDOOM_VERSION}/${member}" >"${WADDIR}/${member}.partial" \
            || die "FreeDoom archive has no ${member}"
        mv -f -- "${WADDIR}/${member}.partial" "${WADDIR}/${member}"
        info "  installed ${member}"
    done
}

fetch_blasphemer() {
    local tmp zip
    [[ -e "${WADDIR}/blasphem.wad" ]] && return 0
    need_cmd curl
    need_cmd unzip
    mkdir -p "$WADDIR"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/blasphemer.XXXXXX")"
    # shellcheck disable=SC2064
    trap "rm -rf -- $(printf '%q' "$tmp")" RETURN
    zip="${tmp}/blasphem.zip"
    info "⬇️  Blasphemer ${BLASPHEMER_VERSION}"
    curl -fL --retry 3 --retry-delay 2 --max-time 180 -o "$zip" "$BLASPHEMER_URL" \
        || die "Blasphemer download failed: ${BLASPHEMER_URL}"
    unzip -p "$zip" "blasphem.wad" >"${WADDIR}/blasphem.wad.partial" \
        || die "Blasphemer archive has no blasphem.wad"
    mv -f -- "${WADDIR}/blasphem.wad.partial" "${WADDIR}/blasphem.wad"
    info "  installed blasphem.wad"
}

fetch_one_wad() {
    local wad="$1"
    [[ -e "${WADDIR}/${wad}" ]] && return 0
    mkdir -p "$WADDIR"
    if is_freedoom_name "$wad"; then
        fetch_freedoom_members "$wad"
        return 0
    fi
    if is_blasphemer_name "$wad"; then
        fetch_blasphemer
        [[ -e "${WADDIR}/blasphem.wad" ]] || die "blasphem.wad was not installed"
        return 0
    fi
    [[ -x "$GETWAD_BIN" ]] || die "getwad is not installed (${GETWAD_BIN}). Run: $0 update-getwad"
    info "🔎 GetWAD ${wad}"
    if "$GETWAD_BIN" -d "$WADDIR" "$wad"; then
        [[ -e "${WADDIR}/${wad}" ]] || die "getwad returned success but ${wad} is not in ${WADDIR}"
        return 0
    fi
    die "Could not find ${wad}. Put it in ${WADDIR} yourself."
}

ensure_wads_for() {
    local name="$1"
    local wad
    local -a missing=() freedoom=()
    validate_server_name "$name" || die "Refusing unsafe server name: ${name}"
    [[ -d "${CFGDIR}/${name}" ]] || die "Config not found: ${CFGDIR}/${name}"
    mkdir -p "$WADDIR"
    local list standin=""
    if ! list="$(wads_required_by "$name")"; then
        return 1
    fi
    while IFS= read -r wad; do
        [[ -n "$wad" ]] || continue
        if [[ -e "${WADDIR}/${wad}" ]]; then
            continue
        fi
        if standin="$(freedoom_standin "$wad")"; then
            info "ℹ️  ${wad} is not in ${WADDIR}; using ${standin} instead"
            wad="$standin"
            [[ -e "${WADDIR}/${wad}" ]] && continue
        elif [[ "${wad,,}" == "tnt.wad" || "${wad,,}" == "plutonia.wad" ]]; then
            die "${wad} is not in ${WADDIR}. Final Doom has no free equivalent; copy the IWAD there yourself."
        elif [[ "${wad,,}" == "heretic.wad" || "${wad,,}" == "heretic1.wad" ]]; then
            die "${wad} is not in ${WADDIR}. The free Heretic IWAD is blasphem.wad (Blasphemer). zserv will not accept it under the heretic.wad name, so put blasphem.wad in ${WADDIR} and set -iwad blasphem.wad."
        elif [[ "${wad,,}" == "hexen.wad" || "${wad,,}" == "hexdd.wad" || "${wad,,}" == "strife.wad" || "${wad,,}" == "strife1.wad" || "${wad,,}" == "voices.wad" ]]; then
            die "${wad} is not in ${WADDIR}. There is no finished free IWAD for this game; copy the commercial file there yourself."
        fi
        missing+=("$wad")
        if is_freedoom_name "$wad"; then
            freedoom+=("$wad")
        fi
    done <<<"$list"

    if ((${#missing[@]} == 0)); then
        info "✅ Wads for ${name} are already in ${WADDIR}"
        return 0
    fi
    if ((${#freedoom[@]})); then
        fetch_freedoom_members "${freedoom[@]}"
    fi
    for wad in "${missing[@]}"; do
        is_freedoom_name "$wad" && continue
        fetch_one_wad "$wad"
    done
    info "✅ Wads for ${name} are ready"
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
    curl -fL --retry 3 --retry-delay 2 --max-time 180 -o "${tmp}/getwad" "$url" \
        || die "Download failed: ${url}"
    [[ -s "${tmp}/getwad" ]] || die "Downloaded getwad is empty"
    install -m 755 "${tmp}/getwad" "$GETWAD_BIN"
    printf '%s\n' "$latest" >"${BINDIR}/getwad.version"
    if [[ -n "$current" ]]; then
        info "✅ getwad updated ${current} → ${latest}"
    else
        info "✅ getwad ${latest} installed at ${GETWAD_BIN}"
    fi
}

# ---------------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------------

script_root() {
    local path dir
    path="$(self_path)"
    # /dev/fd/N from `bash <(curl ...)` is not a directory we can enter, and it
    # has no sibling templates. Treat it as "nothing local".
    case "$path" in
        /dev/fd/*|/proc/*/fd/*) printf '\n'; return 0 ;;
    esac
    dir="$(dirname "$path")"
    ( cd "$dir" && pwd )
}

# One release asset. The caller decides where the saved file belongs.
fetch_release_file() {
    local name="$1" dest="$2" url
    need_cmd curl
    url="${RELEASE_BASE}/${name}"
    info "⬇️  ${url}"
    curl -fL --retry 3 --retry-delay 2 --max-time 180 -o "$dest" "$url" \
        || die "Could not download ${name} from ${url}"
    [[ -s "$dest" ]] || die "Downloaded ${name} is empty"
}

# Download every bundled file that is not beside the script.
# Prints the directory that holds a complete set. A checkout prints its own
# directory and downloads nothing. A pipe has nowhere to write beside itself,
# so the downloads stay in a temp directory.
stage_release_assets() {
    local src_root="$1" name stage
    local -a names=(template.cfg template.rsp bfg_training.wad sounds_.wad)
    local -a missing=()
    for name in "${names[@]}"; do
        [[ -n "$src_root" && -f "${src_root}/${name}" ]] || missing+=("$name")
    done
    if ((${#missing[@]} == 0)); then
        printf '%s\n' "$src_root"
        return 0
    fi
    info "📦 Fetching release files missing next to this script"
    stage="$(mktemp -d "${TMPDIR:-/tmp}/zserv-release.XXXXXX")"
    for name in "${names[@]}"; do
        if [[ -n "$src_root" && -f "${src_root}/${name}" ]]; then
            cp -p -- "${src_root}/${name}" "${stage}/${name}"
        else
            fetch_release_file "$name" "${stage}/${name}" || { rm -rf -- "$stage"; return 1; }
        fi
    done
    printf '%s\n' "$stage"
}

# A git checkout can compile. A curl install has no sources and must not try.
build_getwad_from_tree() {
    local root="$1" built
    [[ -n "$root" && -f "${root}/getwad/Makefile" && -f "${root}/getwad/src/getwad.c" ]] || return 1
    need_cmd make
    need_cmd cc
    info "🛠️  Building getwad from ${root}/getwad"
    make -C "${root}/getwad" || die "getwad failed to build. Install a C compiler, make, libcurl, and the zlib headers (Debian: zlib1g-dev)."
    built="${root}/getwad/getwad"
    [[ -x "$built" && -s "$built" ]] || die "getwad build produced no binary"
    install -m 755 "$built" "$GETWAD_BIN"
    if [[ -f "${root}/getwad/VERSION" ]]; then
        tr -d '[:space:]' <"${root}/getwad/VERSION" >"${BINDIR}/getwad.version"
    fi
    info "✅ getwad built from the checkout at ${GETWAD_BIN}"
}

# getwad is a release file too. update-getwad follows the release marked latest.
install_getwad_from_release() {
    local tmp ver
    mkdir -p "$BINDIR"
    tmp="$(mktemp "${TMPDIR:-/tmp}/getwad.XXXXXX")"
    fetch_release_file "getwad" "$tmp" || { rm -f -- "$tmp"; return 1; }
    install -m 755 "$tmp" "$GETWAD_BIN"
    rm -f -- "$tmp"
    # Same stamp update-getwad compares. Without it the next update refetches
    # the binary it just installed.
    ver="$(mktemp "${TMPDIR:-/tmp}/getwad.version.XXXXXX")"
    if fetch_release_file "getwad.version" "$ver"; then
        tr -d '[:space:]' <"$ver" >"${BINDIR}/getwad.version"
        printf '\n' >>"${BINDIR}/getwad.version"
    fi
    rm -f -- "$ver"
    info "✅ getwad installed at ${GETWAD_BIN}"
}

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

# Replace the installed script when the latest release is a newer version.
# Servers are left running: the manager is not the process they execute.
update_self() {
    local target current="" tag="" remote="" tmp
    target="$(manager_path)"
    [[ -f "$target" ]] || die "No installed script at ${target}. Run install first."
    current="$(manager_version_of "$target" || true)"
    [[ -n "$current" ]] || die "Installed script has no MANAGER_VERSION"
    info "🔄 Looking up the latest manager release..."
    tag="$(latest_manager_tag)" || die "Could not read the latest release from ${GETWAD_API}"
    if ! version_gt "${tag#v}" "$current"; then
        info "✅ zserv_manager.sh is already up to date (${current})"
        return 0
    fi
    tmp="$(mktemp "${TMPDIR:-/tmp}/zserv-manager.XXXXXX.sh")"
    remote="${RAW_BASE}/${tag}/zserv_manager.sh"
    info "⬇️  ${remote}"
    curl -fL --retry 3 --retry-delay 2 --max-time 60 -o "$tmp" "$remote" \
        || { rm -f -- "$tmp"; die "Could not download ${remote}"; }
    [[ "$(manager_version_of "$tmp" || true)" == "${tag#v}" ]] \
        || { rm -f -- "$tmp"; die "Downloaded script is not version ${tag#v}"; }
    bash -n "$tmp" || { rm -f -- "$tmp"; die "Downloaded script does not parse"; }
    cp -p -- "$target" "${target}.${current}"
    install -m 755 "$tmp" "$target"
    rm -f -- "$tmp"
    info "✅ zserv_manager.sh updated ${current} → ${tag#v} (previous copy kept as ${MANAGER_NAME}.${current})"
}

install_templates_and_wads() {
    local src_root="$1" wad
    [[ -n "$src_root" && -d "$src_root" ]] || die "No templates to install"

    mkdir -p "${CFGDIR}/example" "$WADDIR"
    if [[ ! -e "${CFGDIR}/example/example.cfg" ]]; then
        cp -p -- "${src_root}/template.cfg" "${CFGDIR}/example/example.cfg"
        info "  example config: ${CFGDIR}/example/example.cfg"
    fi
    if [[ ! -e "${CFGDIR}/example/example.rsp" ]]; then
        cp -p -- "${src_root}/template.rsp" "${CFGDIR}/example/example.rsp"
        info "  example response file: ${CFGDIR}/example/example.rsp"
    fi
    # Keep the example from auto-starting until doom2.wad is in place and the
    # operator removes this marker.
    if [[ ! -e "${CFGDIR}/example/nostart" && ! -e "${CFGDIR}/example/.example-reviewed" ]]; then
        : >"${CFGDIR}/example/nostart"
    fi

    for wad in bfg_training.wad sounds_.wad; do
        if [[ -f "${src_root}/${wad}" ]]; then
            cp -p -- "${src_root}/${wad}" "${WADDIR}/${wad}"
        fi
    done
}

cron_block() {
    local target="$1"
    local cron_path="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    cat <<EOF
${CRON_MARK_BEGIN}
PATH=${cron_path}
HOME=${HOME}
@reboot ${target} start-all
*/10 * * * * ${target} start-all >> ${LOGDIR}/watchdog.log 2>&1
0 0 * * 3 ${target} update >> ${LOGDIR}/update.log 2>&1
0 1 * * 3 ${target} rotate >> ${LOGDIR}/rotate.log 2>&1
${CRON_MARK_END}
EOF
}

# Replace only the marked block. A missing crontab is not an error.
install_crontab() {
    local target="$1"
    local current="" filtered tmp
    need_cmd crontab

    current="$(crontab -l 2>/dev/null || true)"

    filtered="$(printf '%s\n' "$current" | awk -v begin="$CRON_MARK_BEGIN" -v end="$CRON_MARK_END" '
        $0 == begin { skip = 1; next }
        $0 == end { skip = 0; next }
        skip != 1 { print }
    ')"

    tmp="$(mktemp)"
    {
        if [[ -n "${filtered//[[:space:]]/}" ]]; then
            printf '%s\n' "$filtered" | sed '/^[[:space:]]*$/d'
            printf '\n'
        fi
        cron_block "$target"
        printf '\n'
    } >"$tmp"

    if crontab "$tmp"; then
        rm -f -- "$tmp"
        info "✅ Crontab entries installed"
    else
        rm -f -- "$tmp"
        echo "❌ crontab rejected the new table." >&2
        return 1
    fi
}

ensure_user_path() {
    local profile="${HOME}/.profile"
    local marker="# zserv-hosting: user bin on PATH"
    [[ -d "$USERBIN" ]] || return 0
    if [[ -f "$profile" ]] && grep -Fq "$marker" "$profile"; then
        return 0
    fi
    cat >>"$profile" <<EOF

${marker}
case ":\${PATH}:" in
    *":\${HOME}/bin:"*) ;;
    *) PATH="\${HOME}/bin:\${PATH}" ;;
esac
export PATH
EOF
    info "ℹ️  Added ~/bin to PATH in ${profile} (open a new login shell to use it)"
}

perform_self_install() {
    local force="${1:-}"
    local target self src_root dep
    target="$(manager_path)"
    self="$(self_path)"
    src_root="$(script_root)"
    # bash <(curl ...) points $0 at /dev/fd/N. That descriptor is not a file
    # install(1) can read. Keep a real copy and install that.
    if [[ ! -f "$self" || "$self" == /dev/fd/* || "$self" == /proc/*/fd/* ]]; then
        local kept
        kept="$(mktemp "${TMPDIR:-/tmp}/zserv-manager.XXXXXX.sh")"
        cat "$0" >"$kept" || { rm -f -- "$kept"; die "Could not read the running script"; }
        [[ -s "$kept" ]] || { rm -f -- "$kept"; die "The running script was empty"; }
        self="$kept"
        src_root=""
    fi

    if [[ "$self" == "$target" && "$force" != "--force" ]]; then
        die "Refusing to reinstall from ${target}. Download a fresh copy, or rerun that copy with install --force."
    fi

    for dep in curl tar strings crontab install mkdir cp chmod; do
        need_cmd "$dep"
    done

    if [[ -f "$target" && "$self" != "$target" && "$force" != "--force" ]]; then
        if cmp -s "$self" "$target"; then
            info "✅ ${target} is already the same version"
        else
            die "A different script is already at ${target}. Re-run with: install --force"
        fi
    fi

    mkdir -p "$USERBIN" "$BINDIR" "$CFGDIR" "$WADDIR" "$LOGDIR" "$RUNDIR"
    if [[ "$self" != "$target" ]]; then
        install -m 755 "$self" "$target"
        info "✅ Script installed at ${target}"
    elif [[ "$force" == "--force" ]]; then
        info "✅ Reinstalling in place at ${target}"
    fi

    # The script is in place. Anything not beside it comes from the release,
    # one file at a time, and is then copied into cfg/ and wads/.
    local stage=""
    stage="$(stage_release_assets "$src_root")"

    info "🛠️  Installing templates and bundled WADs..."
    install_templates_and_wads "$stage"
    if [[ "$stage" != "$src_root" ]]; then
        rm -rf -- "$stage"
    fi
    ensure_user_path

    info "🛠️  Installing crontab entries..."
    install_crontab "$target"

    if [[ ! -x "$ZSERV_BIN" ]]; then
        update_zserv
    else
        info "✅ zserv binary already present — skipping download (use 'update-zserv' to refresh it)"
    fi

    printf '%s\n' "$MANAGER_VERSION" >"${BINDIR}/manager.version"

    if [[ ! -x "$GETWAD_BIN" || "$force" == "--force" ]]; then
        if [[ -n "$src_root" && -f "${src_root}/getwad/Makefile" ]]; then
            build_getwad_from_tree "$src_root"
        elif [[ -n "$src_root" && -f "${src_root}/getwad" && ! -d "${src_root}/getwad" ]]; then
            install -m 755 "${src_root}/getwad" "$GETWAD_BIN"
            info "✅ getwad installed from ${src_root}/getwad"
        else
            # No sources here. Download the binary. Never fall back to a build.
            install_getwad_from_release
        fi
    else
        info "✅ getwad already present (use 'update-getwad' to check for a newer release)"
    fi

    cat <<EOF

Install finished.
  manager:   ${target}
  data:      ${INSTALL_DIR}
  example:   ${CFGDIR}/example/   (auto-start is off until you remove nostart)
  iwad:      freedoom2.wad is fetched into ${WADDIR}/ when the example is started

Next:
  ${target} status
  ${target} help
EOF
}

# ---------------------------------------------------------------------------
# Help and entrypoint
# ---------------------------------------------------------------------------

print_help() {
    local hint
    hint="$(manager_path)"
    cat <<EOF
Usage: ${MANAGER_NAME} <command> [options]

Commands:
  install [--force]   Copy this script to ~/bin, install cron, templates, zserv, and getwad
  start-all           Start every enabled server that is not already running
  stop-all            Stop every running server session
  restart             Stop running servers, then start the enabled ones
  status              Show each server directory and its session state
  update              Update the manager, zserv, and getwad
  update-self         Replace this script when a newer v* release exists
  update-zserv        Download the latest linux26 zserv and replace it if newer
  update-getwad       Download a newer getwad release from GitHub when one exists
  getwads --all        Download missing wads for every server directory
  getwads <name>       Download missing wads for one server, then return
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
  RELEASE_TAG     Tag whose assets install downloads (default: v${MANAGER_VERSION})

Cron, installed for the current user:
  @reboot          start-all
  every 10 minutes start-all          (watchdog)
  Wednesday 00:00  update
  Wednesday 01:00  rotate

Examples:
  ./${MANAGER_NAME} install
  ${hint} status
  ${hint} update
EOF
}

main() {
    local cmd="${1:-help}"
    case "$cmd" in
        help|--help|-h) print_help; return 0 ;;
    esac
    require_system
    case "$cmd" in
        install)
            local force=""
            if [[ "${2:-}" == "--force" ]]; then
                force="--force"
            elif [[ -n "${2:-}" ]]; then
                die "Unknown option: $2 (expected --force)"
            fi
            perform_self_install "$force"
            ;;
        start-all) start_missing_servers ;;
        stop-all)  stop_all_servers ;;
        restart)
            require_layout
            require_session
            stop_all_servers
            sleep 1
            start_missing_servers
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


