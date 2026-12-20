#!/usr/bin/env bash
# Assemble the core release and the standalone assets used by the installer.
set -euo pipefail

if (( $# != 3 )); then
    printf 'Usage: %s <tag> <static-getwad> <output-directory>\n' "$0" >&2
    exit 2
fi

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
tag="$1"
getwad="$2"
output="$3"
mkdir -p -- "$output"
output="$(cd -- "$output" && pwd)"
if [[ -n "$(find "$output" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    printf 'Release output directory must be empty: %s\n' "$output" >&2
    exit 1
fi
version="$(sed -n 's/^MANAGER_VERSION="\([0-9.]*\)"$/\1/p' "$root/src/zserv_manager.sh")"
if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ || "$tag" != "v$version" ]]; then
    printf 'Release tag %s must match manager version %s\n' "$tag" "$version" >&2
    exit 1
fi

[[ -s "$getwad" && -x "$getwad" ]]
elf_dynamic="$(readelf -d -- "$getwad")"
if [[ "$elf_dynamic" == *NEEDED* ]]; then
    printf 'The release requires a static GetWAD binary.\n' >&2
    exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
stage="$tmp/zserv-hosting"
mkdir -- "$stage"

# Keep the public asset basenames stable for existing update clients.
install -m 755 "$root/src/zserv_manager.sh" "$stage/"
# Both published commands must work as single files. Include the same defaults,
# version checks and release helpers, then pin the installer before hashing it.
for block in installation release; do
    sed -n "/^# BEGIN $block helpers\$/,/^# END $block helpers\$/p" "$stage/zserv_manager.sh" >>"$tmp/helpers"
    grep -qx "# END $block helpers" "$tmp/helpers"
done
installer="$stage/zserv_manager_install.sh"
sed -e "s/^RELEASE_TAG=\"\"$/RELEASE_TAG=\"$tag\"/" \
    -e "/^# RELEASE_HELPERS\$/r $tmp/helpers" "$root/src/zserv_manager_install.sh" >"$installer"
grep -Fxq "RELEASE_TAG=\"$tag\"" "$installer"
grep -qx '# END release helpers' "$installer"
bash -n "$installer"
chmod 755 "$installer"
install -m 644 "$root/templates/server/template.cfg" "$root/templates/server/template.rsp" "$stage/"
install -m 644 "$root/examples/servers/coop/coop.cfg" "$root/examples/servers/coop/coop.rsp" "$stage/"
install -m 755 "$getwad" "$stage/getwad"
install -m 644 "$root/templates/getwad/getwad.ini" "$stage/getwad.ini"
install -m 644 "$root/src/getwad/VERSION" "$stage/getwad.version"
install -m 644 "$root/src/getwad/COPYING" "$stage/getwad-COPYING"
install -m 644 "$root/LICENSE" "$stage/LICENSE"

files=(zserv_manager.sh zserv_manager_install.sh template.cfg template.rsp coop.cfg coop.rsp
    getwad getwad.ini getwad.version getwad-COPYING LICENSE)
archive="zserv-hosting-${tag}.tar.gz"
# The internal manifest covers the unpacked files. The public one also
# covers the compressed archive, which cannot contain its own digest.
(cd -- "$stage" && sha256sum -- "${files[@]}") >"$stage/SHA256SUMS"
tar -C "$tmp" -czf "$tmp/$archive" zserv-hosting

for asset in "${files[@]}"; do
    cp -p -- "$stage/$asset" "$output/"
done
cp -p -- "$tmp/$archive" "$output/"
cp -- "$stage/SHA256SUMS" "$tmp/SHA256SUMS"
(cd -- "$output" && sha256sum -- "$archive") >>"$tmp/SHA256SUMS"
install -m 644 "$tmp/SHA256SUMS" "$output/SHA256SUMS"