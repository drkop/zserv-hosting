# Web slot decisions

Implementation decisions and verification status. For setup, use the [web development guide](web-development.md).

## W1. Public page
Decided: no login. The number of slots on the page is the number of files the administrator put in place.
The code must: show only those slots.
The code must not: offer the permanent servers under cfg/.
Status: implemented in [`src/zserv_web.py`](../src/zserv_web.py) (`page_html`, `list_slots`).

## W2. The administrator sets the name and the port
Decided: the directory name, the launcher name (hostname) and the port live in web-cfg/slots/ and are read-only on the form.
The code must: fill the port and hostname from the slot file when it builds the config.
The code must not: take the directory name, hostname or port from the request.
Status: implemented (`fields_from_body`, `build_cfg`, `build_rsp`).

## W3. DM mask editor
Decided: expose only the three DM masks on the slot card. The operator sets game mode, WADs, maps and other settings in the installed template and slot definition. Numeric inputs and grouped Advanced checkboxes reflect each other immediately; apply preset lists for PvP and PvE, with manual masks for team play. Submit the current masks with Start.
Status: implemented in `fields_from_body`, `flag_editor` and [`src/zserv_dmflags.py`](../src/zserv_dmflags.py), with operator defaults in [`templates/web/template.cfg`](../templates/web/template.cfg). The OS Strict profile can enforce the engine's multi-key binding restriction, not a general client-script ban.

## W4. Start and stop
Decided: the user starts and stops the slot. Start returns at once, and the card then shows the wad fetch or the refusal. Starting a slot that is already up does not open a second session.
The code must: save and assemble cfg and rsp under `run/web/<slot>/`, and call the manager only for a configured name.
Status: implemented in [`src/zserv_manager.sh`](../src/zserv_manager.sh) (`web_start`, `web_stop`) and `src/zserv_web.py` (`do_start`, `do_stop`).

## W5. Captcha on start
Decided: a captcha is visible on the slot card, next to Start. Nothing is started until the server has accepted the answer. The mark is single-use and short-lived. The next start shows a new captcha. Stop and the console do not ask. A restart is a start and also asks.
The code must: check the mark on the server. Reject a start with no fresh mark. Spend the mark on that request.
The code must not: treat a captcha as passed when only the browser says so, and must not leave a reusable pass.
The challenge is an arithmetic question on the card, with no third-party widget. A picture or proof-of-work would mean editing this item.
Status: partial. The backend enforces expiry, slot binding and single use (`issue_captcha`, `captcha_ok`, `do_start`). Reload for a new question after submitting the form. Hiding the widget after server confirmation remains open. A restart is a separate Stop and Start.

## W6. One hour idle
Decided: a slot stops when it has had no live player for an hour. Bots and spectators do not count. The watcher reads a local server-status snapshot. A person joining starts the hour again. No answer from the poller does not stop the slot.
The code must: stop only that web slot.
The code must not: stop servers under cfg/.
Status: partial: `idle_pass` and `human_players` track observations within one process. `--idle-once` does not persist observations between invocations; automatic hourly shutdown needs a long-running watcher or persistent state.

## W7. Web slot files stay out of cfg/
Decided: keep the web template in `templates/web/` and the slot sample in `examples/web/`. Copy these to `web-cfg/` at deployment time. Keep live definitions and generated files under the installation directory, separate from `cfg/` and Git.
Status: implemented. A flat web-slot definition layout remains a separate design item; the current runtime uses `web-cfg/slots/<name>`.

## W8. Slot controls
Decided: the mask editor and Start and Stop actions are on the card. Show the last 20 lines of the session in a console dialog on the same page.
Status: implemented.

## W9. What the console hides
Decided: the source is the pane tail (tmux capture-pane or screen hardcopy), not the zserv log file. The last 20 lines after the filter are shown. A whole line is dropped when it contains rcon, password, pwd, email, banlist, http://, https://, a /home path or wads/. IPv4 and IPv6 are replaced. The port and the nicks stay.
The code must not: return the cfg, the command line, the daemon socket or the environment. The slot name on a console request has to be one from slots/.
Status: implemented as basic redaction (`console_text`, `redact_line`), not a security guarantee for public console access.

## W10. What a start is allowed to do
Decided: the page starts only slots from `web-cfg/slots/`. The request can supply the three numeric masks; the manager fetches operator-configured WADs at start time. One slot has at most one start in flight.
The code must not: accept a path in place of a slot name.
Status: implemented (`web_slot_dir`, `web_start`, `launch_slot`, `SLOT_LOCKS`). The manager fetches WADs for the web slot's generated configuration and owns the session.

## W11. HTTP listener and network boundary
Decided: the daemon can run the Python HTTP listener directly. The administrator chooses a literal bind address; loopback is the default. A non-loopback bind requires an explicit list of permitted peer networks. Bind address, peer policy and accepted HTTP hostnames are separate settings.
The code must: check the TCP peer, not a forwarded header; bound concurrent connections, request body size and connection lifetime; reject malformed requests before mutating a slot. Keep web sessions in their own multiplexer namespace.
Status: implemented (`WebServer`, `Handler`, `web_main`, `web_page_start`). Regression checks: [`tests/zserv_web_test.py`](../tests/zserv_web_test.py). Restrict the listener to trusted peers.

## W12. Core-only release

Decided: keep the web application, web templates, web examples and web tests in the checkout. Publish core manager assets and the cooperative server sample with stable filenames for the installer and updater. Fetch game WADs at runtime; do not include them in the core release.

Status: implemented in [`scripts/package-release.sh`](../scripts/package-release.sh) and the [release workflow](../.github/workflows/release.yml). Decide on any web release after reviewing the deployment model and open items below.

## Open
- Simplify slot definitions if needed.
- Complete the idle watcher, captcha feedback and confirmation dialogs.
- Define authentication, abuse prevention, TLS and a safe console policy before considering Internet-facing deployment.
- Decide whether and how to ship the web application after the core structure is settled.
