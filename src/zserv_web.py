#!/usr/bin/env python3
"""Public page for a fixed set of ZDaemon slots.

The administrator drops one file per slot in web-cfg/slots/. The page lists
those slots and nothing from cfg/. A start writes cfg and rsp under
run/web/<slot>/ and asks zserv_manager.sh to fetch wads for that directory.
The permanent-server daemon keeps watching cfg/ only, so it never adopts a
web slot and never brings one back after a reboot.

Captcha: an arithmetic challenge is issued by this process. Start is refused
unless the answer matches a still-fresh token, and that token is spent by
the request. Stop and the console do not ask.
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

from zserv_dmflags import GAME_MODES, MASK_NAMES, MAX_MASK, OPTIONS, PRESETS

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

# Validated operator defaults. Only MASK_NAMES may be overridden by a request.
TEMPLATE_FIELDS = {
    "maxclients": ("int", 1, 100),
    "maxplayers": ("int", 1, 100),
    "minplayers": ("int", 0, 100),
    "removebotswhenhumans": ("int", 0, 1),
    "sv_gravity": ("int", 0, 1600),
    "sv_aircontrol": ("float", 0.0, 1.0),
    "skill": ("int", 0, 4),
    **dict.fromkeys(MASK_NAMES, ("mask",)),
    "gametype": ("enum", GAME_MODES),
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
    "wad_downloads": ("int", 0, 1),
    "password": ("str", 64),
    "join_password": ("str", 64),
    "motd": ("str", 400),
    "optional_wads": ("wads", 16),
}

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
    if "gametype" in out:
        out["gametype"] = check_value(TEMPLATE_FIELDS["gametype"], out["gametype"])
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
    defaults = {**dict.fromkeys(MASK_NAMES, "0"), "gametype": "0", "__iwad__": "freedoom2.wad", "__pwads__": ""}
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
            if len(parts) == 2:
                key, value = parts
                if key in TEMPLATE_FIELDS:
                    defaults[key] = value.strip().strip('"')
                elif key in ("iwad", "pwads"):
                    defaults[f"__{key}__"] = value.strip().strip('"')
    defaults["__maps__"] = maps or ["map01"]
    return defaults


def slot_defaults(slot, defaults):
    return {**defaults, "gametype": slot.get("gametype", defaults["gametype"])}


def check_value(kind, raw):
    raw = "" if raw is None else str(raw)
    if "\n" in raw or "\r" in raw or "\x00" in raw:
        raise ValueError("newline")
    if kind[0] == "mask":
        if not re.fullmatch(r"[0-9]{1,10}", raw) or int(raw) > MAX_MASK:
            raise ValueError("invalid unsigned 32-bit mask")
        return str(int(raw))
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


def fields_from_body(slot, form):
    """Accept only masks from a request, using operator settings for the rest."""
    defaults = slot_defaults(slot, template_defaults())
    saved = saved_masks(slot, defaults)
    values = {}
    errors = []
    for key, kind in TEMPLATE_FIELDS.items():
        if key in MASK_NAMES:
            raw = one(form, key, saved[key])
        elif key in defaults:
            raw = defaults[key]
        else:
            continue
        try:
            values[key] = check_value(kind, raw)
        except (ValueError, TypeError):
            errors.append(key)
    if "maxplayers" in values and "maxclients" in values and int(values["maxplayers"]) > int(values["maxclients"]):
        errors.append("maxplayers")
    maps = []
    for item in defaults["__maps__"]:
        item = item.strip().lower()
        if not MAP_RE.fullmatch(item) or len(maps) >= 128:
            errors.append("addmap")
        elif item not in maps:
            maps.append(item)
    if not maps:
        errors.append("addmap")
        maps = ["map01"]
    iwad = wad_name(defaults["__iwad__"])
    if not iwad:
        errors.append("iwad")
    pwads = []
    for item in defaults["__pwads__"].split():
        got = wad_name(item)
        if item.strip() and not got:
            errors.append("pwad")
            continue
        if got and got != iwad and got not in pwads:
            pwads.append(got)
    if len(pwads) > 16 or iwad in values.get("optional_wads", "").split():
        errors.append("pwad")
    return values, maps, iwad, pwads, errors


def cfg_quote(value):
    return '"' + value.replace("\\", "\\\\").replace('"', "") + '"'


def build_cfg(slot, values, maps):
    lines = [
        "// assembled for %s" % slot["name"],
        "hostname %s" % cfg_quote(slot["hostname"]),
    ]
    # Emit the masks last among cvars so individual template options cannot
    # accidentally reset a bit selected in the editor.
    for key in [key for key in values if key not in MASK_NAMES] + list(MASK_NAMES):
        value = values[key]
        if key in MASK_NAMES and int(value) > MAX_MASK // 2:
            # ZDaemon parses these cvars as signed 32-bit integers.
            value = str(int(value) - (MAX_MASK + 1))
        elif TEMPLATE_FIELDS[key][0] in ("str", "wads"):
            lines.append("%s %s" % (key, cfg_quote(value)))
            continue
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
    values, maps, iwad, pwads, errors = fields_from_body(slot, form)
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
        directory, errors = assemble(slot, form)
        if directory is None:
            return False, "invalid settings: " + ", ".join(sorted(set(errors)))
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


def saved_masks(slot, defaults):
    """Seed the editor with the last assembled masks or the template defaults."""
    values = {name: defaults[name] for name in MASK_NAMES}
    path = os.path.join(WEB_RUN, slot["name"], slot["name"] + ".cfg")
    if os.path.isfile(path):
        with open(path, encoding="utf-8") as fh:
            for raw in fh:
                parts = raw.split("//", 1)[0].strip().split(None, 1)
                if len(parts) == 2 and parts[0] in values:
                    value = parts[1].strip('"')
                    if re.fullmatch(r"-[0-9]{1,10}", value) and -(1 << 31) <= int(value) < 0:
                        value = str(int(value) & MAX_MASK)
                    values[parts[0]] = value
    return values


def esc(text):
    return html.escape(str(text), quote=True)


def flag_editor(slot_name, defaults, masks):
    try:
        mode, group = GAME_MODES[int(defaults["gametype"])]
    except (ValueError, KeyError):
        mode, group = "Invalid game mode", None
    numbers, advanced = [], []
    for name, options in zip(MASK_NAMES, OPTIONS):
        try:
            mask = int(check_value(("mask",), masks[name]))
        except ValueError:
            mask = 0
        numbers.append(f'<label>{name} <input name="{name}" data-mask="{name}" '
                       f'inputmode="numeric" pattern="[0-9]{{1,10}}" maxlength="10" '
                       f'value="{esc(masks[name])}" required></label>')
        checks = []
        for bit, cvar, label in options:
            value = 1 << bit
            checked = " checked" if mask & value else ""
            checks.append(f'<label><input type="checkbox" data-flag="{name}" value="{value}"{checked}> '
                          f'{esc(label)} <small>({cvar}: {value})</small></label>')
        advanced.append(f'<fieldset><legend>{name}</legend>'
                        f'<div class="flag-options">{"".join(checks)}</div></fieldset>')
    presets = PRESETS.get(group, {})
    if presets:
        options = [f'<option value="{",".join(map(str, values))}">{esc(label)}</option>'
                   for label, values in presets.items()]
        quick = '<label>Preset <select data-preset><option value="">Custom</option>' + "".join(options) + '</select></label>'
    else:
        quick = '<p>Set the masks manually for this game mode.</p>'
    mode_label = f"{mode} ({group})" if group else mode
    prefix = f"flags-{esc(slot_name)}"
    return (f'<p>Mode: {esc(mode_label)}</p>{quick}'
            '<p>Enter three unsigned decimal masks between 0 and 4294967295.</p>'
            f'<div class="fields">{"".join(numbers)}</div>'
            '<div class="flag-tabs" role="tablist" aria-label="Flag editor">'
            f'<button type="button" role="tab" id="{prefix}-basic-tab" '
            f'aria-controls="{prefix}-basic" aria-selected="true">Basic</button>'
            f'<button type="button" role="tab" id="{prefix}-advanced-tab" '
            f'aria-controls="{prefix}-advanced" aria-selected="false" tabindex="-1">Advanced</button></div>'
            f'<div role="tabpanel" id="{prefix}-basic" aria-labelledby="{prefix}-basic-tab">'
            '<p>Open Advanced to edit individual bits. Start uses the current masks.</p></div>'
            f'<div class="advanced" role="tabpanel" id="{prefix}-advanced" '
            f'aria-labelledby="{prefix}-advanced-tab" hidden>{"".join(advanced)}</div>')


def page_html():
    cards = []
    slots = list_slots()
    defaults = template_defaults() if slots else {}
    for slot in slots:
        token, left, right = issue_captcha(slot["name"])
        status = slot_status(slot)
        cards.append(CARD % (
            esc(slot["name"]), esc(slot["name"]), esc(slot["hostname"]), slot["port"], esc(status),
            esc(slot["name"]), esc(slot["name"]),
            flag_editor(slot["name"], slot_defaults(slot, defaults), saved_masks(slot, defaults)),
            left, right, esc(token),
        ))
    body = "\n".join(cards) or "<p>No slots. The administrator adds a file under web-cfg/slots/.</p>"
    return PAGE.replace("<!-- SLOT_CARDS -->", body, 1)


CARD = """
<section class="slot" data-slot="%s">
  <h2>%s</h2>
  <p>Launcher name: %s · port %d · <span class="status">%s</span></p>
  <button type="button" class="open-console">Console</button>
  <form method="post" action="/slot/%s/stop" class="inline">
    <button type="submit">Stop</button>
  </form>
  <form method="post" action="/slot/%s/start" class="start">
    %s
    <p class="captcha" data-captcha>
      What is %d + %d?
      <input name="captcha_answer" inputmode="numeric" required>
      <input type="hidden" name="captcha_token" value="%s">
    </p>
    <button type="submit">Start</button>
  </form>
  <dialog class="console">
    <pre data-console></pre>
    <button type="button" class="close">Close</button>
  </dialog>
</section>
"""

PAGE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>zserv slots</title>
<style>
body { font-family: sans-serif; margin: clamp(0.75rem, 4vw, 2rem); }
.slot { border: 1px solid #ccc; padding: 1rem; margin-bottom: 1rem; max-width: 48rem; }
.inline { display: inline; }
.captcha { display: inline; }
.fields { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 9rem), 1fr)); gap: 0.75rem; }
.fields input { display: block; box-sizing: border-box; width: 100%; max-width: 13rem; }
.flag-tabs { margin-block: 0.75rem; }
.flag-tabs [aria-selected="true"] { font-weight: bold; }
.advanced fieldset { margin-block: 0.5rem; min-inline-size: 0; }
.flag-options { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 17rem), 1fr)); gap: 0.35rem 0.75rem; }
.advanced small { overflow-wrap: anywhere; }
dialog { max-width: 40rem; }
</style></head><body>
<h1>Slots</h1>
<!-- SLOT_CARDS -->
<script>
function initializeFlags(form) {
  var numbers = Array.from(form.querySelectorAll('[data-mask]'));
  var boxes = Array.from(form.querySelectorAll('[data-flag]'));
  var presets = form.querySelector('[data-preset]');
  var tabs = Array.from(form.querySelectorAll('[role="tab"]'));

  function activateTab(selected) {
    tabs.forEach(function (tab) {
      var active = tab === selected;
      tab.setAttribute('aria-selected', String(active));
      tab.tabIndex = active ? 0 : -1;
      document.getElementById(tab.getAttribute('aria-controls')).hidden = !active;
    });
  }

  tabs.forEach(function (tab, index) {
    tab.addEventListener('click', function () { activateTab(tab); });
    tab.addEventListener('keydown', function (event) {
      var next;
      if (event.key === 'Home') next = 0;
      else if (event.key === 'End') next = tabs.length - 1;
      else if (event.key === 'ArrowLeft') next = (index + tabs.length - 1) % tabs.length;
      else if (event.key === 'ArrowRight') next = (index + 1) % tabs.length;
      else return;
      event.preventDefault();
      activateTab(tabs[next]);
      tabs[next].focus();
    });
  });

  function sync() {
    var masks = numbers.map(function (field) {
      var value = Number(field.value);
      var valid = /^[0-9]{1,10}$/.test(field.value) && value <= 4294967295;
      field.setCustomValidity(valid ? '' : 'Enter a decimal number from 0 to 4294967295.');
      boxes.filter(function (box) { return box.dataset.flag === field.name; }).forEach(function (box) {
        box.disabled = !valid;
        box.indeterminate = !valid;
        box.checked = valid && (value & Number(box.value)) !== 0;
      });
      return valid ? value : null;
    });
    if (presets) {
      var signature = masks.join(',');
      presets.value = Array.from(presets.options).some(function (option) {
        return option.value === signature;
      }) ? signature : '';
    }
  }

  numbers.forEach(function (field) { field.addEventListener('input', sync); });
  boxes.forEach(function (box) {
    box.addEventListener('change', function () {
      var field = form.elements.namedItem(box.dataset.flag);
      var mask = Number(field.value);
      var bit = Number(box.value);
      // Normalize JS signed bitwise results; change only this one bit.
      field.value = (box.checked ? mask | bit : mask & ~bit) >>> 0;
      sync();
    });
  });
  if (presets) {
    presets.addEventListener('change', function () {
      if (!presets.value) return;
      presets.value.split(',').forEach(function (value, index) { numbers[index].value = value; });
      sync();
    });
  }
  sync();
}

document.querySelectorAll('.slot').forEach(function (card) {
  var slot = card.dataset.slot;
  var form = card.querySelector('.start');
  initializeFlags(form);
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
  form.addEventListener('submit', function () {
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

    def _send(self, code, body, content_type="text/html; charset=utf-8"):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        # Chromium suppresses the form POST Origin under no-referrer. Keep
        # the same-origin form origin available to the CSRF check.
        self.send_header("Referrer-Policy", "same-origin")
        self.send_header("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; "
                         "style-src 'unsafe-inline'; connect-src 'self'; form-action 'self'; "
                         "base-uri 'none'; frame-ancestors 'none'")
        self.send_header("Connection", "close")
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


