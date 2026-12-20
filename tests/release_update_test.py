#!/usr/bin/env python3
"""Exercise the installed update commands against a release served over loopback."""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
MANAGER = ROOT / "src/zserv_manager.sh"
API = "/api/releases/latest"
FALLBACK = "/releases/latest/download/SHA256SUMS"


class Mirror(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        self.server.requests.append(self.path)
        if self.path == API:
            if self.server.api_status != 200:
                self.send_error(self.server.api_status)
                return
            data = json.dumps({"tag_name": self.server.tag, "assets": self.server.published}).encode()
        elif self.path in self.server.assets:
            data = self.server.assets[self.path]
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def check(condition, message):
    if not condition:
        raise AssertionError(message)
    print(f"ok  {message}")


def check_self_update_tls(base, url, server, run, target, old, source, sums):
    # Route the normal GitHub URLs to the loopback mirror. Only the selected
    # release transfer fails; the real curl must fetch the API responses.
    client = base / "curl"
    client.write_text(r'''#!/usr/bin/env bash
set -euo pipefail
args=("$@")
url="${args[-1]}"
case "$url" in
    https://api.github.com/repos/test/project/*)
        if [[ "$url" == */contents/* && "$*" != *'Accept: application/vnd.github.raw+json'* ]]; then exit 2; fi
        args[-1]="$MIRROR/api/${url#https://api.github.com/repos/test/project/}" ;;
    https://github.com/test/project/*)
        if [[ "${url##*/}" == "$FAIL_ASSET" ]]; then exit "${FAIL_CODE:-35}"; fi
        args[-1]="$MIRROR/${url#https://github.com/test/project/}" ;;
    *) exit 2 ;;
esac
exec "$REAL_CURL" "${args[@]}"
''')
    client.chmod(0o755)
    github = {"PATH": f"{base}:{os.environ['PATH']}", "REAL_CURL": shutil.which("curl"), "MIRROR": url,
              "GETWAD_REPO": "test/project", "GETWAD_API": "", "GETWAD_DOWNLOAD_BASE": ""}
    contents = f"/api/contents/src/{MANAGER.name}?ref={server.tag}"
    backup = target.with_name(target.name + ".0.0.1")
    target.write_bytes(old)
    backup.unlink(missing_ok=True)
    server.assets[contents] = source
    run("update-self", [API], "invalid GitHub SHA256 digest", FAIL_ASSET="SHA256SUMS", **github)
    check(target.read_bytes() == old and not backup.exists(), "a missing API digest stops self-update")

    server.published = [{"name": MANAGER.name, "digest": "sha256:" + hashlib.sha256(source).hexdigest()}]
    run("update-self", [API], "Could not fetch", FAIL_ASSET="SHA256SUMS", FAIL_CODE="60", **github)
    check(target.read_bytes() == old and not backup.exists(), "certificate errors stop self-update even with a valid API digest")
    server.assets[contents] = source + b"\n# damaged\n"
    run("update-self", [API, contents], "SHA256 mismatch", FAIL_ASSET="SHA256SUMS", **github)
    check(target.read_bytes() == old and not backup.exists(), "tagged source must match the published manager digest")
    server.assets[contents] = source
    log = run("update-self", [API, contents], FAIL_ASSET="SHA256SUMS", **github)
    check(log.count("curl exit 35") == 2 and target.read_bytes() == source and backup.read_bytes() == old,
          "after three failed TLS handshakes the API supplies the digest and tagged manager")

    target.write_bytes(old)
    backup.unlink()
    server.published = []
    server.assets[contents] = source + b"\n# damaged\n"
    run("update-self", [API, sums, contents], "SHA256 mismatch", FAIL_ASSET=MANAGER.name, **github)
    check(target.read_bytes() == old and not backup.exists(), "a downloaded manifest rejects damaged API content")
    server.assets[contents] = source
    run("update-self", [API, sums, contents], FAIL_ASSET=MANAGER.name, **github)
    check(target.read_bytes() == source and backup.read_bytes() == old,
          "a TLS failure on the manager alone uses the downloaded manifest and tagged source")


def main(binary):
    source = MANAGER.read_bytes()
    version = re.search(rb'^MANAGER_VERSION="([0-9.]+)"$', source, re.M)[1].decode()
    tag = "v" + version
    prefix = f"/releases/download/{tag}/"
    sums = prefix + "SHA256SUMS"
    manager = prefix + MANAGER.name
    with tempfile.TemporaryDirectory(prefix="zserv-update-test-") as temp, ThreadingHTTPServer(("127.0.0.1", 0), Mirror) as server:
        base = Path(temp)
        release = base / "release"
        subprocess.run(["bash", ROOT / "scripts/package-release.sh", tag, binary, release], check=True)
        server.requests = []
        server.api_status = 200
        server.tag = tag
        server.published = []
        server.assets = {prefix + f.name: f.read_bytes() for f in release.iterdir() if f.suffix != ".gz"}
        original_sums = server.assets[sums]
        url = f"http://127.0.0.1:{server.server_port}"
        target = base / "userbin" / MANAGER.name
        target.parent.mkdir()
        bindir = base / "data/bin"
        env = {**os.environ, "HOME": temp, "TMPDIR": temp, "USERBIN": str(target.parent),
               "INSTALL_DIR": str(base / "data"), "GETWAD_API": url + "/api/releases",
               "GETWAD_DOWNLOAD_BASE": url + "/releases/download", "LATEST_BASE": url + "/releases/latest/download",
               "ZSERV_DOWNLOADS_URL": url + "/upstream", "no_proxy": "127.0.0.1"}

        def run(action, requests, failure="", **settings):
            server.requests.clear()
            result = subprocess.run([MANAGER, action], cwd=base, env={**env, **settings},
                                    capture_output=True, text=True, timeout=20)
            if server.requests != requests or result.returncode != int(bool(failure)) or failure not in result.stderr:
                raise AssertionError((action, result.returncode, result.stderr, server.requests, requests))
            if list(base.glob("zserv-release.*")) or list(base.rglob("*.new.*")):
                raise AssertionError("release staging files left behind")
            return result.stderr

        def offer(name, data):
            server.assets[prefix + name] = data
            digest = hashlib.sha256(data).hexdigest().encode()
            server.assets[sums] = re.sub(rb"^[a-f0-9]{64}  " + re.escape(name.encode()) + rb"$",
                                         digest + b"  " + name.encode(), server.assets[sums], flags=re.M)

        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            old = source.replace(f'MANAGER_VERSION="{version}"'.encode(), b'MANAGER_VERSION="0.0.1"', 1)
            target.write_bytes(old)
            target.chmod(0o755)
            backup = target.with_name(target.name + ".0.0.1")
            for bad_sums in (b"", b"bad checksum\n", original_sums.split(b"\n", 1)[1], b"a" * 64 + b"  ../invalid\n"):
                server.assets[sums] = bad_sums
                run("update-self", [API, sums], "SHA256SUMS")
            server.assets[sums] = original_sums * 2
            run("update-self", [API, sums], "Duplicate checksum")
            check(target.read_bytes() == old and not backup.exists(), "invalid, missing and duplicate digests fail before download")
            server.assets[sums] = original_sums.replace(f"zserv-hosting-{tag}.tar.gz".encode(), b"zserv-hosting-v0.0.1.tar.gz")
            run("update-self", [API, sums], "does not belong")
            check(target.read_bytes() == old, "a manifest for a different tag is rejected")
            server.assets[sums] = original_sums
            server.assets[manager] = b"damaged"
            run("update-self", [API, sums, manager], "SHA256 mismatch")
            offer(MANAGER.name, old + b"\n# inconsistent release\n")
            run("update-self", [API, sums, manager], "does not match")
            offer(MANAGER.name, source + b"\nif then\n")
            run("update-self", [API, sums, manager], "Invalid manager script")
            check(target.read_bytes() == old and not backup.exists(), "bad hash, version or syntax preserves the installed manager")
            offer(MANAGER.name, source)
            run("update-self", [API, sums, manager])
            check(target.read_bytes() == source and backup.read_bytes() == old, "upgrade uses the resolved tag and backs up the old script")
            stamp = target.stat().st_mtime_ns
            run("update-self", [API, sums])
            check(target.stat().st_mtime_ns == stamp, "matching manager is neither downloaded nor replaced")
            target.write_bytes(source + b"\n# changed\n")
            run("update-self", [API, sums, manager])
            same_version_backup = target.with_name(target.name + "." + version)
            check(target.read_bytes() == source and same_version_backup.read_bytes() == source + b"\n# changed\n",
                  "same-version manager with a different digest is backed up and repaired")
            target.chmod(0o644)
            run("update-self", [API, sums])
            check(os.access(target, os.X_OK), "matching manager with a missing executable bit needs no download")
            server.tag = "v0.0.1"
            run("update-self", [API])
            check(target.read_bytes() == source, "an older latest tag cannot downgrade the manager")
            server.tag = tag

            wad = bindir / "getwad"
            ini = bindir / "getwad.ini"
            version_file = bindir / "getwad.version"
            run("update-getwad", [API, sums, prefix + "getwad.version", prefix + "getwad", prefix + "getwad.ini"])
            check(all(p.read_bytes() == server.assets[prefix + p.name] for p in (wad, ini, version_file)),
                  "GetWAD files come from one tag")
            mtimes = [p.stat().st_mtime_ns for p in (wad, ini, version_file)]
            run("update-getwad", [API, sums])
            check(mtimes == [p.stat().st_mtime_ns for p in (wad, ini, version_file)], "matching GetWAD set is untouched")
            wad.write_bytes(b"corrupt")
            run("update-getwad", [API, sums, prefix + "getwad"])
            check(wad.read_bytes() == binary.read_bytes() and os.access(wad, os.X_OK), "only the damaged binary is fetched")
            version_file.unlink()
            run("update-getwad", [API, sums, prefix + "getwad.version"])
            check(version_file.read_bytes() == server.assets[prefix + "getwad.version"], "only the missing version file is fetched")
            offer("getwad.ini", ini.read_bytes() + b"\n; new stock settings\n")
            run("update-getwad", [API, sums, prefix + "getwad.ini"])
            check(ini.read_bytes() == server.assets[prefix + "getwad.ini"], "a changed stock search list updates independently")
            ini.write_bytes(b"; local\n")
            run("update-getwad", [API, sums])
            check(ini.read_bytes() == b"; local\n", "customized search list is preserved")
            external_ini = base / "operator.ini"
            ini.rename(external_ini)
            ini.symlink_to(external_ini)
            run("update-getwad", [API, sums])
            check(ini.is_symlink() and external_ini.read_bytes() == b"; local\n", "operator-managed INI links are preserved")
            ini.unlink()
            external_ini.rename(ini)
            (bindir / ".getwad.ini.sha256").unlink()
            run("update-getwad", [API, sums])
            check(ini.read_bytes() == b"; local\n", "a customized search list without a recorded baseline is preserved")
            stock_version = version_file.read_bytes()
            version_file.write_bytes(b"999.0.0\n")
            run("update-getwad", [API, sums, prefix + "getwad.version"])
            check(version_file.read_bytes() == b"999.0.0\n", "a newer GetWAD stays installed")
            version_file.write_bytes(stock_version)
            ini.unlink()
            server.api_status = 403
            server.assets[FALLBACK] = server.assets[sums]
            run("update-getwad", [API, FALLBACK, prefix + "getwad.ini"])
            check(ini.is_file(), "API quota fallback reuses the manifest and pins the asset URL")
            server.assets[FALLBACK] = b"bad fallback\n"
            run("update-self", [API, FALLBACK], "Could not determine the latest release")
            check(target.read_bytes() == source, "an ambiguous or missing fallback tag stops the update")
            server.api_status = 200

            target.write_bytes(old)
            wad.write_bytes(b"previous binary")
            server.assets[prefix + "getwad"] = b"invalid binary"
            run("update", [API, sums, manager, prefix + "getwad"], "SHA256 mismatch")
            check(target.read_bytes() == old and wad.read_bytes() == b"previous binary",
                  "combined update verifies the whole selection before replacement")
            server.assets[prefix + "getwad"] = binary.read_bytes()
            # Stop at the independent upstream engine check; the mirror serves no ZDaemon files.
            run("update", [API, sums, manager, prefix + "getwad", "/upstream"], "ZDaemon downloads page")
            check(target.read_bytes() == source and wad.read_bytes() == binary.read_bytes(),
                  "combined update resolves one tag and one manifest before the separate engine check")
            check_self_update_tls(base, url, server, run, target, old, source, sums)
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: release_update_test.py <freshly-built-static-getwad>")
    main(Path(sys.argv[1]).resolve())