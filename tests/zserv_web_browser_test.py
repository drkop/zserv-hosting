#!/usr/bin/env python3
"""Run the actual DMFLAGS UI in Chromium via the local WebDriver protocol."""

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

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

import zserv_web as web  # noqa: E402


def browser_checks(driver, session, page):
    driver(f"/session/{session}/url", {"url": page})
    execute = f"/session/{session}/execute/sync"
    result = driver(execute, {"args": [], "script": r"""
const passed = [];
const check = (condition, message) => {
    if (!condition) throw new Error(message);
    passed.push(message);
};
const select = name => document.querySelector(`[data-slot="${name}"]`);
const form = name => select(name).querySelector('form.start');
const numbers = form => Array.from(form.querySelectorAll('[data-mask]'));
const flags = (form, mask, bit) => form.querySelector(`[data-flag="${mask}"][value="${bit}"]`);
const preset = (form, label) => {
    const list = form.querySelector('[data-preset]');
    const option = Array.from(list.options).find(option => option.text === label);
    list.value = option.value;
    list.dispatchEvent(new Event('change', {bubbles: true}));
};
const edit = (field, value) => {
    field.value = value;
    field.dispatchEvent(new Event('input', {bubbles: true}));
};
const pvp = form('pvp');
const [a, b, c] = numbers(pvp);
const list = pvp.querySelector('[data-preset]');
const panel = document.getElementById('flags-pvp-advanced');
check([a, b, c, list].every(control => control.offsetWidth > 0), 'Masks and presets are visible on the card');
check(panel.hidden && panel.offsetWidth === 0, 'Checkboxes are hidden by default');
check(!Array.from(select('pvp').querySelectorAll('button')).some(button => button.textContent === 'Save'),
      'There is no Save button');
const groups = Array.from(panel.querySelectorAll('fieldset'));
check(groups.length === 3 && groups.every((group, index) => {
    const name = [a, b, c][index].name;
    const boxes = Array.from(group.querySelectorAll('[data-flag]'));
    return group.querySelector('legend').textContent === name && boxes.length === [31, 31, 8][index]
        && boxes.every(box => box.dataset.flag === name);
}), 'Advanced separates all options into the three masks');
const advanced = pvp.querySelector('[aria-controls="flags-pvp-advanced"]');
advanced.click();
check(advanced.getAttribute('aria-selected') === 'true' && panel.offsetWidth > 0,
      'Advanced opens the flag panels');
check([a, b, c, list].every(control => control.offsetWidth > 0), 'Masks and presets remain visible on Advanced');
advanced.dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowLeft'}));
check(document.activeElement.id === 'flags-pvp-basic-tab' && panel.hidden,
      'Tab keyboard navigation returns to Basic');
const jump = flags(pvp, 'dmflags', 1 << 16);
const keys = flags(pvp, 'dmflags', 1 << 30);
const country = flags(pvp, 'dmflags2', 32768);
const display = flags(pvp, 'dmflags3', 128);
edit(a, String((2 ** 31) + (1 << 16)));
edit(b, '32768');
edit(c, '128');
advanced.click();
check(jump.checked && country.checked && display.checked, 'Edits on Basic update all three Advanced groups');
jump.click();
country.click();
display.click();
check(Number(a.value) === 2 ** 31 && b.value === '0' && c.value === '0',
      'Checkboxes update all masks and preserve unknown high bits');
edit(a, '4294967295');
keys.click();
check(Number(a.value) === 4294967295 - (1 << 30), 'All-ones mask stays unsigned');
edit(a, '4294967296');
check(!a.checkValidity() && keys.disabled && keys.indeterminate, 'Invalid numeric input disables affected checkboxes');
const captcha = pvp.querySelector('[name=captcha_answer]');
captcha.value = '1';
let submitted = false;
pvp.addEventListener('submit', () => { submitted = true; }, {once: true});
pvp.requestSubmit();
check(!submitted, 'An out-of-range mask blocks Start');
preset(pvp, 'OS');
check(keys.checked && a.checkValidity(), 'OS enables multi-key bindings and supplies valid values');
preset(pvp, 'OS Strict');
check(!keys.checked, 'OS Strict clears the multi-key bit');
preset(pvp, 'NS');
check(jump.checked, 'NS disables jumping');
preset(pvp, 'NS Plus');
check(!jump.checked && b.value === '131072' && c.value === '0', 'NS Plus allows jumping and replaces all masks');
jump.click();
check(pvp.querySelector('[data-preset]').selectedOptions[0].text === 'NS', 'Manual edit selects a matching preset');
keys.click();
check(pvp.querySelector('[data-preset]').value === '', 'Unmatched masks become Custom');
const pve = form('pve');
check(!form('team').querySelector('[data-preset]'), 'Team has manual controls only');
check(pve.querySelector('[data-preset]').textContent.includes('Pain'), 'PvE exposes its own presets');
preset(pve, 'Easy');
check(flags(pve, 'dmflags2', 16).checked && flags(pve, 'dmflags2', 32).checked,
      'Easy adds spawn protection and a shotgun start');
preset(pve, 'Normal');
check(!flags(pve, 'dmflags', 1 << 15).checked && !flags(pve, 'dmflags2', 128).checked,
      'Normal restores the baseline PvE masks');
preset(pve, 'Pain');
check(flags(pve, 'dmflags', 1 << 15).checked && flags(pve, 'dmflags2', 128).checked
      && flags(pve, 'dmflags2', 256).checked, 'Pain enables fast, strong and damaging monsters');
check(pvp.querySelector('[data-preset]').value === '', 'Changing PvE does not affect the PvP slot');
preset(pvp, 'OS Strict');
edit(a, String(Number(a.value) + 2 ** 31));
edit(b, '32768');
edit(c, '0');
display.click();
document.getElementById('flags-pvp-basic-tab').click();
check(c.value === '128' && panel.hidden, 'Returning to Basic keeps the edited mask');
return passed;
"""})
    for label in result:
        print(f"ok  {label}")


def main():
    with tempfile.TemporaryDirectory(prefix="zserv-browser-") as temp:
        base = Path(temp)
        web.WEB_CFG = str(base / "web-cfg")
        web.WEB_RUN = str(base / "run")
        web.INSTALL_DIR = str(base)
        web.WADDIR = str(base / "wads")
        web.ZSERV_BIN = str(base / "bin/zserv")
        shutil.copytree(ROOT / "templates/web", web.WEB_CFG)
        slots = Path(web.WEB_CFG) / "slots"
        slots.mkdir()
        for offset, (name, mode) in enumerate((("pvp", 9), ("pve", 2), ("team", 3))):
            (slots / name).write_text(f"port = {11666 + offset}\ngametype = {mode}\n")
        with web.WebServer("127.0.0.1", 0) as server, socket.socket() as available:
            available.bind(("127.0.0.1", 0))
            port = available.getsockname()[1]
            available.close()
            httpd = threading.Thread(target=server.serve_forever, daemon=True)
            httpd.start()
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

            def driver(path, data=None, method=None):
                request = urllib.request.Request(f"http://127.0.0.1:{port}{path}",
                                                 data=None if data is None else json.dumps(data).encode(),
                                                 headers={"Content-Type": "application/json"}, method=method)
                try:
                    with opener.open(request, timeout=15) as response:
                        return json.load(response)["value"]
                except urllib.error.HTTPError as error:
                    with error:
                        detail = json.load(error)["value"]
                    raise RuntimeError(detail.get("message", detail)) from error

            session = None
            child = subprocess.Popen(["chromedriver", f"--port={port}"], stdout=subprocess.DEVNULL)
            try:
                for _ in range(50):
                    try:
                        if driver("/status")["ready"]:
                            break
                    except OSError:
                        time.sleep(0.1)
                else:
                    raise RuntimeError("ChromeDriver failed to start")
                args = ["--headless", "--disable-dev-shm-usage", "--no-proxy-server"]
                if os.geteuid() == 0:
                    args.append("--no-sandbox")
                session = driver("/session", {"capabilities": {"alwaysMatch": {
                    "browserName": "chrome", "goog:chromeOptions": {"args": args},
                }}})["sessionId"]
                page = f"http://127.0.0.1:{server.server_port}/"
                browser_checks(driver, session, page)
                execute = f"/session/{session}/execute/sync"
                if Path(web.WEB_RUN, "pvp").exists():
                    raise AssertionError("editing masks created runtime files before Start")
                print("ok  Editing the masks does not write runtime files before Start")
                driver(execute, {"args": [], "script": r"""
const form = document.querySelector('[data-slot="pvp"] form.start');
const question = form.querySelector('[data-captcha]');
const [, left, right] = question.textContent.match(/What is (\d+) \+ (\d+)/);
form.elements.namedItem('captcha_answer').value = Number(left) + Number(right);
form.querySelector('button[type=submit]').click();
"""})
                cfg = Path(web.WEB_RUN) / "pvp/pvp.cfg"
                for _ in range(50):
                    if driver(execute, {"args": [], "script": "return document.body.innerText.trim();"}) == "accepted":
                        break
                    time.sleep(0.1)
                else:
                    state = driver(execute, {"args": [], "script": """
return [location.href, document.body.innerText,
        Array.from(document.querySelectorAll('input:invalid')).map(field => [field.name, field.validationMessage])];
"""})
                    raise AssertionError(f"browser Start was not accepted: {state}")
                os_strict = web.PRESETS["PvP"]["OS Strict"][0]
                masks = [os_strict | (1 << 31), 32768, 128]
                expected = {f"dmflags {os_strict - (1 << 31)}", "dmflags2 32768", "dmflags3 128"}
                if not cfg.is_file() or not expected <= set(cfg.read_text().splitlines()):
                    raise AssertionError("browser Start did not submit all current masks")
                print("ok  Start writes the current masks from the browser, including the high bit")
                for _ in range(50):
                    if web.read_note("pvp") == "zserv binary missing" and "pvp" not in web.STARTING:
                        break
                    time.sleep(0.1)
                else:
                    raise AssertionError(f"manager did not finish the start attempt: {web.read_note('pvp')}")
                driver(f"/session/{session}/url", {"url": page})
                values, selected = driver(execute, {"args": [], "script": """
const card = document.querySelector('[data-slot=pvp]');
return [Array.from(card.querySelectorAll('[data-mask]'), field => field.value),
        card.querySelector('[data-preset]').selectedOptions[0].text];
"""})
                if values != list(map(str, masks)) or selected != "Custom":
                    raise AssertionError("slot page did not reload the last submitted masks as Custom")
                print("ok  The slot page reopens with the last submitted masks")
            finally:
                try:
                    if session:
                        driver(f"/session/{session}", method="DELETE")
                finally:
                    child.terminate()
                    child.wait(timeout=10)
                    server.shutdown()
                    httpd.join()


if __name__ == "__main__":
    main()