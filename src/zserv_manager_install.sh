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
# GitHub's "latest" is a flag, not a tag. releases/latest/download/<file>
# follows it. releases/download/latest/<file> is a 404 and is not used.
#
# zserv itself is not in the release. After the manager is in place this script
# asks it to run update-zserv, which downloads the linux26 build from ZDaemon.
#
# Repeat runs keep the existing sample configurations and markers, and replace the
# marked crontab block without touching other jobs. --force replaces the
# manager in ~/bin. getwad is built or downloaded when it is missing, and
# again when getwad.version in this tree or in the release is newer than the
# copy already installed. The same version is left in place. The published
# getwad is a static binary, so it does not need the host's libcurl or a
# particular glibc. The manager fetches the configured game WADs at start.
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
# releases/latest/download follows the release GitHub currently marks latest.
LATEST_BASE="${LATEST_BASE:-https://github.com/${GETWAD_REPO}/releases/latest/download}"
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

# A curl retry covers HTTP 429 and temporary server errors, but not a TLS
# handshake failure (35) or an interrupted transfer (18, 52, 55, 56).
download_release_asset() {
    local url dest attempt rc
    url="$1"
    dest="$2"
    for attempt in 1 2 3; do
        : >"$dest" || return 1
        if curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 \
            --speed-limit 100 --speed-time 30 -o "$dest" "$url"; then
            return 0
        else
            rc=$?
        fi
        case "$rc" in
            7|18|35|52|55|56) ;; # Connection or transfer failure.
            28) break ;; # curl already retries timeouts.
            *) return "$rc" ;; # Includes HTTP rejection and invalid certificates.
        esac
        if (( attempt < 3 )); then
            info "↻ Retrying ${url##*/} (curl exit ${rc})"
            sleep 2
        fi
    done
    if command -v wget >/dev/null 2>&1; then
        info "↻ Trying wget for ${url##*/}"
        : >"$dest" || return 1
        wget -q --timeout=30 --tries=2 -O "$dest" "$url"
    else
        return "$rc"
    fi
}

# Stage in the destination directory: a failed request must not leave a
# partial file in a location a later run treats as an installed asset.
fetch() {
    # bash 5.3.9 with set -u treats `local name="$1"` as an unbound `name` when
    # the script itself is read from a pipe (`curl | bash`). Declare, then assign.
    local name dest url partial
    name="$1"
    dest="$2"
    url="${LATEST_BASE}/${name}"
    info "⬇️  ${name}"
    partial="$(mktemp "${dest}.download.XXXXXX")" || return 1
    if ! download_release_asset "$url" "$partial" || [[ ! -s "$partial" ]]; then
        rm -f -- "$partial"
        info "❌ Could not download a non-empty ${name} from ${url}"
        return 1
    fi
    if ! mv -fT -- "$partial" "$dest"; then
        rm -f -- "$partial"
        return 1
    fi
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
    install -m 644 "$root/templates/getwad/getwad.ini" "${BINDIR}/getwad.ini"
    install -m 644 "$root/src/getwad/VERSION" "${BINDIR}/getwad.version"
    info "✅ getwad built from the checkout at ${GETWAD_BIN}"
}

install_getwad_from_release() {
    local bundle="$1" tmp
    if [[ -n "$bundle" ]]; then
        install -m 755 "$bundle/getwad" "$GETWAD_BIN"
        install -m 644 "$bundle/getwad.ini" "${BINDIR}/getwad.ini"
        install -m 644 "$bundle/getwad.version" "${BINDIR}/getwad.version"
        info "✅ getwad installed at ${GETWAD_BIN}"
        return
    fi
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/getwad.XXXXXX")"
    if ! fetch getwad "$tmp/getwad" || ! fetch getwad.version "$tmp/getwad.version" ||
        ! fetch getwad.ini "$tmp/getwad.ini"; then
        rm -rf -- "$tmp"
        die "Could not download the GetWAD release files"
    fi
    install -m 755 "$tmp/getwad" "$GETWAD_BIN"
    tr -d '[:space:]' <"$tmp/getwad.version" >"${BINDIR}/getwad.version"
    printf '\n' >>"${BINDIR}/getwad.version"
    install -m 644 "$tmp/getwad.ini" "${BINDIR}/getwad.ini"
    rm -rf -- "$tmp"
    info "✅ getwad installed at ${GETWAD_BIN}"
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
        elif [[ -n "$source" ]]; then
            cp -p -- "$source/$asset.$ext" "$dest"
        else
            fetch "$asset.$ext" "$dest" || die "Could not install ${dest}"
        fi
    done
}

# Version recorded next to the installed getwad. Empty when the stamp is absent.
installed_getwad_version() {
    local stamp="${BINDIR}/getwad.version" found=""
    [[ -f "$stamp" ]] || return 1
    found="$(tr -d '[:space:]' <"$stamp")"
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found"
}

# True when the first version is strictly newer. Compared as versions, so
# 2.9.10 sorts above 2.9.9. An empty installed version is not newer.
version_gt() {
    local winner
    [[ -n "$1" && -n "$2" ]] || return 1
    winner="$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)"
    [[ "$winner" == "$1" && "$1" != "$2" ]]
}

# True when getwad has to be built or downloaded. A missing binary, or a
# missing version stamp, always does. A local install compares its version
# file. A remote install fetches getwad.version, so the binary
# is downloaded only when that version is newer than the installed one.
getwad_needs_install() {
    local version_file="$1" have="" offered="" page
    [[ -x "$GETWAD_BIN" ]] || return 0
    have="$(installed_getwad_version || true)"
    [[ -n "$have" ]] || return 0
    if [[ -n "$version_file" ]]; then
        offered="$(tr -d '[:space:]' <"$version_file")"
        [[ -n "$offered" ]] || die "GetWAD version is empty: ${version_file}"
        version_gt "$offered" "$have"
        return
    fi
    page="$(mktemp "${TMPDIR:-/tmp}/getwad.version.XXXXXX")"
    if ! fetch getwad.version "$page"; then
        rm -f -- "$page"
        die "Could not read getwad.version from ${LATEST_BASE}/getwad.version"
    fi
    offered="$(tr -d '[:space:]' <"$page")"
    rm -f -- "$page"
    [[ -n "$offered" ]] || die "Downloaded getwad.version is empty"
    version_gt "$offered" "$have"
}

# MANAGER_VERSION= from a manager script. Empty when the line is absent.
manager_version_of() {
    local file="$1" found=""
    [[ -f "$file" ]] || return 1
    found="$(grep -m1 -E '^MANAGER_VERSION=' "$file" | cut -d= -f2- | tr -d "'\"[:space:]")"
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found"
}

# The file written to ~/bin must be the manager, and it must parse, before it
# replaces whatever is already there. Prints the version that was installed
# before this run, or "-" when there was nothing to replace. The caller restarts
# the daemon only when that version and the new one differ.
install_manager() {
    local root force target tmp src previous="-"
    root="$1"
    force="$2"
    target="$3"
    tmp=""
    src=""
    if [[ -f "$target" ]]; then
        previous="$(manager_version_of "$target" || true)"
        [[ -n "$previous" ]] || previous="-"
    fi
    if [[ -n "$root" && -f "${root}/${MANAGER_NAME}" ]]; then
        src="${root}/${MANAGER_NAME}"
        grep -q '^MANAGER_VERSION=' "$src" || die "${src} is not ${MANAGER_NAME}"
        bash -n "$src" || die "${src} does not parse"
        if [[ "$src" != "$target" ]]; then
            if [[ -f "$target" && "$force" != "--force" ]] && ! cmp -s "$src" "$target"; then
                die "A different script is already at ${target}. Re-run with: ${INSTALLER_NAME} --force"
            fi
            if [[ -f "$target" && "$previous" != "-" && "$previous" != "$(manager_version_of "$src")" ]]; then
                cp -p -- "$target" "${target}.${previous}"
            fi
            install -m 755 "$src" "$target"
        fi
        info "✅ ${MANAGER_NAME} installed at ${target}"
        printf '%s\n' "$previous"
        return 0
    fi

    tmp="$(mktemp "${TMPDIR:-/tmp}/zserv-manager.XXXXXX.sh")"
    if ! fetch "$MANAGER_NAME" "$tmp"; then
        rm -f -- "$tmp"
        die "Could not download ${MANAGER_NAME} from ${LATEST_BASE}/${MANAGER_NAME}"
    fi
    grep -q '^MANAGER_VERSION=' "$tmp" || { rm -f -- "$tmp"; die "Downloaded file is not ${MANAGER_NAME}"; }
    bash -n "$tmp" || { rm -f -- "$tmp"; die "Downloaded ${MANAGER_NAME} does not parse"; }
    if [[ -f "$target" && "$force" != "--force" ]] && ! cmp -s "$tmp" "$target"; then
        rm -f -- "$tmp"
        die "A different script is already at ${target}. Re-run with: curl -fsSL ${LATEST_BASE}/${INSTALLER_NAME} | bash -s -- --force"
    fi
    if [[ -f "$target" && "$previous" != "-" && "$previous" != "$(manager_version_of "$tmp")" ]]; then
        cp -p -- "$target" "${target}.${previous}"
    fi
    install -m 755 "$tmp" "$target"
    rm -f -- "$tmp"
    info "✅ ${MANAGER_NAME} installed at ${target}"
    printf '%s\n' "$previous"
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
    local force dir root bundle="" manager_dir="" templates="" coop_dir="" wad_version="" target previous
    force="${1:-}"
    root=""
    target="${USERBIN}/${MANAGER_NAME}"
    previous="-"
    case "$force" in
        ""|--force) ;;
        *) die "Unknown option: ${force} (expected --force)" ;;
    esac

    for cmd in curl tar strings crontab install mkdir cp chmod mv; do
        need_cmd "$cmd"
    done

    dir="$(script_root)"
    root="$(checkout_root "$dir")"
    if [[ -n "$root" ]]; then
        manager_dir="$root/src"
        templates="$root/templates/server"
        coop_dir="$root/examples/servers/coop"
        wad_version="$root/src/getwad/VERSION"
        info "🛠️  Installing from the checkout at ${root}"
    elif [[ -n "$dir" && -f "$dir/$MANAGER_NAME" ]]; then
        local asset
        for asset in template.cfg template.rsp coop.cfg coop.rsp getwad getwad.ini getwad.version; do
            [[ -s "$dir/$asset" ]] || die "Incomplete release: missing ${dir}/${asset}"
        done
        bundle="$dir"
        manager_dir="$dir"
        templates="$dir"
        coop_dir="$dir"
        wad_version="$dir/getwad.version"
        info "🛠️  Installing from the unpacked release at ${bundle}"
    else
        info "🛠️  Installing from ${LATEST_BASE}/"
    fi

    mkdir -p "$USERBIN" "$BINDIR" "$CFGDIR" "$WADDIR" "$LOGDIR" "$RUNDIR"
    previous="$(install_manager "$manager_dir" "$force" "$target")"
    place_server_sample example "$templates" template
    place_server_sample coop "$coop_dir" coop

    # Missing binary, or a newer getwad.version than the one recorded beside
    # the installed copy. --force still replaces the manager. It does not by
    # itself download getwad again when the version is the same.
    if getwad_needs_install "$wad_version"; then
        if [[ -n "$root" ]]; then
            build_getwad_from_tree "$root" \
                || die "A checkout install builds getwad from source. Install a C compiler, make, libcurl, and the zlib headers (Debian: zlib1g-dev)."
        else
            install_getwad_from_release "$bundle"
        fi
    else
        info "✅ getwad $(installed_getwad_version) already installed"
    fi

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
