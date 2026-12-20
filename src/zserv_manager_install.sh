#!/usr/bin/env bash
#
# Installer for zserv-hosting. This is the only install path.
#
# From the release GitHub marks latest:
#   curl -fsSL https://github.com/drkop/zserv-hosting/releases/latest/download/zserv_manager_install.sh | bash
#
# From the root of a git checkout:
#   ./src/zserv_manager_install.sh
#
# curl | bash never copies its own text. The pipe is already consumed by the
# time a script could read $0, so that would save an empty file. This script
# downloads zserv_manager.sh (and the other release files) instead.
#
# A checkout uses src/ and templates/; an unpacked release has flat assets
# beside this script. A piped copy fetches the individual release assets.
#
# Packaging stamps the release tag and embeds the manager's release helpers.
# A saved installer therefore keeps using the same set of assets.
#
# zserv itself is not in the release. After the manager is in place this script
# asks it to run update-zserv, which downloads the linux26 build from ZDaemon.
#
# Repeat runs keep the existing sample configurations and markers, and replace the
# marked crontab block without touching other jobs. --force replaces the
# manager in ~/bin. A release checks individual files against SHA256SUMS;
# a checkout builds GetWAD locally. The manager fetches WADs at start.
# A manager whose MANAGER_VERSION changed restarts a daemon that is already
# running. The same version leaves that process alone. Server sessions stay
# either way.

set -euo pipefail
umask 077

INSTALL_DIR="${INSTALL_DIR:-${HOME}/zserv-hosting}"
BINDIR="${BINDIR:-${INSTALL_DIR}/bin}"
CFGDIR="${CFGDIR:-${INSTALL_DIR}/cfg}"
WADDIR="${WADDIR:-${INSTALL_DIR}/wads}"
LOGDIR="${LOGDIR:-${INSTALL_DIR}/logs}"
RUNDIR="${RUNDIR:-${INSTALL_DIR}/run}"
USERBIN="${USERBIN:-${HOME}/bin}"
GETWAD_REPO="${GETWAD_REPO:-drkop/zserv-hosting}"
RELEASE_TAG=""
GETWAD_DOWNLOAD_BASE="${GETWAD_DOWNLOAD_BASE:-https://github.com/${GETWAD_REPO}/releases/download}"
MANAGER_NAME="zserv_manager.sh"
INSTALLER_NAME="zserv_manager_install.sh"
CRON_MARK_BEGIN="# BEGIN zserv-hosting"
CRON_MARK_END="# END zserv-hosting"
ZSERV_BIN="${ZSERV_BIN:-${BINDIR}/zserv}"
GETWAD_BIN="${GETWAD_BIN:-${BINDIR}/getwad}"

die() { echo "❌ $*" >&2; exit 1; }
info() { echo "$*" >&2; }

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

# Resolve the installer independently of the caller's working directory.
script_root() {
    local path dir
    [[ -f "$0" ]] || return 0
    path="$0"
    case "$path" in
        /dev/fd/*|/proc/*/fd/*) return 0 ;;
    esac
    dir="$(dirname "$path")"
    ( cd "$dir" && pwd )
}

checkout_root() {
    local dir="$1" root
    [[ -n "$dir" && "${dir##*/}" == src ]] || return 0
    root="${dir%/src}"
    # The release's getwad is a file, while the checkout has a source directory.
    [[ -d "$dir/getwad" || ( ! -f "$dir/getwad" && -d "$root/templates" ) ]] || return 0
    [[ -f "$root/src/$MANAGER_NAME" && -f "$root/src/getwad/Makefile" &&
        -f "$root/src/getwad/src/getwad.c" && -f "$root/src/getwad/VERSION" &&
        -f "$root/templates/server/template.cfg" && -f "$root/templates/server/template.rsp" &&
        -f "$root/examples/servers/coop/coop.cfg" && -f "$root/examples/servers/coop/coop.rsp" &&
        -f "$root/templates/getwad/getwad.ini" ]] || die "Incomplete checkout at ${root}"
    printf '%s\n' "$root"
}

# RELEASE_HELPERS

fetch_release_asset() {
    release_download "$RELEASE_BASE/$1" "$RELEASE_STAGE/$1"
}

ensure_user_path() {
    local profile marker
    profile="${HOME}/.profile"
    marker="# zserv-hosting: user bin on PATH"
    [[ -d "$USERBIN" ]] || return 0
    if [[ -f "$profile" ]] && grep -Fq "$marker" "$profile"; then
        return 0
    fi
    cat >>"$profile" <<EOF

${marker}
case ":\$PATH:" in
    *":\$HOME/bin:"*) ;;
    *) PATH="\$HOME/bin:\$PATH" ;;
esac
export PATH
EOF
    info "ℹ️  Added ~/bin to PATH in ${profile} (open a new login shell to use it)"
}

install_crontab() {
    local target current filtered tmp
    target="$1"
    current=""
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
        cat <<EOF
${CRON_MARK_BEGIN}
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
HOME=${HOME}
@reboot ${target} daemon start
*/10 * * * * ${target} daemon start >> ${LOGDIR}/daemon.log 2>&1
0 0 * * 3 ${target} update >> ${LOGDIR}/update.log 2>&1
0 1 * * 3 ${target} rotate >> ${LOGDIR}/rotate.log 2>&1
${CRON_MARK_END}
EOF
        printf '\n'
    } >"$tmp"
    if crontab "$tmp"; then
        rm -f -- "$tmp"
        info "✅ Crontab entries installed"
    else
        rm -f -- "$tmp"
        die "crontab rejected the new table."
    fi
}

# A checkout compiles getwad against the system libcurl. The curl installer
# has no sources and downloads the static binary from the release.
build_getwad_from_tree() {
    local root="$1" tmp
    need_cmd make
    need_cmd cc
    info "🛠️  Building getwad from ${root}/src/getwad"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/zserv-getwad-build.XXXXXX")"
    if ! make -C "$tmp" -f "$root/src/getwad/Makefile" ||
        ! install -m 755 "$tmp/getwad" "$GETWAD_BIN"; then
        rm -rf -- "$tmp"
        die "getwad failed to build or install. Check the destination and install a C compiler, make, libcurl and the zlib headers."
    fi
    rm -rf -- "$tmp"
    local ini="$BINDIR/getwad.ini" baseline="$BINDIR/.getwad.ini.sha256"
    if [[ ! -L "$ini" ]] && { [[ ! -s "$ini" ]] ||
        [[ -s "$baseline" && "$(sha256sum <"$ini" | awk '{print $1}')" == "$(cat "$baseline")" ]]; }; then
        install -m 644 "$root/templates/getwad/getwad.ini" "$ini"
        sha256sum <"$ini" | awk '{print $1}' >"$baseline"
    fi
    install -m 644 "$root/src/getwad/VERSION" "${BINDIR}/getwad.version"
    info "✅ getwad built from the checkout at ${GETWAD_BIN}"
}

place_server_sample() {
    local name="$1" source="$2" asset="$3" dir ext dest
    dir="${CFGDIR}/${name}"
    mkdir -p -- "$dir"
    # Set the default before completing the pair, so an active daemon sees
    # a disabled sample. Preserve the operator's intent on a reinstall.
    if [[ ! -e "$dir/$name.cfg" && ! -e "$dir/$name.rsp" && ! -e "$dir/nostart" ]]; then
        : >"$dir/nostart"
    fi
    for ext in cfg rsp; do
        dest="$dir/$name.$ext"
        if [[ -e "$dest" ]]; then
            info "  ${dest} already present, left in place"
        elif [[ -n "$RELEASE_TAG" ]]; then
            publish_asset "$asset.$ext" "$dest" 600
        else
            cp -p -- "$source/$asset.$ext" "$dest"
        fi
    done
}

# True when the first version is strictly newer. Compared as versions, so
# 2.9.10 sorts above 2.9.9. An empty installed version is not newer.
version_gt() {
    local winner
    [[ -n "$1" && -n "$2" ]] || return 1
    winner="$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)"
    [[ "$winner" == "$1" && "$1" != "$2" ]]
}

# MANAGER_VERSION= from a manager script. Empty when the line is absent.
manager_version_of() {
    local file="$1" found=""
    [[ -f "$file" ]] || return 1
    found="$(grep -m1 -E '^MANAGER_VERSION=' "$file" | cut -d= -f2- | tr -d "'\"[:space:]")"
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found"
}

# Obtain every required release file before modifying the installation.
prepare_release() {
    local target="$1" force="$2" sample ext asset
    release_manifest "$MANAGER_NAME" getwad getwad.ini getwad.version template.cfg template.rsp coop.cfg coop.rsp
    stage_manager "$target"
    if [[ -f "$target" && -f "$RELEASE_STAGE/$MANAGER_NAME" && "$force" != --force ]]; then
        die "A different script is already at $target. Run $INSTALLER_NAME --force to replace it."
    fi
    for sample in example coop; do
        asset="$sample"
        [[ "$sample" != example ]] || asset=template
        for ext in cfg rsp; do
            if [[ ! -e "$CFGDIR/$sample/$sample.$ext" ]]; then
                stage_asset "$asset.$ext" "$CFGDIR/$sample/$sample.$ext"
            fi
        done
    done
    stage_getwad
}

# The running daemon loaded the previous script. After a version change, stop
# it and start the file just installed. Same version: leave the process. No
# daemon: do not start one. Server sessions are not this process.
restart_daemon_if_version_changed() {
    local target="$1" previous="$2" now="" was_up=0
    [[ "$previous" != "-" ]] || return 0
    now="$(manager_version_of "$target" || true)"
    [[ -n "$now" && "$now" != "$previous" ]] || return 0
    # Recorded before stop, which removes the pid file and the socket.
    if [[ -S "${RUNDIR}/manager.sock" || -f "${RUNDIR}/manager.pid" ]]; then
        was_up=1
    fi
    (( was_up )) || return 0
    info "🔁 Manager ${previous} → ${now}, restarting the daemon"
    INSTALL_DIR="$INSTALL_DIR" USERBIN="$USERBIN" "$target" daemon stop || return 1
    INSTALL_DIR="$INSTALL_DIR" USERBIN="$USERBIN" "$target" daemon start
}

install_all() {
    local force="${1:-}" dir root templates coop_dir target="$USERBIN/$MANAGER_NAME"
    local previous="-" have="" offered="" checkout_manager="" replace=0
    case "$force" in
        ""|--force) ;;
        *) die "Unknown option: ${force} (expected --force)" ;;
    esac
    for cmd in curl tar strings crontab install mkdir cp chmod mv sha256sum; do
        need_cmd "$cmd"
    done
    if [[ -f "$target" ]]; then
        previous="$(manager_version_of "$target" || true)"
        [[ "$previous" =~ ^[0-9]+([.][0-9]+)*$ ]] || previous="-"
    fi
    dir="$(script_root)"
    if [[ -z "$RELEASE_TAG" ]]; then
        root="$(checkout_root "$dir")"
        [[ -n "$root" ]] || die "Run this source installer from a checkout or use the GitHub release installer."
        info "🛠️  Installing from the checkout at $root"
        templates="$root/templates/server"
        coop_dir="$root/examples/servers/coop"
        checkout_manager="$root/src/$MANAGER_NAME"
        manager_version_of "$checkout_manager" >/dev/null || die "Invalid manager in $root/src"
        bash -n "$checkout_manager" || die "Invalid manager script"
        if ! cmp -s -- "$checkout_manager" "$target"; then
            [[ ! -f "$target" || "$force" == --force ]] || die "A different script is already at $target. Re-run with --force."
            replace=1
        fi
        offered="$(cat "$root/src/getwad/VERSION")"
        [[ -n "$offered" ]] || die "GetWAD version is empty"
        [[ ! -f "$BINDIR/getwad.version" ]] || have="$(cat "$BINDIR/getwad.version")"
    else
        templates=""
        coop_dir=""
        RELEASE_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/zserv-install.XXXXXX")"
        trap 'rm -rf -- "$RELEASE_STAGE"' EXIT
        RELEASE_BUNDLE=""
        if [[ -n "$dir" && -f "$dir/$MANAGER_NAME" ]]; then
            RELEASE_BUNDLE="$dir"
            info "🛠️  Installing from the unpacked release at $RELEASE_BUNDLE"
        else
            info "🛠️  Installing from ${GETWAD_DOWNLOAD_BASE%/}/$RELEASE_TAG/"
        fi
        prepare_release "$target" "$force"
        [[ ! -f "$RELEASE_STAGE/$MANAGER_NAME" ]] || replace=1
    fi

    mkdir -p "$USERBIN" "$BINDIR" "$CFGDIR" "$WADDIR" "$LOGDIR" "$RUNDIR"
    if (( replace )) && [[ "$previous" != "-" ]]; then
        cp -p -- "$target" "$target.$previous"
    fi
    if [[ -n "$RELEASE_TAG" ]]; then
        publish_asset "$MANAGER_NAME" "$target" 755
        publish_getwad
    else
        if (( replace )) || [[ ! -x "$target" ]]; then install -m 755 "$checkout_manager" "$target"; fi
        if [[ ! -x "$GETWAD_BIN" || -z "$have" ]] || version_gt "$offered" "$have"; then
            build_getwad_from_tree "$root"
        fi
    fi
    place_server_sample example "$templates" template
    place_server_sample coop "$coop_dir" coop

    ensure_user_path
    info "🛠️  Installing crontab entries..."
    install_crontab "$target"

    # zserv comes from ZDaemon, not from this release. The manager knows how.
    if [[ ! -x "$ZSERV_BIN" ]]; then
        INSTALL_DIR="$INSTALL_DIR" USERBIN="$USERBIN" BINDIR="$BINDIR" CFGDIR="$CFGDIR" \
            WADDIR="$WADDIR" LOGDIR="$LOGDIR" RUNDIR="$RUNDIR" ZSERV_BIN="$ZSERV_BIN" \
            "$target" update-zserv
    else
        info "✅ zserv binary already present — skipping download (use 'update-zserv' to refresh it)"
    fi

    restart_daemon_if_version_changed "$target" "$previous"

    cat <<EOF

Install finished.
  manager:   ${target}
  data:      ${INSTALL_DIR}
  example:   ${CFGDIR}/example/
  coop:      ${CFGDIR}/coop/
  game WADs: the manager fetches missing files into ${WADDIR}/ before launching a game server

Try the cooperative server (use a free port in coop.rsp):
  ${target} enable coop
  ${target} status
  ${target} disable coop

If coop was explicitly stopped, resume it after enabling it:
  ${target} start coop

More commands:
  ${target} help
  ${target} update
EOF
}

install_all "${1:-}"
