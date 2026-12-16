# ZDaemon server reference

Notes kept next to this manager so later changes do not have to re-scrape the site. The upstream pages remain the authority if they disagree with this file.

- Server parameters, commands and variables (revised 1 Jan 2026): <https://www.zdaemon.org/?CMD=info&NAME=server>
- DMFLAGS calculator: <https://www.zdaemon.org/?CMD=info&NAME=dmflags>
- Sample `zserv.cfg` shipped in `zserv11029_linux26.tgz`: [zserv.cfg.upstream](zserv.cfg.upstream)
- GetWAD 2.9 (14 Sep 2023): <https://getwad.zdaemon.org/>

The Linux `zserv` binary is a 32-bit executable. Two instances must not share a working directory.

## Command line

Put the response file in `cfg/<name>/<name>.rsp`. The manager reads it and starts:

```text
zserv -waddir <wads> @<name>.rsp
```

Parameters that matter here:

| Parameter | Role |
| --- | --- |
| `@"<filename>"` | Read more arguments from a file |
| `-cfg "<filename>"` | Server config. The manager uses `<name>.cfg` |
| `-iwad "<filename>.wad"` | Game IWAD. Resolved inside `-waddir`. Write the name in lowercase: it has to match the file on disk |
| `-file "<filename>.wad" ...` | Extra PWADs, pk3, or patches. Lowercase, same as the file in `wads/` |
| `-waddir "<dirname>"` | Directory searched for wads (also the `WADDIR` environment variable) |
| `-port <number>` | UDP port. One port per server |
| `-log -clog -flog -wlog` | General, client, frag and weapon logs |
| `-warp <number>` | Start on that map instead of the map list |
| `-basedir "<pathname>"` | Where `zserv.cfg` and `bots.cfg` live. The manager uses `bin/` |
| `--version` / `-version` | Print version. On a 64-bit host without i386 libs the binary will not run; read `ZServ/x.y.z` with `strings` instead |

Other parameters on the upstream page: `+<CCMD>`, `+<CVAR>`, `--proto`, `-altdeath`, `-blockmap`, `-bots`, `-ctflog`, `-deathmatch`, `-dlog`, `-fast`, `-heapsize`, `-hlog`, `-ip`, `-klog`, `-lanbcast`, `-llog`, `-nbots`, `-noflathack`, `-nomonsters`, `-nomsgbox`, `-nostaticbots`, `-nowatchdog`, `-respawn`, `-skill`, `-timer`.

## Config file

`zserv.cfg` is a list of console commands. `set <cvar> <value>` assigns a variable. Strings with spaces need quotes. `//` comments a line. `addmap "map01"` builds the rotation. `add_cvaroverride <map> <cvar> <value>` changes a cvar for one map and restores it afterwards.

The copy in `docs/zserv.cfg.upstream` is the commented sample from the linux26 archive. Read that file for the per-variable notes. The groups are:

| Section | What it sets |
| --- | --- |
| Server information | `hostname`, `motd` (`<br>` is a newline), `website`, `email`, `master_advertise` (0 off, 1 master, 2 LAN, 3 both), `maxclients`, `maxplayers` (max 100, players must not exceed clients) |
| Empty server | `restartemptymap` (0 keep, 1 reset, 2 next map), `sleep_on_empty` (0 off, 1 sleep but keep the level timer, 2 sleep everything) |
| Wads | `optional_wads` (space-separated, no paths; a client may join without them, and this manager still downloads each name before the server starts), `setaltwads "a=b=c"` (checksum equivalents; one side must be loaded and the others must be findable), `auto_altwads` (clients may use FreeDoom instead of doom/doom2/tnt/plutonia; on by default) |
| Logs | `log_disposition` (0 keep, 1 move to `old-logs`, 2 delete), `log_publish`, `log_scores` |
| Security | `rcon_password` empty disables rcon, `sv_maxclientsperip`, `banlist_url`, `spam_window` / `spam_limit`, `sv_fakeplayerprotection` |
| Access | `password`, `join_password`, `acl` (invite-only nicks) |
| Bots | `minplayers`, `removebotswhenhumans`. `bots.cfg` must sit in the server directory or `-basedir` |
| Map rotation | `addmap`, `lobby` (map00 lobby mode), `sv_randmaps`, `sv_reshuffle` |
| Game type | `gametype`: 0 DM, 1 TDM, 2 coop, 3 CTF, 4 survival, 5 DDOM, 6 KOTH, 9 duel. Plus `timelimit`, `fraglimit`, `killlimit`, `teamscorelimit`, `overtime`, `warmup_timelimit` |
| Survival | `maxlives`, `survival_timed_spec_reset`, `sv_joinlimit` |
| Teams | `maxteams` 2..4, `maxplayersperteam` (`-1` automatic), `teamdamage` 0..1 |
| Skill and physics | `skill` 0..4, `sv_gravity` 0..1600, `sv_aircontrol` 0..1 (ZDoom default `0.00390625`, classic `0`) |
| DMFLAGS | Individual `sv_*` switches, or one `dmflags` / `dmflags2` / `dmflags3` sum. Decimal weights are in the sample and on the calculator page |
| Limited rcon | Up to 9 levels: `rcon_pwd_N` and `rcon_cmds_N` |
| Votes | `sv_vote_limit`, `sv_vote_timeout`, `sv_vote_map`, `sv_vote_kick` (coop only), percentages |
| Voice | `sv_voice_chat` 0 off, 1 team, 2 everyone (private or passworded only), 3 commentators |
| Server-side demos | `ssd_record`, published at `http://SERVER:PORT/demos/` when `ssd_publish` is on |
| Wad download from this server | `wad_downloads` tells clients to fetch missing wads from `http://SERVER:PORT/wads/`. `max_download_kbps`, `max_transfers` |

`website` is also the first place GetWAD looks for custom wads.

## Free IWADs

`doom.wad`, `doom2.wad`, `tnt.wad` and `plutonia.wad` are commercial id Software data. This manager never downloads them.

Free replacements, all BSD-licensed and published by the FreeDoom project:

| Commercial file | Free stand-in | Notes |
| --- | --- | --- |
| `doom.wad`, `doom1.wad` | `freedoom1.wad` | Fetched when the commercial name is missing or is already this inode. `doom.wad` is then a hard link to `freedoom1.wad` |
| `doom2.wad` | `freedoom2.wad` | Same, with the hard link named `doom2.wad` |
| `freedm.wad` | `freedm.wad` | FreeDoom deathmatch IWAD; no commercial original |
| `tnt.wad`, `plutonia.wad` | none | Final Doom. The summary asks for the file; the other wads are still fetched |
| `heretic.wad`, `heretic1.wad` | `blasphem.wad` | Downloaded, but not linked. zserv rejects it under the heretic name, so the summary tells you to set `-iwad blasphem.wad` or to supply the real IWAD |
| `hexen.wad`, `hexdd.wad` | none | No finished free Hexen IWAD |
| `strife.wad`, `voices.wad` | none | No finished free Strife IWAD |

A valid commercial IWAD you supply takes precedence over its FreeDoom stand-in. Replace the commercial filename to use your own copy.

Blasphemer 0.1.8, BSD-3-Clause: <https://github.com/Blasphemer/blasphemer/releases/download/v0.1.8/blasphem-0.1.8.zip>

`auto_altwads 1` lets a client that only has FreeDoom join a server loaded with the commercial IWAD. It does not put the commercial file on the server. Until that file is supplied, `-iwad doom.wad` still starts because `doom.wad` is a hard link to `freedoom1.wad`, a regular file of the same bytes. The same holds for `doom2.wad`. It does not hold for Heretic: there is no link, and `-iwad` has to name `blasphem.wad` or the real `heretic.wad`.

Use [FreeDoom 0.12.1](https://github.com/freedoom/freedoom/releases/tag/v0.12.1), the manager's default, for ZDaemon compatibility. If you have configured a different FreeDoom release, set `FREEDOOM_VERSION=0.12.1` and point `FREEDOOM_URL` at the matching archive or unset it to use the default source. Run `getwads <name>` to refresh managed files, then restart your server.

Use `BLASPHEMER_VERSION` to select the Blasphemer release for Heretic servers. Run `getwads <name>` before restarting to load the selected version.

## GetWAD

GetWAD finds a wad by name, downloads the archive, unpacks it and drops the wad into a directory. Unix usage:

```text
getwad [-d wad_directory] wad_name [wad_name ...]
```

Exit status: `0` for all requested names found, `2` for a missing name, and `1` for usage or setup errors. Edit `getwad.ini` next to the executable to configure sources. The checkout uses [`templates/getwad/getwad.ini`](../templates/getwad/getwad.ini) as its default; see the [standalone example](../examples/getwad/getwad.ini) and the [upstream manual](getwad/getwad.htm).

GetWAD tries directory listings before search URLs containing `%s`; Google is last when enabled. It tries matching WAD or ZIP links and can probe a similarly named ZIP via HTTP ranges. One archive can supply several requested WADs, with names installed in lowercase. Set `install_ext` in `[Options]` to change the extensions eligible for batch extraction from a ZIP (default `.wad`).

Set `refresh_master=0` in `[Options]` to use only your configured search sources. After an interrupted standalone download, run GetWAD again with the same destination to clear abandoned staging files. GetWAD verifies the size and CRC of a ZIP member and the structure of each `.wad` before installation.

A failed transfer or a rejected file moves the search to the next matching link or source. HTTP connection setup and inactivity, including before the first byte, each have a 30-second limit. A transfer that keeps receiving data has no overall deadline. `NOT FOUND` is reported for a name after its enabled sources have been tried without a verified download.

For the manager's download rules for particular IWADs, see the [WAD table](../README.md#wads). Follow the [installation guide](../README.md#install) to build GetWAD from source or install the static release binary.
