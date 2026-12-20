#!/usr/bin/env python3
"""Download recovery checks. Run in the Debian sandbox with a freshly built GetWAD."""

import io
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
MANAGER = ROOT / "src" / "zserv_manager.sh"


def wad(payload):
    return (struct.pack("<4sII", b"PWAD", 1, 12 + len(payload)) + payload
            + struct.pack("<II8s", 12, len(payload), b"DATA"))


def archive(**members):
    stream = io.BytesIO()
    with zipfile.ZipFile(stream, "w", zipfile.ZIP_STORED) as out:
        for name, data in members.items():
            out.writestr(name, data)
    return stream.getvalue()


DATA = wad(b"Download regression fixture" * 1024)
ZIP = archive(**{"sample.wad": DATA})
BAD_CRC = ZIP.replace(b"Download regression fixture", b"download regression fixture", 1)
FREE = archive(**{"freedoom-0.12.1/freedoom2.wad": DATA})
BLASPHEMER = archive(**{"blasphem.wad": DATA})
CLEAN = (".zserv-wad-download", ".getwad-download")


class Mirror(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.server.requests.append(self.path)
        data, mode = self.server.routes.get(self.path, (b"", "missing"))
        if mode == "missing":
            self.send_error(404)
            return
        if mode == "short-once":
            self.server.routes[self.path] = (data, "ok")
            data, mode = data[:4096], "short"
        if mode == "silent":
            self.server.release.wait(45)
            return
        if mode == "stall":
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data[:4096])
            self.wfile.flush()
            self.server.release.wait(45)
            return
        self.send_response(200)
        if mode != "close-delimited":
            size = len(data) + (100 if mode == "short" else 0)
            self.send_header("Content-Length", str(size))
        self.end_headers()
        if mode == "hold":
            self.wfile.write(data[:4096])
            self.wfile.flush()
            self.server.sending.set()
            self.server.release.wait(15)
            return
        self.wfile.write(data)


def check(condition, message, result=None):
    if not condition:
        if result is not None:
            print(result.stdout, result.stderr, file=sys.stderr)
        raise AssertionError(message)
    print(f"ok  {message}", flush=True)


def main(binary):
    with tempfile.TemporaryDirectory(prefix="wad-test-") as temp, ThreadingHTTPServer(("127.0.0.1", 0), Mirror) as mirror:
        base = Path(temp)
        dest = base / "wads"
        dest.mkdir()
        getwad = base / "getwad"
        shutil.copy2(binary, getwad)
        url = f"http://127.0.0.1:{mirror.server_port}"
        (base / "getwad.ini").write_text(f"[Options]\nuse_google=0\nenable_ftp=0\nrefresh_master=0\n"
                                      f"nmaster=1\nmaster000={url}/index.html\n")
        cfg = base / "cfg" / "test"
        cfg.mkdir(parents=True)
        (cfg / "test.cfg").write_text("")
        env = {**os.environ, "INSTALL_DIR": str(base), "WADDIR": str(dest), "GETWAD_BIN": str(getwad),
               "FREEDOOM_URL": f"{url}/free.zip", "FREEDOOM_VERSION": "0.12.1",
               "BLASPHEMER_URL": f"{url}/blasphem.zip", "no_proxy": "127.0.0.1"}
        fetch = [MANAGER, "getwads", "test"]
        direct = [getwad, "-d", dest, "sample.wad"]
        mirror.routes = {}
        mirror.requests = []
        mirror.sending = threading.Event()
        mirror.release = threading.Event()
        thread = threading.Thread(target=mirror.serve_forever, daemon=True)
        thread.start()

        def contents(name):
            return (dest / name).read_bytes() if (dest / name).is_file() else None

        def run(command, rc, msg, timeout=15):
            result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=timeout)
            check(result.returncode == rc, msg, result)
            check(not any((dest / name).exists() for name in CLEAN), "no staging remains after exit")
            return result

        def select(wads, optional=""):
            (cfg / "test.rsp").write_text(wads + "\n")
            (cfg / "test.cfg").write_text(f'optional_wads "{optional}"\n')

        def link(name, data, mode="ok"):
            mirror.routes["/index.html"] = (f'<a href="{url}/{name}">{name}</a>'.encode(), "ok")
            mirror.routes[f"/{name}"] = (data, mode)

        def sources(*pages):
            entries = "".join(f"master{i:03d}={url}{page}\n" for i, page in enumerate(pages))
            (base / "getwad.ini").write_text("[Options]\nuse_google=0\nenable_ftp=0\nrefresh_master=0\n"
                                            f"nmaster={len(pages)}\n{entries}")

        def source(page, name, data, mode="ok"):
            path = f"/{page}/{name}"
            mirror.routes[f"/{page}/index.html"] = (f'<a href="{url}{path}">{name}</a>'.encode(), "ok")
            mirror.routes[path] = (data, mode)
            return path

        def verify_failover():
            name = "failover.wad"
            command = [getwad, "-d", dest, name]
            pages = ["/first/index.html", "/second/index.html", "/last/index.html"]
            sources(*pages)
            first = source("first", name, DATA[:-16], "short")
            second = source("second", "failover.zip", archive(**{name: DATA[:-16]}))
            last = source("last", name, DATA)
            mirror.requests.clear()
            select(f"-file {name}")
            result = run(fetch, 0, "manager's GetWAD moves from interrupted and invalid sources to the last one")
            check(mirror.requests == [pages[0], first, pages[1], second, pages[2], last],
                  "sources are visited in order until the verified download")
            check(contents(name) == DATA and "continuing search." in result.stderr,
                  "valid bytes are installed and rejected sources are logged")

            (dest / name).unlink()
            source("last", name, DATA[:-16], "close-delimited")
            mirror.requests.clear()
            result = run(command, 2, "GetWAD returns not found when every source fails")
            check(mirror.requests == [pages[0], first, pages[1], second, pages[2], last],
                  "no mirror is skipped on failure")
            check(contents(name) is None and f"NOT FOUND {name}" in result.stdout,
                  "failed mirrors do not publish partial bytes or report success")

            good = "good.wad"
            broken = "broken.wad"
            zip_name = "broken.zip"
            multi_zip = archive(**{good: DATA, broken: DATA[:-16]})
            multi = source("first", zip_name, multi_zip)
            recovery = source("second", broken, DATA)
            sources(*pages[:2])
            mirror.requests.clear()
            run([getwad, "-d", dest, broken, good], 0,
                "an archive with one good member does not end the search for its bad member")
            check(mirror.requests == [pages[0], multi, pages[1], recovery],
                  "the installed ZIP member is not fetched again")
            check(contents(good) == DATA and contents(broken) == DATA, "both verified members remain installed")

            name = "same-source.wad"
            first = f"/first/{name}"
            second = "/first/same-source.zip"
            mirror.routes[pages[0]] = (
                f'<a href="{url}{first}">WAD</a><a href="{url}{second}">ZIP</a>'.encode(), "ok")
            mirror.routes[first] = (DATA[:-16], "short")
            mirror.routes[second] = (archive(**{name: DATA}), "ok")
            mirror.requests.clear()
            run([getwad, "-d", dest, name], 0, "GetWAD tries the next matching link on the same source")
            check(mirror.requests == [pages[0], first, second] and contents(name) == DATA,
                  "verified installation stops further source requests")

            name = "search-fallback.wad"
            sources("/first/index.html", "/search/%s")
            first = source("first", name, DATA[:-16], "short")
            mirror.routes["/search/search-fallback.zip"] = (b"", "missing")
            mirror.routes[f"/search/{name}"] = (DATA, "ok")
            mirror.requests.clear()
            run([getwad, "-d", dest, name], 0, "GetWAD advances from a failed listing to a search source")
            check(mirror.requests == [pages[0], first, "/search/search-fallback.zip", f"/search/{name}"],
                  "both search templates and directory sources are tried")
            # An extra search listed before a master directory still comes
            # second. A duplicate master URL should be visited only once.
            (base / "getwad.ini").write_text(
                "[Options]\nuse_google=0\nenable_ftp=0\nrefresh_master=0\n"
                f"nextra=1\nextra000={url}/query/%s\nnmaster=2\n"
                f"master000={url}/listing\nmaster001={url}/listing\n")
            mirror.routes["/listing"] = (b"empty listing", "ok")
            for name, extensions in (("unknown", ["zip", "wad", "pk3", "pk7"]),
                                     ("unknown.zip", ["zip"]), ("unknown.deh", ["zip", "deh"])):
                mirror.requests.clear()
                run([getwad, "-d", dest, name], 2, f"no false match for {name}")
                check(mirror.requests == ["/listing"] + [f"/query/unknown.{ext}" for ext in extensions],
                      f"source and target preference for {name}")
            sources("/index.html")

        def verify_timeout():
            pages = ["/unresponsive/index.html", "/healthy/index.html"]
            sources(*pages)
            for mode in ("silent", "stall"):
                name = f"timeout-{mode}.wad"
                healthy = source("healthy", name, DATA)
                unavailable = source("unresponsive", name, DATA, mode)
                mirror.release = threading.Event()
                mirror.requests.clear()
                try:
                    result = run([getwad, "-d", dest, name], 0,
                                 f"GetWAD abandons a source with no progress ({mode})", timeout=40)
                    check(mirror.requests == [pages[0], unavailable, pages[1], healthy],
                          "timeout advances to the next source")
                    check(contents(name) == DATA and "ERROR: Timeout" in result.stdout,
                          "timeout is reported and the fallback file is installed")
                finally:
                    mirror.release.set()

        def interrupt(command, signum, stage, name):
            mirror.sending.clear()
            mirror.release.clear()
            child = subprocess.Popen(command, env=env, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL, start_new_session=True)
            try:
                check(mirror.sending.wait(8), "transfer started before interruption")
                check((dest / stage).is_dir() and contents(name) is None,
                      "in-progress transfer is not visible as a WAD")
                if stage == ".zserv-wad-download":
                    result = subprocess.run([MANAGER, "daemon", "stop"], env=env,
                                            capture_output=True, text=True, timeout=8)
                    check(result.returncode == 0 and (dest / stage).is_dir(),
                          "cleanup cannot remove staging while a transfer holds its lock", result)
                os.killpg(child.pid, signum)
                child.wait(timeout=8)
            finally:
                mirror.release.set()
                if child.poll() is None:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait(timeout=8)
            check(contents(name) is None, "interruption never publishes a partial WAD")
            check((dest / stage).exists() == (signum == signal.SIGKILL), "expected staging after signal")

        try:
            for mode in ("short", "close-delimited"):
                link("sample.wad", DATA[:-16], mode)
                run(direct, 2, f"GetWAD rejects an incomplete raw transfer ({mode})")
                check(contents("sample.wad") is None, "no bad raw WAD installed")
            link("sample.zip", BAD_CRC)
            run(direct, 2, "GetWAD rejects a ZIP member with the wrong CRC")
            link("sample.zip", archive(**{"sample.wad": DATA[:-16]}))
            run(direct, 2, "GetWAD rejects an incomplete WAD even with a correct ZIP CRC")
            check(contents("sample.wad") is None, "no bad ZIP member installed")

            for signum in (signal.SIGTERM, signal.SIGKILL):
                link("sample.wad", DATA, "hold")
                interrupt(direct, signum, ".getwad-download", "sample.wad")
                link("sample.wad", DATA[:-16], "short")
                run(direct, 2, "GetWAD recovers abandoned staging on the next invocation")

            link("sample.wad", DATA, "hold")
            interrupt(direct, signal.SIGKILL, ".getwad-download", "sample.wad")
            run([MANAGER, "daemon", "stop"], 0, "manager also clears abandoned standalone GetWAD staging")

            select("-iwad freedoom2.wad")
            mirror.requests.clear()
            mirror.routes["/free.zip"] = (FREE[:-8], "short")
            run(fetch, 1, "manager rejects a short FreeDoom archive")
            check(mirror.requests == ["/free.zip"] * 3, "interrupted archive downloads stop after three attempts")
            check(contents("freedoom2.wad") is None, "no partial FreeDoom installed")
            mirror.requests.clear()
            mirror.routes["/free.zip"] = (archive(**{"freedoom-0.12.1/freedoom2.wad": DATA[:-16]}), "ok")
            run(fetch, 1, "manager rejects an invalid FreeDoom member")
            check(mirror.requests == ["/free.zip"], "invalid archive contents do not trigger transport retries")
            for signum in (signal.SIGTERM, signal.SIGKILL):
                mirror.routes["/free.zip"] = (FREE, "hold")
                interrupt(fetch, signum, ".zserv-wad-download", "freedoom2.wad")
                if signum == signal.SIGKILL:
                    run([MANAGER, "daemon", "stop"], 0, "daemon stop cleans abandoned WAD staging")

            # Test a recovery without an explicit stop between the two runs.
            interrupt(fetch, signal.SIGKILL, ".zserv-wad-download", "freedoom2.wad")
            mirror.requests.clear()
            mirror.routes["/free.zip"] = (FREE, "short-once")
            link("sample.zip", ZIP)
            select("-iwad freedoom2.wad", "sample.wad")
            run(fetch, 0, "manager recovers after KILL and fetches IWAD and optional WAD")
            check(mirror.requests.count("/free.zip") == 2, "FreeDoom recovers from an interrupted transfer in one command")
            check(contents("freedoom2.wad") == DATA and contents("sample.wad") == DATA,
                  "only complete files appear in the final directory")
            check(not (dest / "freedoom2.wad.partial").exists(), "no legacy partial file was published")

            select("-iwad doom2.wad", "sample.wad")
            run(fetch, 0, "manager creates the Doom alias from the verified FreeDoom file")
            check(os.path.samefile(dest / "doom2.wad", dest / "freedoom2.wad"), "both names share the verified WAD")
            # Use a synthetic version for the local replacement fixture.
            env["FREEDOOM_VERSION"] = "test-upgrade"
            mirror.routes["/free.zip"] = (FREE[:-8], "short")
            run(fetch, 1, "failed update reports an incomplete new version")
            check(contents("doom2.wad") == DATA and contents("freedoom2.wad") == DATA,
                  "failed update preserves both previously installed names")
            data2 = wad(b"Second download regression fixture" * 1024)
            mirror.routes["/free.zip"] = (archive(**{"freedoom-test-upgrade/freedoom2.wad": data2}), "ok")
            with (dest / "doom2.wad").open("rb") as old:
                run(fetch, 0, "manager atomically replaces a verified FreeDoom upgrade")
                check(old.read() == DATA, "open readers can finish using the previous version")
            check(contents("doom2.wad") == data2 and os.path.samefile(dest / "doom2.wad", dest / "freedoom2.wad"),
                  "Doom alias was refreshed after the upgrade")

            link("sample.zip", BAD_CRC)
            run(direct, 2, "failed direct GetWAD download preserves a valid existing WAD")
            check(contents("sample.wad") == DATA, "previous verified WAD is unchanged")

            with (dest / "sample.wad").open("r+b") as item:
                item.truncate(len(DATA) - 16)
            link("sample.wad", DATA)
            run(fetch, 0, "manager replaces a requested WAD found incomplete on disk")
            check(contents("sample.wad") == DATA, "damaged file was recovered via GetWAD")

            select("-iwad freedoom2.wad\n-file extra.wad", "sample.wad")
            link("extra.wad", DATA, "hold")
            interrupt(fetch, signal.SIGKILL, ".zserv-wad-download", "extra.wad")
            link("extra.wad", DATA)
            run(fetch, 0, "manager recovers after GetWAD was killed during a transfer")
            check(contents("extra.wad") == DATA, "GetWAD recovery publishes only the complete PWAD")

            select("-iwad blasphem.wad")
            mirror.routes["/blasphem.zip"] = (BLASPHEMER[:-8], "short")
            run(fetch, 1, "manager rejects a short Blasphemer archive")
            check(contents("blasphem.wad") is None, "no partial Blasphemer installed")
            mirror.requests.clear()
            mirror.routes["/blasphem.zip"] = (BLASPHEMER, "short-once")
            run(fetch, 0, "manager retries and installs Blasphemer")
            check(mirror.requests == ["/blasphem.zip"] * 2, "Blasphemer retries only the interrupted archive")
            check(contents("blasphem.wad") == DATA, "Blasphemer uses the direct archive path")
            env["BLASPHEMER_VERSION"] = "test-upgrade"
            mirror.routes["/blasphem.zip"] = (archive(**{"blasphem.wad": data2}), "ok")
            run(fetch, 0, "Blasphemer uses the same managed IWAD upgrade path as FreeDoom")
            check(contents("blasphem.wad") == data2 and contents(".blasphem.wad.version") == b"test-upgrade\n",
                  "the installed Blasphemer member and its version agree")
            (dest / ".blasphem.wad.version").unlink()
            env["BLASPHEMER_VERSION"] = "another-version"
            mirror.requests.clear()
            run(fetch, 0, "a valid unstamped IWAD is operator-managed")
            check(not mirror.requests and contents("blasphem.wad") == data2, "no download replaces an unstamped IWAD")
            select('-iwad doom.wad -file freedoom1.wad freedm.wad', 'doom1.wad freedm.wad')
            mirror.routes["/free.zip"] = (archive(**{"freedoom-test-upgrade/freedoom1.wad": DATA,
                                                      "freedoom-test-upgrade/freedm.wad": data2}), "ok")
            run(fetch, 0, "one archive covers aliases and direct FreeDoom names")
            check(mirror.requests == ["/free.zip"] and contents("freedm.wad") == data2
                  and all(os.path.samefile(dest / name, dest / "freedoom1.wad") for name in ("doom.wad", "doom1.wad")),
                  "Doom aliases and FreeDM share a transfer but keep separate contents")
            mirror.requests.clear()
            (cfg / "test.rsp").write_text('-iwadfreedoom2.wad -file "a.wad" dir/b.wad -port 10777 # skip.wad\n'
                                          '-filec.wad // ignored.wad')
            (cfg / "test.cfg").write_text('set optional_wads "b.wad d.wad" // skip.wad\noptional_wads "d.wad"')
            names = ["a.wad", "b.wad", "c.wad", "d.wad"]
            mirror.routes["/index.html"] = ("".join(f'<a href="./{name}">link</a>' for name in names).encode(), "ok")
            for name in names:
                mirror.routes["/" + name] = (DATA, "ok")
            run(fetch, 0, "mixed RSP flags, comments and optional names resolve to files only")
            check([p for p in mirror.requests if p.endswith(".wad")] == ["/" + n for n in names],
                  "WADs from the RSP and config use first occurrence order without duplicates")
            status = run([MANAGER, "status"], 0, "read a port following -file on the same line")
            check("test  10777" in status.stderr, "port and WAD readers agree on mixed switches")
            verify_failover()
            verify_timeout()
        finally:
            mirror.release.set()
            mirror.shutdown()
            thread.join()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: wad_download_test.py <freshly-built-getwad>")
    main(Path(sys.argv[1]))