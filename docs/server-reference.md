# ZDaemon server reference

Notes kept next to this manager so later changes do not have to re-scrape the site. The upstream pages remain the authority if they disagree with this file.

- Server parameters, commands and variables (revised 1 Jan 2026): <https://www.zdaemon.org/?CMD=info&NAME=server>
- DMFLAGS calculator: <https://www.zdaemon.org/?CMD=info&NAME=dmflags>
- Sample `zserv.cfg` shipped in `zserv11029_linux26.tgz`: [zserv.cfg.upstream](zserv.cfg.upstream)
- GetWAD 2.9 (14 Sep 2023): <https://getwad.zdaemon.org/>

The Linux `zserv` binary is a 32-bit executable. Two instances must not share a working directory.

## Command line

A response file is passed as `@file`. The manager writes `cfg/<name>/<name>.rsp` and starts:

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

A commercial file that is already a regular file in `wads/`, and is not the FreeDoom inode, is never replaced or deleted. The stand-in is a hard link: a second name for that inode, which `stat` reports as a regular file. A leftover symlink under the commercial name is removed and replaced with that hard link. Replace the commercial name with the real wad; `freedoom1.wad` or `freedoom2.wad` stays.

Blasphemer 0.1.8, BSD-3-Clause: <https://github.com/Blasphemer/blasphemer/releases/download/v0.1.8/blasphem-0.1.8.zip>

`auto_altwads 1` lets a client that only has FreeDoom join a server loaded with the commercial IWAD. It does not put the commercial file on the server. Until that file is supplied, `-iwad doom.wad` still starts because `doom.wad` is a hard link to `freedoom1.wad`, a regular file of the same bytes. The same holds for `doom2.wad`. It does not hold for Heretic: there is no link, and `-iwad` has to name `blasphem.wad` or the real `heretic.wad`.

The FreeDoom and Blasphemer files the manager installs are stamped with the version that wrote them. Change `FREEDOOM_VERSION` or `BLASPHEMER_VERSION` and the next `getwads` downloads that release and replaces the file. A server that still has the old file open keeps the old inode. Every directory name of that inode is unlinked, the new file takes the FreeDoom name, and each commercial name this run asked for is hard-linked again. The next start loads the new bytes. A wad placed by hand has no stamp and is not replaced.

Current FreeDoom release used by `getwads`: <https://github.com/freedoom/freedoom/releases/download/v0.13.0/freedoom-0.13.0.zip>

## GetWAD

GetWAD finds a wad by name, downloads the archive, unpacks it and drops the wad into a directory. Unix usage:

```text
getwad [-d wad_directory] wad_name [wad_name ...]
```

Exit status: 0 found, 2 not found, 1 usage or a missing wad directory. It contacts `getwad.zdaemon.org` for the search list, then the listed pages. It understands HTTP, HTTPS and FTP, and wad/pk3/pk7/zip. A URL without `%s` is a directory listing. Every listing is read before any search page, and Google is the last search. A link whose own name, before `?`, has no extension is not a file and is not fetched. The link taken is the wad itself, then the `.zip` of that basename. When neither is linked, the next candidate is the `.zip` whose name is that basename with the last letter dropped, and after that a longer `.zip` whose name starts with the basename. A query string is not part of the filename. Each of those archives is read from its tail first, when the server answers `206 Partial Content`: the end record (comment included) and then only the central directory. If that directory names a file still missing, the archive is downloaded once and each matching `.wad` still missing is installed from it. A server that ignores ranges and answers `200` is left alone. A wad installed from one archive is not looked up again. Members whose extension is not in `WAD_EXTENSIONS` (default `.wad`), including pk3, are not installed. The installed file name is lowercase, whatever case the archive used. The copy built here reads and writes `getwad.ini` beside the binary (the file shipped in the release). The search list includes doom.dogsoft.net: `getwad.php?search=NAME.wad` returns the zip of that exact wad name.

The manager calls it only for non-commercial names. A name in the commercial table above is fetched as FreeDoom instead.

Where the `getwad` binary itself comes from depends on how the manager was installed:

- `./zserv_manager_install.sh` inside a checkout runs `make -C getwad`. That needs `cc`, `make`, `libcurl` and the zlib headers (`zlib1g-dev` on Debian). It does not download a binary, and it does not fall back to a download if the build fails.
- `curl -fsSL .../releases/latest/download/zserv_manager_install.sh | bash` has no sources. The installer downloads `getwad` from the release marked `latest` and stops if it is missing. It never compiles. That binary is static: curl, TLS and zlib are inside it, so the machine does not need its own libcurl and the glibc version does not matter. `releases/download/latest/` (the word in the tag position) is a 404 and is not used.
