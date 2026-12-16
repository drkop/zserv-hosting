# Web slots: checkout setup

Run the experimental slot page from a checkout alongside the core manager. Use a private network or loopback: this HTTP interface has shared slots, an arithmetic challenge for Start, and no user accounts.

## Set up one slot

From the checkout root, as the user who runs the manager:

```bash
./src/zserv_manager_install.sh
base="${INSTALL_DIR:-$HOME/zserv-hosting}"
userbin="${USERBIN:-$HOME/bin}"
install -m 644 src/zserv_web.py src/zserv_dmflags.py "$userbin/"
install -d "$base/web-cfg/slots"
install -m 644 templates/web/template.cfg "$base/web-cfg/template.cfg"
install -m 644 examples/web/slot1 "$base/web-cfg/slots/slot1"
```

Each regular file in `web-cfg/slots/` defines one card. Edit its `port` and `hostname`; give each slot a free TCP/UDP port. If you set `name`, match the filename. Use letters, digits, `.`, `_` and `-` and start the filename with a letter or digit. Stop a slot before removing its definition.

Set the slot's `gametype` for a per-slot mode, or omit it to use the template's `gametype`. In `web-cfg/template.cfg`, set the `iwad`, the space-separated `pwads`, the map rotation and the other operator settings. The default IWAD is `freedoom2.wad`. Only the three DM masks are editable from the page. Generated `.cfg` and `.rsp` files live in `run/web/<name>/` alongside the slot state.

When deploying the editor to an existing installation, copy both Python files together. Keep the existing slot definitions, and put the IWAD and any PWADs you want to use in the operator template before restarting the daemon.

## Start the listener

```bash
WEB=1 "$userbin/zserv_manager.sh" daemon restart
```

Open `http://127.0.0.1:8092/`. Set the options in the manager's configuration block or supply them in the environment. If cron starts your daemon, give its startup jobs the same settings. See `logs/web.log` for listener errors.

For remote access on a private interface, replace both addresses with your host and trusted peer:

```bash
WEB=1 WEB_BIND=192.0.2.10 WEB_ALLOWED_NETWORKS=192.0.2.25/32 \
  "$userbin/zserv_manager.sh" daemon restart
```

Use `0.0.0.0` or `::` to listen on all IPv4 or IPv6 interfaces, respectively. On a non-loopback listener, configure the peer IPs or CIDRs and restrict the port at the firewall. If using a trusted external HTTPS proxy, allow its backend IP, preserve the browser's `Host` header, and add its hostname to `WEB_ALLOWED_HOSTS`. Put the page at the root of that hostname. Use an access policy on the proxy too: every proxied request arrives from the proxy's IP.

| Setting | Default |
| --- | --- |
| `WEB` | `0`; set to `1` for the daemon to run the page |
| `WEB_CFG`, `WEBDIR` | `web-cfg/` and `run/web/` under `INSTALL_DIR` |
| `WEB_BIND`, `WEB_PORT` | `127.0.0.1`, `8092` |
| `WEB_ALLOWED_NETWORKS` | loopback peers only; set a comma-separated list for a network bind |
| `WEB_ALLOWED_HOSTS` | local destination IP or `localhost` on loopback; add DNS names as a comma-separated list |
| `WEB_TIMEOUT`, `WEB_MAX_CLIENTS` | `15` seconds of inactivity, `64` simultaneous HTTP connections |
| `WEB_CAPTCHA_TTL` | `300` seconds |

## Use a slot

Edit `dmflags`, `dmflags2` and `dmflags3` directly on the slot card as unsigned decimal masks (`0` through `4294967295`), or choose a preset to set all three. Open **Advanced** for the checkboxes, grouped by mask. Editing a number updates its checkboxes immediately; toggling a checkbox updates only that bit and preserves unlisted bits.

Answer the question on the card and click **Start** to apply the current masks. Edits stay on the page until you submit them with **Start**. Return to the slot page to check startup progress; the fields show the last submitted masks used to build the slot configuration, or the template defaults for a new slot.

| Slot mode | Presets |
| --- | --- |
| PvP: Deathmatch or Duel | OS, OS Strict, NS, NS Plus |
| PvE: Coop or Survival | Easy, Normal, Pain |
| Team: TDM, CTF, DDOM or KOTH | Manual masks only |

The presets are web profiles based on the [ZDaemon DMFLAGS calculator](https://www.zdaemon.org/?CMD=info&NAME=dmflags), not official profiles with the same names. OS Strict clears `sv_multikeybinds`, which stops engine aliases and bindings from triggering multiple keys at the same time. It is not a blanket ban on client scripts, external macros, or normal key bindings. NS disallows jumping; NS Plus allows it. PvE profiles change DM flags only: Easy adds spawn protection and a shotgun start to Normal; Pain adds fast monsters, double monster health and double monster damage. `skill` remains an operator setting. Individual flags apply in the game modes supported by ZDaemon.

Click **Stop** to end the session once startup has finished. Use **Console** to see up to 20 lines after basic redaction. Restrict access to trusted clients; the filter cannot guarantee that all sensitive console text is removed. Stop idle slots manually. See the [decision log](web-decisions.md) for the watcher and release plans.