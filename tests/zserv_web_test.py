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
from urllib.parse import urlencode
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
    with open(Path(web.WEB_CFG, "template.cfg"), "a", encoding="utf-8") as template:
        template.write('\npwads "sample.wad"\npassword "test-only-secret"\n')
    write(os.path.join(web.WEB_CFG, "slots", "slot1"),
          'name = slot1\nport = 11666\nhostname = "Slot One"\n')
    write(os.path.join(TMP, "cfg", "pain", "pain.cfg"), 'hostname "pain"\n')
    write(os.path.join(TMP, "cfg", "pain", "pain.rsp"), "-port 10872\n")


def form_for(**extra):
    base = {
        "dmflags": ["65536"],
        "dmflags2": ["32768"],
        "dmflags3": ["4294967295"],
    }
    base.update(extra)
    return base


def test_slots_ignore_cfg():
    names = [slot["name"] for slot in web.list_slots()]
    check("only admin slots", names == ["slot1"])
    check("pain is not a slot", web.slot_by_name("pain") is None)
    check("path is not a slot", web.slot_by_name("../cfg/pain") is None)
    slots = Path(web.WEB_CFG, "slots")
    (slots / "invalid").write_text("port = 99999\n")
    (slots / "other").write_text("port = 11667\n")
    (slots / "linked").symlink_to(slots / "other")
    try:
        check("listed and requested slots apply the same file and port checks",
              [s["name"] for s in web.list_slots()] == ["other", "slot1"]
              and web.slot_by_name("invalid") is None and web.slot_by_name("linked") is None)
        with patch.object(web, "read_slot_file", wraps=web.read_slot_file) as read:
            check("a named lookup reads just its slot", web.slot_by_name("slot1")["port"] == 11666
                  and read.call_count == 1)
    finally:
        for name in ("invalid", "other", "linked"):
            (slots / name).unlink()


def test_assemble_rejects():
    slot = web.slot_by_name("slot1")
    directory, errors = web.assemble(slot, form_for(**{
        "rcon_password": ["secret"],
        "hostname": ["Hijack"],
        "port": ["1"],
        "email": ["a@b.c"],
        "skill": ["4"],
        "gametype": ["4"],
        "addmap": ["map09"],
        "iwad_custom": ["other.wad"],
        "pwad": ["other.wad"],
        "password": ["override-password"],
    }))
    check("assemble wrote", directory is not None and not errors)
    cfg = open(os.path.join(directory, "slot1.cfg"), encoding="utf-8").read()
    rsp = open(os.path.join(directory, "slot1.rsp"), encoding="utf-8").read()
    check("rcon not written", "rcon_password" not in cfg and "override-password" not in cfg)
    check("hostname from slot file", 'hostname "Slot One"' in cfg)
    check("request hostname ignored", "Hijack" not in cfg)
    check("port from slot file", "-port 11666" in rsp)
    check("request port ignored", "-port 1\n" not in rsp and "-port 1 " not in rsp)
    check("no waddir flag", "-waddir" not in rsp)
    check("fixed cvars come from the template", {"skill 3", "gametype 0", "addmap map01"} <= set(cfg.splitlines())
          and "map09" not in cfg)
    check("fixed WADs come from the template", {"-iwad freedoom2.wad", "-file sample.wad"} <= set(rsp.splitlines())
          and "other.wad" not in rsp)
    check("all three masks are written using signed engine values", {"dmflags 65536", "dmflags2 32768", "dmflags3 -1"}
          <= set(cfg.splitlines()))
    check("cfg tree untouched", not os.path.exists(os.path.join(TMP, "cfg", "slot1")))
    for bad_value in ("", "-1", "4294967296", "1e3", "1.5", "1\nset skill 4"):
        bad, errors = web.assemble(slot, {"dmflags3": [bad_value]})
        check(f"reject invalid mask {bad_value!r}", bad is None and errors == ["dmflags3"])
    check("invalid settings leave existing cfg untouched", Path(directory, "slot1.cfg").read_text() == cfg)
    values, _, _, _, errors = web.fields_from_body({**slot, "gametype": "4"}, {"dmflags": "0", "gametype": "9"})
    check("administrator can select a mode for each slot", not errors and values["gametype"] == "4")
    check("missing inputs preserve saved masks", values["dmflags2"] == "32768" and values["dmflags3"] == "4294967295")
    cfg_path = Path(directory, "slot1.cfg")
    cfg_path.write_text('dmflags "10"  // first\n dmflags\t"-1" // last\n')
    check("saved masks use the last uncommented value", web.saved_masks(slot, web.template_defaults())["dmflags"] == "4294967295")
    cfg_path.write_text(cfg)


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


def test_flag_catalog():
    check("catalog has three mask groups with every documented bit", [len(group) for group in web.OPTIONS] == [31, 31, 8])
    for options in web.OPTIONS:
        check("each option has a distinct 32-bit position", len({bit for bit, _, _ in options}) == len(options)
              and all(0 <= bit < 32 for bit, _, _ in options))
    pvp = web.PRESETS["PvP"]
    check("OS Strict clears only the multi-key binding bit", (pvp["OS"][0] ^ pvp["OS Strict"][0]) == 1 << 30
          and not (pvp["OS Strict"][0] & (1 << 30)) and pvp["OS"][1:] == pvp["OS Strict"][1:])
    check("NS Plus clears only the no-jump bit", (pvp["NS"][0] ^ pvp["NS Plus"][0]) == 1 << 16
          and not (pvp["NS Plus"][0] & (1 << 16)) and pvp["NS"][1:] == pvp["NS Plus"][1:])
    defaults = web.template_defaults()
    masks = dict.fromkeys(web.MASK_NAMES, "0")
    pve = web.flag_editor("coop", {**defaults, "gametype": "4"}, masks)
    team = web.flag_editor("ctf", {**defaults, "gametype": "3"}, masks)
    check("PvE presets are available for Survival", all(label in pve for label in ("Easy", "Normal", "Pain"))
          and "OS Strict" not in pve)
    check("Team only offers manual masks", "CTF (Team)" in team and "data-preset" not in team
          and "data-flag" in team)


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
        web.assemble(web.slot_by_name("slot1"), form_for())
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
        check("launcher name is shown as text", "Launcher name: Slot One" in page)
        check("only the masks are editable server settings", all(f'name="{name}"' in page for name in web.MASK_NAMES)
              and all(f'name="{name}"' not in page for name in (
                  "hostname", "port", "iwad", "pwad", "gametype", "password", "skill", "addmap")))
        check("card has no separate settings submission", "/slot/slot1/settings" not in page and ">Save<" not in page)
        check("Advanced and PvP preset labels are present", 'tabindex="-1">Advanced</button>' in page
              and all(label in page for label in ("OS Strict", "NS Plus")))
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
        target = url + "/slot/slot1/start"
        token, left, right = web.issue_captcha("slot1")
        bad_mask = urlencode({"captcha_token": token, "captcha_answer": left + right, "dmflags2": "NaN"}).encode()
        cases = [
            (b"", {"Content-Type": "text/plain"}, 415),
            (b"iwad=freedoom2.wad", {"Origin": "https://example.test"}, 403),
            (b"iwad=freedoom2.wad", {"Host": "example.test"}, 400),
            (b"", {"Content-Length": "invalid"}, 400),
            (b"", {"Content-Length": str(web.MAX_BODY + 1)}, 413),
            (b"dmflags=2&dmflags=3", {}, 400),
            (bad_mask, {}, 400),
        ]
        rsp = Path(web.WEB_RUN, "slot1", "slot1.rsp")
        cfg = rsp.with_suffix(".cfg")
        before = rsp.read_bytes()
        before_cfg = cfg.read_bytes()
        for data, headers, expected in cases:
            request = urllib.request.Request(target, data=data, headers=headers)
            try:
                urllib.request.urlopen(request, timeout=3).close()
                check(f"HTTP validation returns {expected}", False)
            except urllib.error.HTTPError as exc:
                check(f"HTTP validation returns {expected}", exc.code == expected)
                exc.close()
        check("rejected requests leave runtime config untouched",
              rsp.read_bytes() == before and cfg.read_bytes() == before_cfg)

        high_bit = str(1 << 31)
        form = {"dmflags": high_bit, "dmflags2": "16", "dmflags3": "128",
                "gametype": "4", "iwad": "other.wad", "skill": "4", "port": "1"}
        try:
            urllib.request.urlopen(url + "/slot/slot1/settings", data=urlencode(form).encode(), timeout=3).close()
            check("separate settings endpoint is absent", False)
        except urllib.error.HTTPError as exc:
            check("separate settings endpoint is absent", exc.code == 404 and cfg.read_bytes() == before_cfg)
            exc.close()
        token, left, right = web.issue_captcha("slot1")
        form.update(captcha_token=token, captcha_answer=left + right)
        request = urllib.request.Request(target, data=urlencode(form).encode())
        with patch.object(web, "session_running", return_value=True):
            try:
                urllib.request.urlopen(request, timeout=5).close()
                check("busy slot refuses new masks", False)
            except urllib.error.HTTPError as exc:
                check("busy slot refuses new masks", exc.code == 400 and exc.read() == b"slot busy"
                      and cfg.read_bytes() == before_cfg)
                exc.close()
        token, left, right = web.issue_captcha("slot1")
        form.update(captcha_token=token, captcha_answer=left + right)
        request = urllib.request.Request(target, data=urlencode(form).encode())
        launched = threading.Event()
        read_by_worker = []

        def launch(slot):
            read_by_worker.append(set(cfg.read_text().splitlines()))
            launched.set()
            return False, "test only"

        with patch.object(web, "launch_slot", side_effect=launch) as worker:
            with urllib.request.urlopen(request, timeout=5) as result:
                check("Start accepts current masks and returns 202", result.status == 202)
            check("page delegates launch exactly once", launched.wait(5) and worker.call_count == 1)
            check("launch reads the current masks and fixed operator settings",
                  bool(read_by_worker) and {f"dmflags -{high_bit}", "dmflags2 16", "dmflags3 128", "gametype 0", "skill 3"}
                  <= read_by_worker[0] and rsp.read_bytes() == before)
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
                    def wait_active(present):
                        deadline = time.monotonic() + 0.75
                        while time.monotonic() < deadline:
                            with server.active_lock:
                                if bool(server.active) == present:
                                    return True
                            time.sleep(0.01)
                        return False

                    check("completed request releases its connection", wait_active(False))
                    with socket.create_connection((accepted, server.server_port), timeout=3) as silent:
                        check("silent request is admitted before testing the cap", wait_active(True))
                        try:
                            opener.open(f"http://{host}:{server.server_port}/", timeout=3).close()
                            check("listener enforces its concurrent connection cap", False)
                        except OSError:
                            check("listener enforces its concurrent connection cap", True)
                        check("silent connection expires", silent.recv(1) == b"")
                    check("timed-out request releases its connection", wait_active(False))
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
        test_flag_catalog()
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


