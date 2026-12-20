#!/usr/bin/env python3
"""Check the core release contract using a static GetWAD built from this checkout."""

import hashlib
import os
import re
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / "scripts" / "package-release.sh"
SOURCES = {
    "zserv_manager.sh": ROOT / "src/zserv_manager.sh",
    "zserv_manager_install.sh": ROOT / "src/zserv_manager_install.sh",
    "template.cfg": ROOT / "templates/server/template.cfg",
    "template.rsp": ROOT / "templates/server/template.rsp",
    "coop.cfg": ROOT / "examples/servers/coop/coop.cfg",
    "coop.rsp": ROOT / "examples/servers/coop/coop.rsp",
    "getwad.ini": ROOT / "templates/getwad/getwad.ini",
    "getwad.version": ROOT / "src/getwad/VERSION",
    "getwad-COPYING": ROOT / "src/getwad/COPYING",
    "LICENSE": ROOT / "LICENSE",
}


def require(condition, message):
    if not condition:
        raise AssertionError(message)
    print(f"ok  {message}")


def main(binary):
    version = re.search(r'^MANAGER_VERSION="([0-9.]+)"$', SOURCES["zserv_manager.sh"].read_text(), re.M)[1]
    tag = f"v{version}"
    archive_name = f"zserv-hosting-{tag}.tar.gz"
    sources = {**SOURCES, "getwad": binary}
    with tempfile.TemporaryDirectory(prefix="zserv-package-") as temp:
        work = Path(temp)
        output = work / "release"
        subprocess.run(["bash", PACKAGE, tag, binary, output], cwd=work, check=True)
        names = {path.name for path in output.iterdir()}
        require(names == set(sources) | {archive_name, "SHA256SUMS"},
                "the release contains only the core allow-list")
        manager = sources["zserv_manager.sh"].read_bytes()
        # Bash may resolve a bare script name through PATH. It must still
        # run the command, whereas a checkout import only loads the helpers.
        env = {**os.environ, "HOME": temp, "RUNDIR": str(work / "run"),
               "PATH": f"{ROOT / 'src'}:{os.environ['PATH']}"}
        result = subprocess.run(["bash", "zserv_manager.sh", "help"], env=env, cwd=work,
                                check=True, capture_output=True, text=True)
        require(result.stdout.startswith(f"zserv-hosting {version}\n") and not result.stderr,
                "the manager runs normally when Bash finds it on PATH")
        subprocess.run(["bash", "-ec", '''
            umask 022
            trap : EXIT
            before=$(trap -p EXIT)
            source "$1"
            test "$(trap -p EXIT)" = "$before"
            test "$(umask)" = 0022
            test "$(manager_version_of "$1")" = "$2"
            version_gt 2.9.10 2.9.9
            if version_gt 2.9.9 2.9.10 || version_gt 2.9.9 2.9.9 || version_gt 2.9.9 ""; then exit 1; fi
            mkdir -p "$RUNDIR"
            echo "$$" >"$DAEMON_PID"
            daemon_pid_alive
            if daemon_present; then exit 1; fi
        ''', "bash", sources["zserv_manager.sh"], version], env=env, cwd=work, check=True)
        require(not (work / "run/manager.sock").exists(),
                "the shared helpers preserve traps and umask and reject a live PID without a socket")
        helpers = b"".join(re.search(rb"^# BEGIN " + block + rb" helpers\n.*?^# END " + block + rb" helpers\n",
                                     manager, re.M | re.S)[0] for block in (b"installation", b"release"))
        for name, source in sources.items():
            expected = source.read_bytes()
            if name == "zserv_manager_install.sh":
                expected = expected.replace(b'RELEASE_TAG=""', f'RELEASE_TAG="{tag}"'.encode(), 1)
                expected = expected.replace(b'# RELEASE_HELPERS\n', b'# RELEASE_HELPERS\n' + helpers, 1)
                require(all(expected.count(b"\n" + fn + b"() {") == 1 for fn in
                            (b"need_cmd", b"manager_version_of", b"version_gt", b"sha256_file", b"getwad_ini_is_local",
                             b"restart_daemon_if_version_changed", b"download_file")),
                        "the standalone installer has one copy of each shared helper")
                require(expected.count(f'RELEASE_TAG="{tag}"'.encode()) == 1,
                        "installer is pinned to the manager tag")
            require((output / name).read_bytes() == expected, f"{name} matches its source")
        checksum_lines = (output / "SHA256SUMS").read_text().splitlines()
        checksums = dict(line.split("  ", 1)[::-1] for line in checksum_lines)
        require(set(checksums) == names - {"SHA256SUMS"}, "checksums cover every release asset")
        for name, digest in checksums.items():
            require(hashlib.sha256((output / name).read_bytes()).hexdigest() == digest, f"checksum matches {name}")
        with tarfile.open(output / archive_name) as archive:
            members = [member for member in archive.getmembers() if not member.isdir()]
            require({member.name for member in members} == {f"zserv-hosting/{name}" for name in (*sources, "SHA256SUMS")},
                    "the archive has the same core assets, including coop, and omits WADs, web files and tests")
            for member in members:
                name = Path(member.name).name
                if name == "SHA256SUMS":
                    require(archive.extractfile(member).read().decode().splitlines() == checksum_lines[:-1],
                            "the archive contains checksums for its unpacked files")
                    continue
                require(member.isfile() and archive.extractfile(member).read() == (output / name).read_bytes(),
                        f"archive asset matches {name}")
                if name.endswith(".sh") or name == "getwad":
                    require(bool(member.mode & 0o111), f"{name} is executable in the archive")

        for bad_tag, dest, reason in [("v0.0.0", work / "bad", "mismatched tag"),
                                      (tag, output, "nonempty output directory")]:
            result = subprocess.run(["bash", PACKAGE, bad_tag, binary, dest], capture_output=True, text=True)
            require(result.returncode != 0, f"packaging rejects a {reason}")
        require(os.access(output / "zserv_manager_install.sh", os.X_OK), "the standalone installer is executable")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: release_layout_test.py <freshly-built-static-getwad>")
    main(Path(sys.argv[1]).resolve())