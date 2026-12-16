#!/usr/bin/env python3
"""Public page for a fixed set of ZDaemon slots.

The administrator drops one file per slot in web-cfg/slots/. The page lists
those slots and nothing from cfg/. A start writes cfg and rsp under
run/web/<slot>/ and asks zserv_manager.sh to fetch wads for that directory.
The permanent-server daemon keeps watching cfg/ only, so it never adopts a
web slot and never brings one back after a reboot.

Captcha: an arithmetic challenge is issued by this process. Start is refused
unless the answer matches a still-fresh token, and that token is spent by
the request. Stop, settings and the console do not ask.
"""

import html
import ipaddress
import json
import math
import os
import re
import secrets
import socket
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALL_DIR = os.environ.get("INSTALL_DIR", os.path.join(os.path.expanduser("~"), "zserv-hosting"))
WEB_CFG = os.environ.get("WEB_CFG", os.path.join(INSTALL_DIR, "web-cfg"))
WEB_RUN = os.environ.get("WEB_RUN", os.path.join(INSTALL_DIR, "run", "web"))
WADDIR = os.environ.get("WADDIR", os.path.join(INSTALL_DIR, "wads"))
MANAGER = os.environ.get("ZSERV_MANAGER", os.path.join(HERE, "zserv_manager.sh"))
ZSERV_BIN = os.environ.get("ZSERV_BIN", os.path.join(INSTALL_DIR, "bin", "zserv"))
BIND = os.environ.get("WEB_BIND", "127.0.0.1")
PORT = int(os.environ.get("WEB_PORT", "8092"))
# How long a silent connection may sit, and how many are served at once.
# The socket is the published server, so a slow client has to be cut off.
REQUEST_TIMEOUT = int(os.environ.get("WEB_TIMEOUT", "15"))
MAX_CLIENTS = int(os.environ.get("WEB_MAX_CLIENTS", "64"))
MAX_BODY = 100000
MAX_CAPTCHAS = 4096
ALLOWED_NETWORKS = os.environ.get("WEB_ALLOWED_NETWORKS", "")
ALLOWED_HOSTS = os.environ.get("WEB_ALLOWED_HOSTS", "")
IDLE_SECONDS = int(os.environ.get("WEB_IDLE_SECONDS", "3600"))
CAPTCHA_TTL = int(os.environ.get("WEB_CAPTCHA_TTL", "300"))
SNAPSHOT_URL = os.environ.get("ZDSTAT_SNAPSHOT", "http://127.0.0.1:8091/snapshot")
SESSION = os.environ.get("SESSION_TYPE", "tmux")

NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
WAD_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,58}[.](wad|pk3|deh)$", re.IGNORECASE)
MAP_RE = re.compile(r"^(map[0-9]{1,4}|e[0-9]m[0-9])$", re.IGNORECASE)
IPV4_RE = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")
IPV6_RE = re.compile(r"\b(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}\b")

# Names a request may set. hostname and the port come from the slot file.
ALLOWED = {
    "maxclients": ("int", 1, 100),
    "maxplayers": ("int", 1, 100),
    "minplayers": ("int", 0, 100),
    "removebotswhenhumans": ("int", 0, 1),
    "sv_gravity": ("int", 0, 1600),
    "sv_aircontrol": ("float", 0.0, 1.0),
    "skill": ("int", 0, 4),
    "dmflags": ("int", 0, 4294967295),
    "dmflags2": ("int", 0, 4294967295),
    "gametype": ("enum", {0, 1, 2, 3, 4, 5, 6, 9}),
    "timelimit": ("int", 0, 100000),
    "fraglimit": ("int", 0, 100000),
    "teamdamage": ("float", 0.0, 1.0),
    "teamscorelimit": ("int", 0, 100000),
    "maxteams": ("int", 2, 4),
    "maxplayersperteam": ("int", -1, 100),
    "sv_vote_reset": ("int", 0, 1),
    "sv_vote_map": ("int", 0, 1),
    "sv_vote_kick": ("int", 0, 1),
    "sv_vote_map_percent": ("int", 1, 100),
    "sv_vote_map_skip": ("int", 0, 1000),
    "sv_vote_kick_percent": ("int", 1, 100),
    "sv_vote_limit": ("int", 0, 100),
    "sv_vote_timeout": ("int", 5, 600),
    "sv_vote_min": ("int", 0, 100),
    "sv_vote_randmap": ("int", 0, 1),
    "sv_vote_randcaps": ("int", 0, 1),
    "sleep_on_empty": ("int", 0, 2),
    "restartemptymap": ("int", 0, 2),
    "sv_randmaps": ("int", 0, 1),
    "sv_nomonsters": ("int", 0, 1),
    "wad_downloads": ("int", 0, 1),
    "password": ("str", 64),
    "join_password": ("str", 64),
    "motd": ("str", 400),
    "optional_wads": ("wads", 16),
}

# Never written, even if a template line or a request carries the name.
BANNED = {
    "rcon_password", "email", "website", "banlist_url", "master_advertise",
    "acl", "commentators", "ssd_process", "ssd_url", "http_title",
}
for _n in range(1, 10):
    BANNED.add("rcon_pwd_%d" % _n)
    BANNED.add("rcon_cmds_%d" % _n)

CAPTCHAS = {}
CAPTCHA_LOCK = threading.Lock()
SLOT_LOCKS = {}
SLOT_LOCKS_GUARD = threading.Lock()
STARTING = set()
# slot -> unix time at which the room was first seen empty
IDLE_SINCE = {}


def slot_lock(name):
    with SLOT_LOCKS_GUARD:
        lock = SLOT_LOCKS.get(name)
        if lock is None:
            lock = threading.Lock()
            SLOT_LOCKS[name] = lock
        return lock


def safe_name(name):
    return bool(name and NAME_RE.fullmatch(name))


def wad_name(name):
    name = (name or "").strip()
    if not WAD_RE.fullmatch(name) or ".." in name:
        return None
    return name.lower()


def read_slot_file(path):
    out = {}
    with open(path, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.split("#", 1)[0].strip()
            if not line or "=" not in line:
                continue
            key, value = line.split("=", 1)
            out[key.strip()] = value.strip().strip('"')
    name = os.path.basename(path)
    if not safe_name(name):
        raise ValueError("bad slot file name")
    if out.get("name") and out["name"] != name:
        raise ValueError("slot file name and name= disagree")
    out["name"] = name
    port = int(out.get("port", "0"))
    if port < 1 or port > 65535:
        raise ValueError("bad port")
    out["port"] = port
    host = out.get("hostname", name)
    if "\n" in host or len(host) > 120:
        raise ValueError("bad hostname")
    out["hostname"] = host
    return out


def list_slots():
    directory = os.path.join(WEB_CFG, "slots")
    found = []
    if not os.path.isdir(directory):
        return found
    for name in sorted(os.listdir(directory)):
        path = os.path.join(directory, name)
        if os.path.islink(path) or not os.path.isfile(path) or not safe_name(name):
            continue
        try:
            found.append(read_slot_file(path))
        except (OSError, ValueError):
            continue
    return found


def slot_by_name(name):
    if not safe_name(name):
        return None
    for slot in list_slots():
        if slot["name"] == name:
            return slot
    return None


def template_defaults():
    defaults = {}
    maps = []
    path = os.path.join(WEB_CFG, "template.cfg")
    with open(path, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.split("//", 1)[0].strip()
            if not line:
                continue
            if line.startswith("addmap "):
                maps.append(line.split(None, 1)[1].strip().strip('"'))
                continue
            parts = line.split(None, 1)
            if len(parts) == 2 and parts[0] in ALLOWED:
                defaults[parts[0]] = parts[1].strip().strip('"')
    defaults["__maps__"] = maps or ["map01"]
    return defaults


def wad_files():
    names = []
    if not os.path.isdir(WADDIR):
        return names
    for name in sorted(os.listdir(WADDIR)):
        if wad_name(name) and os.path.isfile(os.path.join(WADDIR, name)):
            names.append(name.lower())
    return names


def check_value(kind, raw):
    raw = "" if raw is None else str(raw)
    if "\n" in raw or "\r" in raw or "\x00" in raw:
        raise ValueError("newline")
    if kind[0] == "int":
        value = int(raw)
        if not kind[1] <= value <= kind[2]:
            raise ValueError("range")
        return str(value)
    if kind[0] == "float":
        value = float(raw)
        if not math.isfinite(value) or not kind[1] <= value <= kind[2]:
            raise ValueError("range")
        text = ("%.8f" % value).rstrip("0").rstrip(".")
        return text or "0"
    if kind[0] == "enum":
        value = int(raw)
        if value not in kind[1]:
            raise ValueError("enum")
        return str(value)
    if kind[0] == "str":
        if len(raw) > kind[1] or not all(c.isprintable() for c in raw) or any(c in raw for c in '"\\;/'):
            raise ValueError("unsafe text")
        return raw
    if kind[0] == "wads":
        names = []
        for part in raw.split():
            got = wad_name(part)
            if not got:
                raise ValueError("wad")
            if got not in names:
                names.append(got)
            if len(names) > kind[1]:
                raise ValueError("too many")
        return " ".join(names)
    raise ValueError("kind")

def one(form, key, default=""):
    raw = form.get(key, default)
    if isinstance(raw, list):
        return raw[0] if raw else default
    return raw


def fields_from_body(form):
    """Keep only allowed keys. hostname, port and unknown names are ignored."""
    defaults = template_defaults()
    values = {}
    errors = []
    for key, kind in ALLOWED.items():
        if key in BANNED:
            continue
        raw = one(form, key, defaults.get(key, ""))
        try:
            values[key] = check_value(kind, raw)
        except (ValueError, TypeError):
            errors.append(key)
            values[key] = defaults.get(key, "")
    if int(values["maxplayers"]) > int(values["maxclients"]):
        errors.append("maxplayers")
        values["maxplayers"] = values["maxclients"]
    maps = []
    raw_maps = form.get("addmap", defaults["__maps__"])
    raw_maps = raw_maps.split() if isinstance(raw_maps, str) else " ".join(raw_maps).split()
    for item in raw_maps:
        item = item.strip().lower()
        if not MAP_RE.fullmatch(item) or len(maps) >= 128:
            errors.append("addmap")
        elif item not in maps:
            maps.append(item)
    if not maps:
        errors.append("addmap")
        maps = ["map01"]
    iwad = wad_name(one(form, "iwad_custom", "").strip() or one(form, "iwad", ""))
    if not iwad:
        errors.append("iwad")
    pwads = []
    raw_pwads = form.get("pwad", [])
    if isinstance(raw_pwads, str):
        raw_pwads = raw_pwads.split()
    for item in list(raw_pwads) + one(form, "pwad_extra", "").split():
        got = wad_name(item)
        if item.strip() and not got:
            errors.append("pwad")
            continue
        if got and got != iwad and got not in pwads:
            pwads.append(got)
    if len(pwads) > 16 or iwad in values["optional_wads"].split():
        errors.append("pwad")
    return values, maps, iwad, pwads, errors


def cfg_quote(value):
    return '"' + value.replace("\\", "\\\\").replace('"', "") + '"'


def build_cfg(slot, values, maps):
    lines = [
        "// assembled for %s" % slot["name"],
        "hostname %s" % cfg_quote(slot["hostname"]),
    ]
    for key in sorted(ALLOWED):
        if key in BANNED:
            continue
        value = values.get(key, "")
        if ALLOWED[key][0] in ("str", "wads"):
            lines.append("%s %s" % (key, cfg_quote(value)))
        else:
            lines.append("%s %s" % (key, value))
    for name in maps:
        lines.append("addmap %s" % name)
    lines.append("")
    return "\n".join(lines)


def build_rsp(slot, iwad, pwads):
    lines = ["-cfg %s.cfg" % slot["name"], "-iwad %s" % iwad]
    if pwads:
        lines.append("-file " + " ".join(pwads))
    lines.extend(["-log", "-clog", "-flog", "-wlog", "-port %d" % slot["port"], ""])
    return "\n".join(lines)


def write_atomic(directory, name, text):
    os.makedirs(directory, mode=0o700, exist_ok=True)
    if os.path.islink(directory):
        raise OSError("refusing a linked slot directory")
    path = os.path.join(directory, name)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=directory, delete=False) as fh:
        tmp = fh.name
        try:
            fh.write(text)
            fh.close()
            os.replace(tmp, path)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
    return path


def assemble(slot, form):
    values, maps, iwad, pwads, errors = fields_from_body(form)
    if errors:
        return None, errors
    directory = os.path.join(WEB_RUN, slot["name"])
    write_atomic(directory, slot["name"] + ".cfg", build_cfg(slot, values, maps))
    write_atomic(directory, slot["name"] + ".rsp", build_rsp(slot, iwad, pwads))
    return directory, errors


def issue_captcha(slot_name):
    left = secrets.randbelow(8) + 2
    right = secrets.randbelow(8) + 1
    token = secrets.token_urlsafe(18)
    with CAPTCHA_LOCK:
        now = time.time()
        stale = [key for key, item in CAPTCHAS.items() if item["exp"] < now]
        for key in stale:
            del CAPTCHAS[key]
        if len(CAPTCHAS) >= MAX_CAPTCHAS:
            del CAPTCHAS[next(iter(CAPTCHAS))]
        CAPTCHAS[token] = {"answer": left + right, "slot": slot_name, "exp": now + CAPTCHA_TTL}
    return token, left, right


def captcha_ok(slot_name, token, answer):
    """True only for a fresh token of this slot. The token is spent either way."""
    with CAPTCHA_LOCK:
        item = CAPTCHAS.pop(token, None)
    if not item:
        return False
    if item["exp"] < time.time() or item["slot"] != slot_name:
        return False
    try:
        return int(str(answer).strip()) == item["answer"]
    except (TypeError, ValueError):
        return False


def session_running(name):
    return manager_web("status", name) == (True, "running")


def write_note(name, text):
    write_atomic(os.path.join(WEB_RUN, name), "state", text + "\n")


def read_note(name):
    try:
        with open(os.path.join(WEB_RUN, name, "state"), "r", encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return ""


def manager_web(action, name):
    """The manager fetches wads and owns the session. A name that is not a
    directory under run/web is refused there, so cfg/ cannot be started."""
    if not safe_name(name) or not slot_by_name(name):
        return False, ""
    env = {**os.environ, "INSTALL_DIR": INSTALL_DIR, "WEBDIR": WEB_RUN,
           "WEB_CFG": WEB_CFG, "WADDIR": WADDIR, "ZSERV_BIN": ZSERV_BIN,
           "SESSION_TYPE": SESSION}
    try:
        out = subprocess.run(
            [MANAGER, "web", action, name],
            env=env, capture_output=True, text=True, errors="replace",
            timeout=600 if action == "start" else 5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False, ""
    if action == "console":
        return out.returncode == 0, out.stdout
    text = (out.stdout or "").strip().splitlines()
    line = text[-1] if text else ""
    return out.returncode == 0, line


def launch_slot(slot):
    """Ask the manager to start a slot whose cfg and rsp are already on disk.
    The manager refuses a second session and refuses any name outside WEBDIR."""
    name = slot["name"]
    if not slot_by_name(name):
        return False, "no such slot"
    ok, line = manager_web("start", name)
    if line == "running":
        IDLE_SINCE.pop(name, None)
    return ok, line or "not started"


def do_start(slot, form):
    token = one(form, "captcha_token", "")
    answer = one(form, "captcha_answer", "")
    if not captcha_ok(slot["name"], token, answer):
        return False, "captcha"
    name = slot["name"]
    with slot_lock(name):
        if name in STARTING or session_running(name):
            return False, "slot busy"
        if "iwad" in form or "iwad_custom" in form:
            directory, errors = assemble(slot, form)
            if directory is None:
                return False, "invalid settings: " + ", ".join(sorted(set(errors)))
        else:
            values, maps, iwad, pwads = saved_form(slot)
            directory, errors = assemble(slot, {**values, "iwad": iwad, "addmap": maps, "pwad": pwads})
            if directory is None:
                return False, "save valid settings first"
        write_note(name, "downloading wads")
        STARTING.add(name)
        threading.Thread(target=_start_worker, args=(slot,), daemon=True).start()
        return True, "accepted"


def _start_worker(slot):
    name = slot["name"]
    try:
        ok, _ = launch_slot(slot)
        if not ok and read_note(name) == "downloading wads":
            write_note(name, "not started")
    finally:
        with slot_lock(name):
            STARTING.discard(name)


def do_stop(slot):
    name = slot["name"]
    with slot_lock(name):
        if name in STARTING:
            return False
        if os.path.isdir(os.path.join(WEB_RUN, name)) and not manager_web("stop", name)[0]:
            return False
        IDLE_SINCE.pop(name, None)
        return True


def redact_line(line):
    low = line.lower()
    # Whole words. A bare "rcon" would also hide fraglimit, teamscorelimit
    # and the other *limit cvars, which are not secrets.
    if re.search(r"(?<![a-z0-9])(rcon|password|pwd|email|banlist)(?![a-z0-9])", low):
        return None
    if "http://" in low or "https://" in low or "/home" in low or "wads/" in low:
        return None
    line = IPV4_RE.sub("x", line)
    line = IPV6_RE.sub("x", line)
    return line


def console_text(name):
    if not slot_by_name(name):
        return ""
    ok, raw = manager_web("console", name)
    if not ok:
        return ""
    kept = []
    for line in raw.splitlines():
        clean = redact_line(line.rstrip())
        if clean and clean.strip():
            kept.append(clean)
    return "\n".join(kept[-20:])


def human_players(snapshot_text, port):
    """Live humans on this port. Bots and spectators do not count.
    None means the snapshot has no answer for this port, which is not empty."""
    try:
        data = json.loads(snapshot_text)
    except (ValueError, TypeError):
        return None
    found = None
    for server in data.get("servers", []):
        if server.get("port") == port:
            found = server
            break
    if found is None or not found.get("online"):
        return None
    count = 0
    for player in found.get("players", []):
        if player.get("bot") or player.get("spectator"):
            continue
        count += 1
    return count


def idle_pass(snapshot_text, now=None):
    """Stop a running web slot that has had no human for IDLE_SECONDS.
    A missing answer leaves the slot alone. Returns the names stopped."""
    now = time.time() if now is None else now
    stopped = []
    running = {slot["name"]: slot for slot in list_slots()}
    for name in list(IDLE_SINCE):
        if name not in running or not session_running(name):
            IDLE_SINCE.pop(name, None)
    for slot in running.values():
        if not session_running(slot["name"]):
            continue
        humans = human_players(snapshot_text, slot["port"])
        if humans is None:
            continue
        if humans > 0:
            IDLE_SINCE.pop(slot["name"], None)
            continue
        since = IDLE_SINCE.setdefault(slot["name"], now)
        if now - since >= IDLE_SECONDS and do_stop(slot):
            write_note(slot["name"], "stopped, idle")
            stopped.append(slot["name"])
    return stopped


def slot_status(slot):
    ok, line = manager_web("status", slot["name"])
    if ok and line:
        return line
    return read_note(slot["name"]) or "free"


def saved_form(slot):
    """Last assembled values, so a free slot can show them again."""
    values = template_defaults()
    maps = list(values.pop("__maps__"))
    iwad = ""
    pwads = []
    path = os.path.join(WEB_RUN, slot["name"], slot["name"] + ".cfg")
    if os.path.isfile(path):
        maps = []
        for raw in open(path, encoding="utf-8"):
            line = raw.split("//", 1)[0].strip()
            if not line:
                continue
            if line.startswith("addmap "):
                maps.append(line.split(None, 1)[1].strip())
                continue
            parts = line.split(None, 1)
            if len(parts) == 2 and parts[0] in ALLOWED:
                values[parts[0]] = parts[1].strip().strip('"')
    rsp = os.path.join(WEB_RUN, slot["name"], slot["name"] + ".rsp")
    if os.path.isfile(rsp):
        mode = None
        for token in open(rsp, encoding="utf-8").read().replace("\n", " ").split():
            if token in ("-iwad", "-file"):
                mode = token
                continue
            if token.startswith("-"):
                mode = None
                continue
            if mode == "-iwad":
                iwad = token
                mode = None
            elif mode == "-file":
                pwads.append(token)
    return values, maps, iwad, pwads


def esc(text):
    return html.escape(str(text), quote=True)


def page_html():
    cards = []
    present = wad_files()
    for slot in list_slots():
        values, maps, iwad, pwads = saved_form(slot)
        token, left, right = issue_captcha(slot["name"])
        status = slot_status(slot)
        checks = []
        for name in present:
            mark = " checked" if name in pwads else ""
            checks.append(
                '<label><input type="checkbox" name="pwad" value="%s"%s> %s</label>'
                % (esc(name), mark, esc(name))
            )
        options = ['<option value="">-</option>']
        for name in present:
            sel = " selected" if name == iwad else ""
            options.append('<option value="%s"%s>%s</option>' % (esc(name), sel, esc(name)))
        fields = []
        for key in sorted(ALLOWED):
            if key == "optional_wads":
                continue
            if key in ("password", "join_password"):
                fields.append(f'<label>{key} <input type="password" name="{key}" autocomplete="new-password"></label>')
            else:
                fields.append(
                    '<label>%s <input name="%s" value="%s"></label>'
                    % (esc(key), esc(key), esc(values.get(key, "")))
                )
        cards.append(CARD % (
            esc(slot["name"]), esc(slot["name"]), slot["port"], esc(status),
            esc(slot["name"]), esc(slot["name"]),
            left, right, esc(token),
            esc(slot["name"]), esc(slot["hostname"]), slot["port"],
            "".join(options), "".join(checks),
            esc(" ".join(pwads)), esc(" ".join(maps)), "".join(fields),
        ))
    body = "\n".join(cards) or "<p>No slots. The administrator adds a file under web-cfg/slots/.</p>"
    return PAGE % body


CARD = """
<section class="slot" data-slot="%s">
  <h2>%s</h2>
  <p>port %d · <span class="status">%s</span></p>
  <button type="button" class="open-settings">Settings</button>
  <button type="button" class="open-console">Console</button>
  <form method="post" action="/slot/%s/stop" class="inline">
    <button type="submit">Stop</button>
  </form>
  <form method="post" action="/slot/%s/start" class="start">
    <p class="captcha" data-captcha>
      What is %d + %d?
      <input name="captcha_answer" inputmode="numeric" required>
      <input type="hidden" name="captcha_token" value="%s">
    </p>
    <button type="submit">Start</button>
  </form>
  <dialog class="settings">
    <form method="post" action="/slot/%s/settings">
      <p>Launcher name <input value="%s" readonly></p>
      <p>Port <input value="%d" readonly></p>
      <p><label>IWAD <select name="iwad">%s</select></label>
         or a name <input name="iwad_custom" placeholder="name.wad"></p>
      <p>PWAD already in wads/</p>
      <div class="pwads">%s</div>
      <p>other PWAD names <input name="pwad_extra" value="%s"></p>
      <p>maps <input name="addmap" value="%s"></p>
      <div class="fields">%s</div>
      <button type="submit">Save</button>
      <button type="button" class="close">Close</button>
    </form>
  </dialog>
  <dialog class="console">
    <pre data-console></pre>
    <button type="button" class="close">Close</button>
  </dialog>
</section>
"""

PAGE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>zserv slots</title>
<style>
body { font-family: sans-serif; margin: 2rem; }
.slot { border: 1px solid #ccc; padding: 1rem; margin-bottom: 1rem; max-width: 48rem; }
.captcha { display: inline; }
.fields label, .pwads label { display: block; }
dialog { max-width: 40rem; }
</style></head><body>
<h1>Slots</h1>
%s
<script>
document.querySelectorAll('.slot').forEach(function (card) {
  var slot = card.dataset.slot;
  card.querySelector('.open-settings').onclick = function () {
    card.querySelector('.settings').showModal();
  };
  card.querySelector('.open-console').onclick = function () {
    var box = card.querySelector('.console');
    box.showModal();
    fetch('/slot/' + slot + '/console').then(function (r) { return r.text(); }).then(function (t) {
      box.querySelector('[data-console]').textContent = t;
    });
  };
  card.querySelectorAll('.close').forEach(function (b) {
    b.onclick = function () { b.closest('dialog').close(); };
  });
  card.querySelector('.start').addEventListener('submit', function () {
    var box = card.querySelector('[data-captcha]');
    var answer = box.querySelector('input[name=captcha_answer]').value.trim();
    if (answer !== '') box.hidden = true;
  });
});
</script>
</body></html>
"""


class Handler(BaseHTTPRequestHandler):
    server_version = "zserv-web"
    sys_version = ""

    def version_string(self):
        return self.server_version

    def log_message(self, fmt, *args):
        return

    def handle_one_request(self):
        try:
            super().handle_one_request()
        except ConnectionError:
            self.close_connection = True

    def parse_request(self):
        if not super().parse_request():
            return False
        hosts = self.headers.get_all("Host", [])
        if len(hosts) != 1 or not self.server.accepts_host(hosts[0], self.connection.getsockname()[0]):
            self.send_error(400)
            return False
        return True

    def send_error(self, code, message=None, explain=None):
        self._send(code, self.responses.get(code, ("HTTP error",))[0], "text/plain; charset=utf-8")

    def _send(self, code, body, content_type="text/html; charset=utf-8", location=None):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; "
                         "style-src 'unsafe-inline'; connect-src 'self'; form-action 'self'; "
                         "base-uri 'none'; frame-ancestors 'none'")
        self.send_header("Connection", "close")
        if location:
            self.send_header("Location", location)
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True

    def _form(self):
        lengths = self.headers.get_all("Content-Length", [])
        if self.headers.get_all("Transfer-Encoding") or len(lengths) != 1:
            self.send_error(400)
            return None
        if not re.fullmatch(r"[0-9]{1,10}", lengths[0]):
            self.send_error(400)
            return None
        length = int(lengths[0])
        if length > MAX_BODY:
            self.send_error(413)
            return None
        if self.headers.get_content_type() != "application/x-www-form-urlencoded":
            self.send_error(415)
            return None
        body = self.rfile.read(length)
        try:
            if len(body) != length:
                raise ValueError("short body")
            form = parse_qs(body.decode("utf-8"), keep_blank_values=True, max_num_fields=200, errors="strict")
            if any(len(values) != 1 for key, values in form.items() if key != "pwad"):
                raise ValueError("repeated field")
            return form
        except ValueError:
            self.send_error(400)
            return None

    def _parts(self):
        path = self.path.partition("?")[0]
        if path == "/":
            return []
        if re.fullmatch(r"/slot/[A-Za-z0-9][A-Za-z0-9._-]{0,63}/[a-z]+", path):
            return path[1:].split("/")
        return [""]

    def _slot_from(self, parts):
        if len(parts) < 2 or parts[0] != "slot":
            return None
        return slot_by_name(parts[1])

    def do_GET(self):
        parts = self._parts()
        if not parts:
            self._send(200, page_html())
            return
        slot = self._slot_from(parts)
        if slot and parts[2:] == ["console"]:
            self._send(200, console_text(slot["name"]), "text/plain; charset=utf-8")
            return
        if slot and parts[2:] == ["status"]:
            self._send(200, slot_status(slot), "text/plain; charset=utf-8")
            return
        self._send(404, "not found", "text/plain")

    def do_POST(self):
        parts = self._parts()
        slot = self._slot_from(parts)
        if not slot or len(parts) != 3:
            self._send(404, "not found", "text/plain")
            return
        origin = self.headers.get_all("Origin", [])
        host = self.headers["Host"].lower()
        if (self.headers.get("Sec-Fetch-Site") == "cross-site" or
                (origin and (len(origin) != 1 or origin[0].lower() not in (f"http://{host}", f"https://{host}")))):
            self.send_error(403)
            return
        form = self._form()
        if form is None:
            return
        action = parts[2]
        if action == "settings":
            name = slot["name"]
            with slot_lock(name):
                if name in STARTING or session_running(name):
                    self._send(409, "slot busy", "text/plain")
                    return
                directory, errors = assemble(slot, form)
            if directory is None:
                self._send(400, "invalid settings: " + ", ".join(sorted(set(errors))), "text/plain")
            else:
                self._send(303, "", location="/")
            return
        if action == "stop":
            if do_stop(slot):
                self._send(200, "stopped", "text/plain")
            else:
                self._send(409, "slot busy or stop failed", "text/plain")
            return
        if action == "start":
            ok, why = do_start(slot, form)
            self._send(202 if ok else 400, "accepted" if ok else why, "text/plain")
            return
        self._send(404, "not found", "text/plain")


def bind_address(value):
    try:
        ipaddress.ip_address(value)
    except ValueError as exc:
        raise SystemExit("WEB_BIND must be an IP address, not %r" % value) from exc
    return value


class WebServer(ThreadingHTTPServer):
    request_queue_size = 64

    def __init__(self, address, port, *, allowed_networks="", allowed_hosts="", max_clients=64, timeout=15):
        ip = ipaddress.ip_address(bind_address(address))
        if not 1 <= max_clients <= 256 or not 1 <= timeout <= 120 or not 0 <= port <= 65535:
            raise ValueError("invalid HTTP port, timeout or client limit")
        self.address_family = socket.AF_INET6 if ip.version == 6 else socket.AF_INET
        self.networks = tuple(ipaddress.ip_network(part.strip()) for part in allowed_networks.split(",") if part.strip())
        if not ip.is_loopback and not self.networks:
            raise ValueError("set WEB_ALLOWED_NETWORKS before binding a non-loopback address")
        self.hosts = {part.strip().lower() for part in allowed_hosts.split(",") if part.strip()}
        self.clients = threading.BoundedSemaphore(max_clients)
        self.client_timeout = timeout
        self.active = {}
        self.active_lock = threading.Lock()
        super().__init__((address, port), Handler)

    def server_bind(self):
        if self.address_family == socket.AF_INET6:
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        super().server_bind()

    def verify_request(self, request, client_address):
        client = ipaddress.ip_address(client_address[0])
        if not self.networks:
            return client.is_loopback
        return any(client in network for network in self.networks)

    def accepts_host(self, host, local_address):
        if not re.fullmatch(r"(?:[a-zA-Z0-9.-]+|\[[a-fA-F0-9:.]+\])(?::[0-9]{1,5})?", host):
            return False
        try:
            authority = urlsplit("//" + host)
            if authority.port == 0:
                return False
        except ValueError:
            return False
        return (authority.hostname == local_address or authority.hostname in self.hosts or
                (authority.hostname == "localhost" and ipaddress.ip_address(local_address).is_loopback))

    def process_request(self, request, client_address):
        if not self.clients.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            request.settimeout(self.client_timeout)
            with self.active_lock:
                self.active[request] = time.monotonic() + 2 * self.client_timeout
            super().process_request(request, client_address)
        except Exception:
            with self.active_lock:
                self.active.pop(request, None)
            self.clients.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            with self.active_lock:
                self.active.pop(request, None)
            self.clients.release()

    def service_actions(self):
        now = time.monotonic()
        with self.active_lock:
            expired = [request for request, deadline in self.active.items() if deadline <= now]
        for request in expired:
            try:
                request.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def serve():
    try:
        with WebServer(BIND, PORT, allowed_networks=ALLOWED_NETWORKS,
                       allowed_hosts=ALLOWED_HOSTS, max_clients=MAX_CLIENTS, timeout=REQUEST_TIMEOUT) as httpd:
            httpd.serve_forever()
    except (OSError, ValueError) as exc:
        raise SystemExit(f"Cannot start web listener: {exc}") from exc


def main(argv):
    if len(argv) >= 2 and argv[1] == "--idle-once":
        import urllib.request
        try:
            snapshot = urllib.request.urlopen(SNAPSHOT_URL, timeout=5).read().decode("utf-8")
        except OSError:
            return 0
        for name in idle_pass(snapshot):
            print(name)
        return 0
    if len(argv) >= 2 and argv[1] == "--serve":
        serve()
        return 0
    print("usage: zserv_web.py --serve | --idle-once")
    return 2


if __name__ == "__main__":
    raise SystemExit(main(__import__("sys").argv))


