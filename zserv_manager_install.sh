#!/usr/bin/env bash
#
# Installer for zserv-hosting. This is the only install path.
#
# From the release GitHub marks latest:
#   curl -fsSL https://github.com/drkop/zserv-hosting/releases/latest/download/zserv_manager_install.sh | bash
#
# From a git checkout, where this file sits next to the templates:
#   ./zserv_manager_install.sh
#
# curl | bash never copies its own text. The pipe is already consumed by the
# time a script could read $0, so that would save an empty file. This script
# downloads zserv_manager.sh (and the other release files) instead.
#
# A checkout has the files beside it, so those are copied and getwad is built
# from getwad/. A piped copy has no neighbours and no sources: every file comes
# from releases/latest/download/<file>, and a missing file stops the install.
# There is no fallback between the two.
#
# GitHub's "latest" is a flag, not a tag. releases/latest/download/<file>
# follows it. releases/download/latest/<file> is a 404 and is not used.
#
# zserv itself is not in the release. After the manager is in place this script
# asks it to run update-zserv, which downloads the linux26 build from ZDaemon.
#
# Repeat runs keep an example config that already exists, and replace the
# marked crontab block without touching other jobs. --force replaces the
# manager in ~/bin. getwad is built or downloaded when it is missing, and
# again when getwad.version in this tree or in the release is newer than the
# copy already installed. The same version is left in place. The published
# getwad is a static binary, so it does not need the host's libcurl or a
# particular glibc. bfg_training.wad and sounds_.wad are copied only when
# that name is not already in wads/.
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

# Directory of this file when it is a real file. Empty for curl | bash,
# where $0 is a pipe and has no neighbours to copy.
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

# One file of the release marked latest. curl -fsSL follows the redirect to the
# real tag, so this script does not need to know the version. -s keeps curl's
# progress meter off; the caller prints the one line for this file.
fetch() {
    # bash 5.3.9 with set -u treats `local name="$1"` as an unbound `name` when
    # the script itself is read from a pipe (`curl | bash`). Declare, then assign.
    local name dest url
    name="$1"
    dest="$2"
    url="${LATEST_BASE}/${name}"
    info "⬇️  ${name}"
    # -s: no progress meter. The line above is the only trace of this download.
    curl -fsSL --retry 3 --retry-delay 2 --speed-limit 100 --speed-time 30 -o "$dest" "$url" \
        || die "Could not download ${name} from ${url}"
    [[ -s "$dest" ]] || die "Downloaded ${name} is empty"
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
    local root built
    root="$1"
    [[ -n "$root" && -f "${root}/getwad/Makefile" && -f "${root}/getwad/src/getwad.c" ]] || return 1
    need_cmd make
    need_cmd cc
    info "🛠️  Building getwad from ${root}/getwad"
    make -C "${root}/getwad" \
        || die "getwad failed to build. Install a C compiler, make, libcurl, and the zlib headers (Debian: zlib1g-dev)."
    built="${root}/getwad/getwad"
    [[ -x "$built" && -s "$built" ]] || die "getwad build produced no binary"
    install -m 755 "$built" "$GETWAD_BIN"
    if [[ -f "${root}/getwad/getwad.ini" ]]; then
        cp -p -- "${root}/getwad/getwad.ini" "${BINDIR}/getwad.ini"
    fi
    if [[ -f "${root}/getwad/VERSION" ]]; then
        tr -d '[:space:]' <"${root}/getwad/VERSION" >"${BINDIR}/getwad.version"
        printf '\n' >>"${BINDIR}/getwad.version"
    fi
    info "✅ getwad built from the checkout at ${GETWAD_BIN}"
}

install_getwad_from_release() {
    local tmp ver
    tmp="$(mktemp "${TMPDIR:-/tmp}/getwad.XXXXXX")"
    fetch "getwad" "$tmp"
    install -m 755 "$tmp" "$GETWAD_BIN"
    rm -f -- "$tmp"
    ver="$(mktemp "${TMPDIR:-/tmp}/getwad.version.XXXXXX")"
    fetch "getwad.version" "$ver"
    tr -d '[:space:]' <"$ver" >"${BINDIR}/getwad.version"
    printf '\n' >>"${BINDIR}/getwad.version"
    rm -f -- "$ver"
    ver="$(mktemp "${TMPDIR:-/tmp}/getwad.ini.XXXXXX")"
    fetch "getwad.ini" "$ver"
    install -m 644 "$ver" "${BINDIR}/getwad.ini"
    rm -f -- "$ver"
    info "✅ getwad installed at ${GETWAD_BIN}"
}

place_templates() {
    local root
    root="$1"
    mkdir -p "${CFGDIR}/example" "$WADDIR"
    if [[ ! -e "${CFGDIR}/example/example.cfg" ]]; then
        if [[ -n "$root" ]]; then
            cp -p -- "${root}/template.cfg" "${CFGDIR}/example/example.cfg"
        else
            fetch "template.cfg" "${CFGDIR}/example/example.cfg"
        fi
        info "  example config: ${CFGDIR}/example/example.cfg"
    else
        info "  example config already present, left in place"
    fi
    if [[ ! -e "${CFGDIR}/example/example.rsp" ]]; then
        if [[ -n "$root" ]]; then
            cp -p -- "${root}/template.rsp" "${CFGDIR}/example/example.rsp"
        else
            fetch "template.rsp" "${CFGDIR}/example/example.rsp"
        fi
        info "  example response file: ${CFGDIR}/example/example.rsp"
    else
        info "  example response file already present, left in place"
    fi
    # Keep the example from auto-starting until the operator removes this marker.
    if [[ ! -e "${CFGDIR}/example/nostart" && ! -e "${CFGDIR}/example/.example-reviewed" ]]; then
        : >"${CFGDIR}/example/nostart"
    fi
}

# These two files ship with the installer and do not change between releases.
# A name already in wads/ is the operator's copy, so it is not downloaded again.
place_bundled_wads() {
    local root wad dest
    root="$1"
    mkdir -p "$WADDIR"
    for wad in bfg_training.wad sounds_.wad; do
        dest="${WADDIR}/${wad}"
        if [[ -s "$dest" ]]; then
            info "  ${wad} already present, left in place"
            continue
        fi
        if [[ -n "$root" && -f "${root}/${wad}" ]]; then
            cp -p -- "${root}/${wad}" "$dest"
            info "  ${wad}"
        else
            fetch "$wad" "$dest"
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
# missing version stamp, always does. A checkout compares getwad/VERSION in
# the tree. A release compares the small getwad.version file, so the binary
# is downloaded only when that version is newer than the installed one.
getwad_needs_install() {
    local root="$1" have="" offered="" page
    [[ -x "$GETWAD_BIN" ]] || return 0
    have="$(installed_getwad_version || true)"
    [[ -n "$have" ]] || return 0
    if [[ -n "$root" && -f "${root}/getwad/VERSION" ]]; then
        offered="$(tr -d '[:space:]' <"${root}/getwad/VERSION")"
        version_gt "$offered" "$have"
        return
    fi
    page="$(mktemp "${TMPDIR:-/tmp}/getwad.version.XXXXXX")"
    if ! curl -fsSL --retry 3 --retry-delay 2 --speed-limit 100 --speed-time 30 \
        -o "$page" "${LATEST_BASE}/getwad.version"; then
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
    fetch "$MANAGER_NAME" "$tmp"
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
    local force root target previous
    force="${1:-}"
    root=""
    target="${USERBIN}/${MANAGER_NAME}"
    previous="-"
    case "$force" in
        ""|--force) ;;
        *) die "Unknown option: ${force} (expected --force)" ;;
    esac

    for cmd in curl tar strings crontab install mkdir cp chmod; do
        need_cmd "$cmd"
    done

    root="$(script_root || true)"
    if [[ -n "$root" && -f "${root}/template.cfg" && -f "${root}/${MANAGER_NAME}" ]]; then
        info "🛠️  Installing from the checkout at ${root}"
    else
        info "🛠️  Installing from ${LATEST_BASE}/"
        root=""
    fi

    mkdir -p "$USERBIN" "$BINDIR" "$CFGDIR" "$WADDIR" "$LOGDIR" "$RUNDIR" "${CFGDIR}/example"
    previous="$(install_manager "$root" "$force" "$target")"
    place_templates "$root"
    place_bundled_wads "$root"

    # Missing binary, or a newer getwad.version than the one recorded beside
    # the installed copy. --force still replaces the manager. It does not by
    # itself download getwad again when the version is the same.
    if getwad_needs_install "$root"; then
        if [[ -n "$root" ]]; then
            build_getwad_from_tree "$root" \
                || die "A checkout install builds getwad from source. Install a C compiler, make, libcurl, and the zlib headers (Debian: zlib1g-dev)."
        else
            install_getwad_from_release
        fi
    else
        info "✅ getwad $(installed_getwad_version) already installed"
    fi

    ensure_user_path
    info "🛠️  Installing crontab entries..."
    install_crontab "$target"

    # zserv comes from ZDaemon, not from this release. The manager knows how.
    if [[ ! -x "$ZSERV_BIN" ]]; then
        "$target" update-zserv
    else
        info "✅ zserv binary already present — skipping download (use 'update-zserv' to refresh it)"
    fi

    restart_daemon_if_version_changed "$target" "$previous"

    cat <<EOF

Install finished.
  manager:   ${target}
  data:      ${INSTALL_DIR}
  example:   ${CFGDIR}/example/   (auto-start is off until you remove nostart)
  iwad:      freedoom2.wad is fetched into ${WADDIR}/ when the example is started

Next:
  ${target} status
  ${target} help
  ${target} update
EOF
}

install_all "${1:-}"
