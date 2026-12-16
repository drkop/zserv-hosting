#!/usr/bin/env python3
"""Checks for the public slot page. Run inside the Debian sandbox."""

import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

TMP = tempfile.mkdtemp(prefix="zserv-web-")
os.environ["INSTALL_DIR"] = TMP
os.environ["WEB_CFG"] = os.path.join(TMP, "web-cfg")
os.environ["WEB_RUN"] = os.path.join(TMP, "run", "web")
os.environ["WADDIR"] = os.path.join(TMP, "wads")
os.environ["ZSERV_BIN"] = os.path.join(TMP, "bin", "zserv")
os.environ["WEB_PORT"] = "18092"
os.environ["WEB_IDLE_SECONDS"] = "3600"
os.environ["SESSION_TYPE"] = "tmux"

import zserv_web as web  # noqa: E402

web.INSTALL_DIR = TMP
web.WEB_CFG = os.environ["WEB_CFG"]
web.WEB_RUN = os.environ["WEB_RUN"]
web.WADDIR = os.environ["WADDIR"]
web.ZSERV_BIN = os.environ["ZSERV_BIN"]
web.PORT = 18092
web.IDLE_SECONDS = 3600

FAILS = []


def check(name, cond):
    print(("ok  " if cond else "FAIL ") + name)
    if not cond:
        FAILS.append(name)


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)


def setup():
    shutil.copytree(ROOT / "templates" / "web", web.WEB_CFG, dirs_exist_ok=True)
    write(os.path.join(web.WEB_CFG, "slots", "slot1"),
          'name = slot1\nport = 11666\nhostname = "Slot One"\n')
    write(os.path.join(TMP, "cfg", "pain", "pain.cfg"), 'hostname "pain"\n')
    write(os.path.join(TMP, "cfg", "pain", "pain.rsp"), "-port 10872\n")


def form_for(**extra):
    base = {
        "iwad": ["freedoom2.wad"],
        "pwad": ["sample.wad"],
        "addmap": ["map01"],
        "skill": ["4"],
        "maxclients": ["8"],
        "maxplayers": ["4"],
    }
    base.update(extra)
    return base


def test_slots_ignore_cfg():
    names = [slot["name"] for slot in web.list_slots()]
    check("only admin slots", names == ["slot1"])
    check("pain is not a slot", web.slot_by_name("pain") is None)
    check("path is not a slot", web.slot_by_name("../cfg/pain") is None)


def test_assemble_rejects():
    slot = web.slot_by_name("slot1")
    directory, errors = web.assemble(slot, form_for(**{
        "rcon_password": ["secret"],
        "hostname": ["Hijack"],
        "port": ["1"],
        "email": ["a@b.c"],
    }))
    check("assemble wrote", directory is not None and not errors)
    cfg = open(os.path.join(directory, "slot1.cfg"), encoding="utf-8").read()
    rsp = open(os.path.join(directory, "slot1.rsp"), encoding="utf-8").read()
    check("rcon not written", "rcon_password" not in cfg and "secret" not in cfg)
    check("hostname from slot file", 'hostname "Slot One"' in cfg)
    check("request hostname ignored", "Hijack" not in cfg)
    check("port from slot file", "-port 11666" in rsp)
    check("request port ignored", "-port 1\n" not in rsp and "-port 1 " not in rsp)
    check("no waddir flag", "-waddir" not in rsp)
    check("skill applied", "skill 4" in cfg)
    check("pwad kept", "-file sample.wad" in rsp)
    check("cfg tree untouched", not os.path.exists(os.path.join(TMP, "cfg", "slot1")))
    bad, bad_errors = web.assemble(slot, {"iwad": ["../bin/zserv"], "iwad_custom": ["../bin/zserv"]})
    check("path wad rejected", bad is None and "iwad" in bad_errors)
    newline, nl_errors = web.assemble(slot, form_for(**{"motd": ["hello\nrcon_password secret"]}))
    check("invalid settings leave existing cfg untouched", newline is None and "motd" in nl_errors
          and Path(directory, "slot1.cfg").read_text() == cfg)


def test_captcha():
    slot = web.slot_by_name("slot1")
    token, _left, _right = web.issue_captcha("slot1")
    ok, why = web.do_start(slot, form_for(**{"captcha_token": [token], "captcha_answer": ["0"]}))
    check("wrong captcha refused", (not ok) and why == "captcha")
    token2, a2, b2 = web.issue_captcha("slot1")
    web.captcha_ok("other", token2, str(a2 + b2))
    ok3, why3 = web.do_start(slot, form_for(**{
        "captcha_token": [token2], "captcha_answer": [str(a2 + b2)],
    }))
    check("other slot token refused", (not ok3) and why3 == "captcha")
    fresh, a, b = web.issue_captcha("slot1")
    ok4, why4 = web.do_start(slot, form_for(**{
        "captcha_token": [fresh], "captcha_answer": [str(a + b)],
    }))
    check("fresh captcha accepted", ok4 and why4 == "accepted")
    limit = time.monotonic() + 5
    while "slot1" in web.STARTING and time.monotonic() < limit:
        time.sleep(0.05)
    note = web.read_note("slot1")
    check("no session without zserv", note == "zserv binary missing")
    check("no tmux session", not web.session_running("slot1"))
    ok5, why5 = web.do_start(slot, form_for(**{
        "captcha_token": [fresh], "captcha_answer": [str(a + b)],
    }))
    check("captcha is single use", (not ok5) and why5 == "captcha")


def test_captcha_storage():
    with patch.object(web, "CAPTCHAS", {}), patch.object(web, "MAX_CAPTCHAS", 2):
        with patch.object(web.time, "time", return_value=1000):
            old, a, b = web.issue_captcha("slot1")
            web.issue_captcha("slot1")
            latest, c, d = web.issue_captcha("slot1")
            check("captcha storage stays within its limit", len(web.CAPTCHAS) == 2)
            check("evicted captcha is no longer valid", not web.captcha_ok("slot1", old, a + b))
        with patch.object(web.time, "time", return_value=1000 + web.CAPTCHA_TTL + 1):
            check("expired captcha is no longer valid", not web.captcha_ok("slot1", latest, c + d))
            web.issue_captcha("slot1")
            check("issuing a captcha removes expired entries", len(web.CAPTCHAS) == 1)


def test_console_filter():
    sample = [
        "player doomguy entered",
        "rcon_password secret",
        "client 203.0.113.10:11666 joined",
        "see /home/doctor/zserv-hosting/wads/secret.wad",
        "email admin@example.com",
        "banlist http://example.com/bans.txt",
        "map01 frag 3",
        "fe80::1 connected",
    ]
    kept = [web.redact_line(line) for line in sample]
    kept = [line for line in kept if line]
    text = "\n".join(kept)
    check("rcon line dropped", "secret" not in text and "rcon" not in text)
    check("home path dropped", "/home" not in text)
    check("url dropped", "http" not in text and "example.com" not in text)
    check("ipv4 hidden", "203.0.113.10" not in text and "x:11666" in text)
    check("ipv6 hidden", "fe80" not in text)
    check("port stays", "11666" in text)
    check("nick stays", "doomguy" in text)
    lines = [web.redact_line("line %d" % i) for i in range(30)]
    check("twenty line cap", len(lines[-20:]) == 20)
    check("console of unknown slot empty", web.console_text("pain") == "")
    check("console path rejected", web.console_text("../cfg/pain") == "")


def test_idle():
    web.IDLE_SINCE.clear()
    stopped = web.idle_pass('{"servers":[]}', now=1000)
    check("offline snapshot stops nothing", stopped == [])
    humans = web.human_players(json.dumps({"servers": [{
        "port": 11666, "online": True,
        "players": [
            {"name": "a", "bot": False, "spectator": False},
            {"name": "bot", "bot": True, "spectator": False},
            {"name": "spec", "bot": False, "spectator": True},
        ],
    }]}), 11666)
    check("only live humans count", humans == 1)
    check("missing port is not empty", web.human_players('{"servers":[]}', 11666) is None)
    check("offline server is not empty", web.human_players(
        '{"servers":[{"port":11666,"online":false,"players":[]}]}', 11666) is None)

    stopped_names = []
    real_running = web.session_running
    real_stop = web.do_stop
    web.session_running = lambda name: name == "slot1"
    web.do_stop = lambda s: stopped_names.append(s["name"]) or True
    try:
        empty = json.dumps({"servers": [{"port": 11666, "online": True, "players": [
            {"name": "bot", "bot": True, "spectator": False},
        ]}]})
        none = '{"servers":[]}'
        human = json.dumps({"servers": [{"port": 11666, "online": True, "players": [
            {"name": "a", "bot": False, "spectator": False},
        ]}]})
        web.IDLE_SINCE.clear()
        check("first empty look stops nothing", web.idle_pass(empty, now=1000) == [])
        check("hour not yet", web.idle_pass(empty, now=1000 + 3599) == [])
        check("no snapshot does not stop", web.idle_pass(none, now=1000 + 99999) == [])
        check("a human resets", web.idle_pass(human, now=1000 + 10) == [])
        check("clock restarted", web.idle_pass(empty, now=5000) == [])
        check("hour of nobody stops the slot", web.idle_pass(empty, now=5000 + 3600) == ["slot1"])
        check("stop was the web slot only", stopped_names == ["slot1"])
        pain = open(os.path.join(TMP, "cfg", "pain", "pain.cfg"), encoding="utf-8").read()
        check("pain cfg unchanged", pain == 'hostname "pain"\n')
    finally:
        web.session_running = real_running
        web.do_stop = real_stop


def test_http():
    server = web.WebServer("127.0.0.1", 0, allowed_hosts="slots.example.test", timeout=1)
    web.PORT = server.server_port
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        url = f"http://127.0.0.1:{web.PORT}"
        web.assemble(web.slot_by_name("slot1"), form_for(password="test-only-secret"))
        with urllib.request.urlopen(url + "/", timeout=5) as response:
            page = response.read().decode("utf-8")
            check("HTTP response hides interpreter version", response.headers["Server"] == "zserv-web")
            check("page cannot be framed", response.headers["X-Frame-Options"] == "DENY")
        check("stored password absent from public HTML", "test-only-secret" not in page)
        proxied = urllib.request.Request(url + "/", headers={"Host": "slots.example.test"})
        with urllib.request.urlopen(proxied, timeout=5) as response:
            check("explicit public hostname is accepted", response.status == 200)
        check("page lists slot1", "slot1" in page and "11666" in page)
        check("page has no pain server", 'data-slot="pain"' not in page)
        check("captcha is on the card", "captcha_answer" in page and ">Start<" in page)
        check("hostname is readonly", "Slot One" in page and "readonly" in page)
        try:
            urllib.request.urlopen("http://127.0.0.1:%d/slot/pain/console" % web.PORT, timeout=5)
            check("unknown slot 404", False)
        except urllib.error.HTTPError as exc:
            check("unknown slot 404", exc.code == 404)
        req = urllib.request.Request(
            "http://127.0.0.1:%d/slot/slot1/start" % web.PORT,
            data=b"captcha_token=nope&captcha_answer=1&iwad=freedoom2.wad",
            method="POST",
        )
        try:
            urllib.request.urlopen(req, timeout=5)
            check("start without captcha rejected", False)
        except urllib.error.HTTPError as exc:
            check("start without captcha rejected", exc.code == 400 and exc.read() == b"captcha")
        try:
            urllib.request.urlopen("http://127.0.0.1:%d/slot/..%%2Fcfg%%2Fpain/start" % web.PORT, timeout=5)
            check("path slot 404", False)
        except urllib.error.HTTPError as exc:
            check("path slot 404", exc.code == 404)
        target = url + "/slot/slot1/settings"
        cases = [
            (b"", {"Content-Type": "text/plain"}, 415),
            (b"iwad=freedoom2.wad", {"Origin": "https://example.test"}, 403),
            (b"iwad=freedoom2.wad", {"Host": "example.test"}, 400),
            (b"", {"Content-Length": "invalid"}, 400),
            (b"", {"Content-Length": str(web.MAX_BODY + 1)}, 413),
            (b"iwad=freedoom2.wad&skill=2&skill=3", {}, 400),
            (b"iwad=freedoom2.wad&sv_aircontrol=NaN", {}, 400),
        ]
        rsp = Path(web.WEB_RUN, "slot1", "slot1.rsp")
        before = rsp.read_bytes()
        for data, headers, expected in cases:
            request = urllib.request.Request(target, data=data, headers=headers)
            try:
                urllib.request.urlopen(request, timeout=3).close()
                check(f"HTTP validation returns {expected}", False)
            except urllib.error.HTTPError as exc:
                check(f"HTTP validation returns {expected}", exc.code == expected)
                exc.close()
        check("rejected requests leave runtime config untouched", rsp.read_bytes() == before)
        with patch.object(web, "launch_slot", return_value=(False, "test only")) as launch:
            token, left, right = web.issue_captcha("slot1")
            request = urllib.request.Request(url + "/slot/slot1/start", data=(
                f"captcha_token={token}&captcha_answer={left + right}").encode())
            with urllib.request.urlopen(request, timeout=5) as result:
                check("start form uses saved settings and returns 202", result.status == 202)
            check("page delegates launch exactly once", launch.call_count == 1)
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


def test_listeners():
    try:
        with web.WebServer("0.0.0.0", 0):
            check("wildcard requires an explicit network policy", False)
    except ValueError:
        check("wildcard requires an explicit network policy", True)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as route:
        # A UDP connect only selects the local address; it sends no packet.
        route.connect(("192.0.2.1", 9))
        lan = route.getsockname()[0]
    for bind, accepted, denied in [
        ("127.0.0.1", "127.0.0.1", lan),
        (lan, lan, "127.0.0.1"),
        ("0.0.0.0", lan, "127.0.0.1"),
        ("::1", "::1", None),
        ("::", "::1", None),
    ]:
        with web.WebServer(bind, 0, allowed_networks=accepted, timeout=1, max_clients=1) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                host = f"[{accepted}]" if ":" in accepted else accepted
                opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
                with opener.open(f"http://{host}:{server.server_port}/", timeout=3) as response:
                    check(f"bind {bind} serves assigned address", response.status == 200)
                if denied:
                    try:
                        opener.open(f"http://{denied}:{server.server_port}/", timeout=3).close()
                    except (OSError, urllib.error.URLError):
                        check(f"bind {bind} refuses other address or peer", True)
                    else:
                        check(f"bind {bind} refuses other address or peer", False)
                if bind == "127.0.0.1":
                    with socket.create_connection((accepted, server.server_port), timeout=3) as silent:
                        deadline = time.monotonic() + 0.75
                        while not server.active and time.monotonic() < deadline:
                            time.sleep(0.01)
                        try:
                            opener.open(f"http://{host}:{server.server_port}/", timeout=3).close()
                            check("listener enforces its concurrent connection cap", False)
                        except OSError:
                            check("listener enforces its concurrent connection cap", True)
                        check("silent connection expires", silent.recv(1) == b"")
                    with opener.open(f"http://{host}:{server.server_port}/", timeout=3) as response:
                        check("listener recovers capacity after timeout", response.status == 200)
            finally:
                server.shutdown()
                thread.join()


def test_session_namespace():
    name = "web-test-" + os.path.basename(TMP)
    write(os.path.join(web.WEB_CFG, "slots", name), "port = 11667\n")
    web.assemble(web.slot_by_name(name), form_for())
    web_socket = os.path.join(web.WEB_RUN, "tmux.sock")
    subprocess.run(["tmux", "new-session", "-d", "-s", name], check=True)
    try:
        check("permanent tmux session is absent from web status", not web.session_running(name))
        check("permanent tmux session is absent from web console", web.console_text(name) == "")
        check("web stop does not target normal tmux socket", web.do_stop(web.slot_by_name(name)))
        subprocess.run(["tmux", "-S", web_socket, "new-session", "-d", "-s", name], check=True)
        check("web status sees its own tmux session", web.session_running(name))
        check("web stop ends only the web session", web.do_stop(web.slot_by_name(name)) and not web.session_running(name))
        check("normal tmux session survives web stop", subprocess.run(
            ["tmux", "has-session", "-t", "=" + name], capture_output=True).returncode == 0)
    finally:
        subprocess.run(["tmux", "-S", web_socket, "kill-server"], capture_output=True)
        subprocess.run(["tmux", "kill-session", "-t", "=" + name], check=True)


def main():
    try:
        setup()
        test_slots_ignore_cfg()
        test_assemble_rejects()
        test_captcha()
        test_captcha_storage()
        test_console_filter()
        test_idle()
        test_http()
        test_listeners()
        test_session_namespace()
    finally:
        shutil.rmtree(TMP, ignore_errors=True)
    if FAILS:
        print("failed: " + ", ".join(FAILS))
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())


