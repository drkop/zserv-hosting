# zserv-hosting

A user-level ZDaemon server manager. `zserv_manager_install.sh` puts the manager into `~/bin`. `zserv_manager.sh` then keeps one `tmux` or `screen` session per server, restarts a crashed `zserv` up to a limit, updates itself, updates the Linux server binary, and rotates logs. Scheduled work is a marked block in the installing user's crontab.

The Linux `zserv` binary published by ZDaemon is a 32-bit executable. On a 64-bit host it needs the i386 dynamic linker and C++ runtime. The manager itself does not install those packages.

```text
Debian family (Debian, Ubuntu, Mint, Pop, Kali):
  sudo apt-get install tmux curl unzip tar binutils cron gzip util-linux iproute2
  sudo dpkg --add-architecture i386
  sudo apt-get update
  sudo apt-get install libc6-i386 libstdc++6:i386

RHEL family (Fedora, RHEL, CentOS, Rocky, Alma):
  sudo dnf install tmux curl unzip tar binutils cronie gzip util-linux iproute
  sudo dnf install glibc.i686 libstdc++.i686

Arch family (enable [multilib] in /etc/pacman.conf first):
  sudo pacman -S tmux curl unzip tar binutils cronie gzip util-linux iproute2
  sudo pacman -S lib32-glibc lib32-gcc-libs

Gentoo (ABI_X86="32 64" on glibc and gcc):
  sudo emerge --ask app-misc/tmux net-misc/curl app-arch/unzip app-arch/tar sys-devel/binutils sys-process/cronie app-arch/gzip sys-apps/util-linux sys-apps/iproute2
  sudo emerge --ask sys-libs/glibc sys-devel/gcc

openSUSE:
  sudo zypper install tmux curl unzip tar binutils cron gzip util-linux iproute2
  sudo zypper install glibc-32bit libstdc++6-32bit
```

The kernel needs `IA32_EMULATION`, which is the usual default. Every command except `help` runs one readiness check: `curl`, `tar`, `unzip`, `strings`, `crontab`, `flock`, `gzip`, `install`, `tmux` or `screen`, and `/lib/ld-linux.so.2`. Anything missing is listed once, with install commands for the detected distribution. Before a server session is created, its `-port` is checked on both TCP and UDP. A busy port stops the start and names the server. The example server uses `freedoom2.wad`, which the manager downloads; it does not download commercial id Software IWADs.

Official builds: <https://www.zdaemon.org/?CMD=downloads>

## Requirements

- bash 4 or newer
- `tmux` or `screen` (tmux is preferred when both exist)
- `curl`, `tar`, `unzip`, `strings` (binutils), `crontab`, `flock`, `gzip`
- the 32-bit dynamic linker and `ss` from iproute2. Every command except `help` checks the whole set and prints install commands for what is missing
- a normal user crontab (no root required)

## Install

Installation is only `zserv_manager_install.sh`. `zserv_manager.sh` has no `install` command. The two entry points are the same script.

From the release, without cloning:

```bash
curl -fsSL https://github.com/drkop/zserv-hosting/releases/latest/download/zserv_manager_install.sh | bash
```

`releases/latest/download/` follows the release GitHub marks `latest`, so the command does not name a version. The installer downloads `zserv_manager.sh`, the templates, the bundled wads, and `getwad`, and writes each one where it belongs. It never copies itself. That is what makes `curl | bash` safe: an installer that tried to install its own text out of the pipe would save an empty file, because bash has already consumed the pipe.

`releases/download/latest/<file>` (the word in the tag position) is a 404. Only `releases/latest/download/<file>` follows the flag.

This path never compiles. There is no checkout and no compiler step to fall back to. If a release file cannot be downloaded, the installer stops.

From a git checkout the same installer copies the files beside it and builds `getwad`:

```bash
git clone https://github.com/drkop/zserv-hosting.git
cd zserv-hosting
./zserv_manager_install.sh
```

A checkout has `getwad/Makefile` and the sources, so this run compiles `getwad` with `make` and does not download it. That needs `cc`, `make`, the libcurl shared library, `zlib1g-dev` (the `zlib.h` header) and `zlib1g`. Templates and the bundled wads are copied from the checkout. There is no download to fall back on if the build fails, and a checkout is not used as a fallback when the release download fails.

The installer is safe to repeat.

- The same script at `~/bin/zserv_manager.sh` is left in place.
- A different script already there is refused until you pass `--force`.
- An example config that already exists is not overwritten.
- Crontab entries live between `# BEGIN zserv-hosting` and `# END zserv-hosting` and are replaced as a block, so other user jobs are kept. An empty crontab is not an error.
- `~/bin` is appended to `PATH` from `~/.profile` for new login shells.
- If `~/zserv-hosting/bin/zserv` is missing, the installed manager downloads the latest `zserv*_linux26.tgz`.

```bash
./zserv_manager_install.sh --force
```

## Commands

```bash
zserv_manager.sh <command>
```

| Command | What it does |
| --- | --- |
| `start-all` | Start every enabled server that is not already in a session |
| `stop-all` | Stop the session of every known server |
| `restart` | `stop-all`, then `start-all`. Disabled servers stay down |
| `status` | Show running, stopped, disabled, or incomplete |
| `update` | Update the manager, `zserv`, and `getwad`. One failure does not skip the others |
| `update-self` | Ask GitHub which release is marked `latest`. When its tag is newer than `MANAGER_VERSION`, download that script to a temp file, check it, and replace `~/bin/zserv_manager.sh`. The previous script is kept beside it |
| `update-zserv` | Download the latest linux26 build and replace `zserv` when its embedded version differs |
| `update-getwad` | Download `getwad` from the release marked `latest` when its `getwad.version` is newer than the installed one |
| `getwads <name>` | Download missing wads for one server. Files already in `wads/` are skipped. One failure does not stop the rest, and the end lists what to copy by hand |
| `getwads --all` | The same for every server directory, with one summary per server |
| `rotate` | Copytruncate logs, gzip the copies, delete archives older than 30 days |
| `help` | Print the same summary the script prints |

`start-all` takes a lock (`flock` on `run/manager.lock`) so a reboot job and the 10-minute watchdog cannot launch the same server twice.

## Layout

```text
~/bin/zserv_manager.sh          manager on PATH
~/zserv-hosting/
├── bin/                        zserv, zdaemon.wad, zserv.cfg, bots.cfg
├── cfg/
│   └── example/
│       ├── example.cfg         copied from template.cfg
│       ├── example.rsp         copied from template.rsp
│       ├── launcher.sh         rewritten on each start
│       ├── nostart             present on a fresh install
│       └── log/
│           └── crash.log       start, exit, and restart only
├── wads/                       bfg_training.wad, sounds_.wad, and your IWAD
├── logs/                       watchdog.log, update.log, rotate.log
└── run/                        manager.lock
```

Override the root with `INSTALL_DIR`. `BINDIR`, `CFGDIR`, `WADDIR`, `LOGDIR`, `RUNDIR`, `USERBIN`, and `ZSERV_BIN` can be set too. The script reads the environment; it does not require a config file.

## Add a server

One directory is one server. ZDaemon must not run two instances from the same directory. The directory name is the session name and the basename of the config files.

```bash
name=duel
base="${INSTALL_DIR:-$HOME/zserv-hosting}"
mkdir -p "$base/cfg/$name"
cp template.cfg "$base/cfg/$name/$name.cfg"
cp template.rsp "$base/cfg/$name/$name.rsp"
```

Edit both files. In the response file, `-cfg` must name `$name.cfg`. A `doom.wad` or `doom2.wad` you already put in `wads/` is left untouched and is what the server loads. FreeDoom is downloaded only when that file is absent. `tnt.wad` and `plutonia.wad` are used when you supply them and refused when you do not. Any other missing name is located with GetWAD. Then:

```bash
~/bin/zserv_manager.sh start-all
~/bin/zserv_manager.sh status
tmux attach -t duel          # or: screen -r duel
```

To keep a server from being started by hand, cron, or reboot:

```bash
touch "$base/cfg/$name/nostart"
```

Remove that file to enable it again. Names may contain letters, digits, `.`, `_`, and `-` only.

The example server is installed with `nostart` until you change `rcon_password`. Its response file asks for `freedoom2.wad`, which is downloaded on the first start. After the password is changed:

```bash
rm ~/zserv-hosting/cfg/example/nostart
~/bin/zserv_manager.sh start-all
```

Do not point two servers at the same `-port`.

## Wads

`start-all` opens the session first. Inside it, before `zserv` is executed, the launcher runs `getwads <name>` and leaves that output on the session itself, not in `crash.log`. Attach to the session and that is what you see. A file that is already in `wads/` (a non-empty file, or a symlink that resolves) is not downloaded again. An empty file is not treated as present. A hard link that is the FreeDoom stand-in is not a second file: it is the same inode under the commercial name.

One missing file does not stop the others. FreeDoom members share one zip, then each remaining name is fetched on its own. GetWAD's own search pages and transfer progress are discarded. The session shows only the manager's steps: already present, downloading, installed, or not found. At the end one summary lists every name that still has to be copied into `wads/` by hand, with the reason. `zserv` is started afterwards either way. `getwads --all` does the same check for every server directory without starting them, and prints one summary per server. A directory may still be named `all`; the flag is what means every server.

Names come from `-iwad`, `-file` and `optional_wads`. A file already present is left alone.

| Asked for | What is fetched |
| --- | --- |
| `doom.wad`, `doom1.wad` already a different file | nothing; that file is used |
| `doom.wad`, `doom1.wad` missing, or already a hard link to FreeDoom | `freedoom1.wad`, then `doom.wad` becomes another hard link to it |
| `doom2.wad` already a different file | nothing; that file is used |
| `doom2.wad` missing, or already a hard link to FreeDoom | `freedoom2.wad`, then `doom2.wad` becomes another hard link to it |
| `freedoom1.wad`, `freedoom2.wad`, `freedm.wad` | that file, from the same FreeDoom zip |
| `tnt.wad`, `plutonia.wad` already in `wads/` | nothing; that file is used |
| `tnt.wad`, `plutonia.wad` missing | listed in the summary. Final Doom has no free IWAD; the other wads are still fetched |
| `heretic.wad`, `heretic1.wad` already a real file | nothing; that file is used |
| `heretic.wad`, `heretic1.wad` missing | `blasphem.wad` is downloaded, and the summary says to set `-iwad blasphem.wad` or to put the real Heretic IWAD in place. No symlink: zserv will not load Blasphemer under the heretic name |
| `blasphem.wad`, `blasphemer.wad` | Blasphemer 0.1.8, installed as `blasphem.wad` |
| `hexen.wad`, `strife.wad` and their expansions, if missing | listed in the summary. No finished free IWAD exists |
| anything else | GetWAD searches the public wad indexes |

`doom.wad`, `doom2.wad`, `tnt.wad` and `plutonia.wad` are commercial id Software data. This tree never downloads them. When Doom or Doom II is missing, the FreeDoom file is fetched under its own name and the commercial name is a second hard link to that inode, so `-iwad doom.wad` opens a regular file. zserv rejects a symlink there. Replace `doom.wad` itself with the real wad when you have it; that drops one link and leaves `freedoom1.wad` in place. The same holds for `doom2.wad`. A file under the commercial name that is not that inode is the user's wad and is never replaced. An older symlink from a previous release is removed and recreated as the hard link. Heretic is different: `blasphem.wad` is downloaded, but no link is made, because zserv will not load it as `heretic.wad`. The summary says to set `-iwad blasphem.wad` or to supply the real IWAD. A FreeDoom or Blasphemer file this manager installed is fetched again when `FREEDOOM_VERSION` or `BLASPHEMER_VERSION` changes. The new bytes get a new inode. Every other name of the old inode is unlinked first, and each commercial name this run asked for is hard-linked again. Another server's name is restored when that server's own `getwads` runs. A running server keeps the old inode open, and the next start loads the new one. A file you put there yourself has no version stamp and is left alone. `auto_altwads 1` (the zserv default) lets a FreeDoom client join a server that loaded the commercial IWAD.

GetWAD 2.9 by Hippocrates Sendoukas is patched locally and versioned in `getwad/VERSION` (currently 2.9.2: lowercase installed filenames, and the search list stored in `getwad.ini` beside the binary instead of `~/.getwad.ini` or `/usr/local/etc/getwad.ini`). That file ships in the release. It carries the master list plus `https://monkey.zdaemon.org/wads/`, which the published master list does not name. `rarefiles.com` is not in it. A checkout install compiles getwad and copies this ini next to the binary. The curl installer downloads both and stops if either is missing. `update-getwad` downloads the binary and the ini together when `getwad.version` is newer. The installed version is remembered in `bin/getwad.version`. Its license is `getwad/COPYING` and is not the MIT license of this repository.

Server cvars, the command line and the upstream `zserv.cfg` notes are in [docs/server-reference.md](docs/server-reference.md).

## Cron

`zserv_manager_install.sh` writes this block for the current user:

```cron
# BEGIN zserv-hosting
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
HOME=/home/you
@reboot /home/you/bin/zserv_manager.sh start-all
*/10 * * * * /home/you/bin/zserv_manager.sh start-all >> /home/you/zserv-hosting/logs/watchdog.log 2>&1
0 0 * * 3 /home/you/bin/zserv_manager.sh update >> /home/you/zserv-hosting/logs/update.log 2>&1
0 1 * * 3 /home/you/bin/zserv_manager.sh rotate >> /home/you/zserv-hosting/logs/rotate.log 2>&1
# END zserv-hosting
```

`PATH` and `HOME` are set inside the block because cron's own environment is too small for `tmux` and `$HOME`. Re-running the installer refreshes the block and leaves every other crontab line alone.

Check it with `crontab -l`. `@reboot` runs only when the cron daemon starts at boot, and only for this user.

## Updates and crashes

`update` refreshes the manager, `zserv`, and `getwad`. `update-self` reads the GitHub release marked `latest`, compares its tag with `MANAGER_VERSION` inside the installed script, and replaces the script only when the release is newer. The old file stays as `~/bin/zserv_manager.sh.<old>`. Running servers are not stopped for this: they execute `zserv`, not the manager.

`update-zserv` fetches the downloads page, takes the first `zserv*_linux26.tgz` link, and reads `ZServ/x.y.z` from the binary with `strings`. It does not execute `zserv -version`, which fails on a 64-bit host before the i386 libraries are installed.

When the version changes, running servers are stopped, the old binary is kept as `bin/zserv.<old>`, and changed `zdaemon.wad`, `bots.cfg`, and `zserv.cfg` are replaced. The previous file is kept beside them as `<name>.<new>.saved`. Servers that are not disabled are started again.

Each launcher is `cfg/<name>/launcher.sh`. It is rewritten when that server starts. It fetches wads, then `exec`s `zserv`, so `zserv` itself is the tmux or screen process and its console is the window you attach to. A shell left waiting on `zserv` keeps the pane, and the i386 server console never appears there. When `zserv` exits the pane stays (`remain-on-exit` in tmux, a zombie window in screen) with the console still on it. The next `start-all`, including the ten-minute watchdog, sees the dead session, removes it, and opens a new one. That is the restart. `crash.log` records the start. An old `stdout.log` from an earlier version is still rotated if it is there; new launches do not write one.

`rotate` copies a non-empty log, truncates the original so the running server can keep the same file descriptor, gzips the copy, and deletes archives older than 30 days.

## Environment

| Variable | Default | Role |
| --- | --- | --- |
| `INSTALL_DIR` | `~/zserv-hosting` | Root of bin, cfg, wads, logs, run |
| `USERBIN` | `~/bin` | Where `zserv_manager_install.sh` puts the manager |
| `ZSERV_BIN` | `$INSTALL_DIR/bin/zserv` | Server binary |
| `SESSION_TYPE` | unset | `tmux` or `screen`; otherwise autodetect |
| `MAXCRASH` | `10` | Restarts inside one launcher process |
| `RESTART_DELAY` | `10` | Seconds between those restarts |
| `ZSERV_DOWNLOADS_URL` | ZDaemon downloads page | Used by `update-zserv` |
| `GETWAD_REPO` | `drkop/zserv-hosting` | GitHub repo whose `latest` release the installer, `update-self`, and `update-getwad` read |

## Cutting a release

A project release is a git tag `vX.Y.Z`. Before the tag is pushed, set `MANAGER_VERSION="X.Y.Z"` on the third line of `zserv_manager.sh`. The release job reads that line and refuses to publish if the tag is different. There is no separate version file for the manager.

`getwad/VERSION` is a different number. It is the GetWAD program, written into the release as `getwad.version`, and it is not the tag you push.

```bash
# on the commit that should be released
git add zserv_manager.sh
git commit -m "Release 1.0.0"
git tag v1.0.0
git push origin HEAD
git push origin v1.0.0
```

Pushing that tag runs `.github/workflows/release.yml`. The job checks the tag against `MANAGER_VERSION`, builds `getwad`, and publishes one GitHub release. The release is marked `latest`. That mark is what `releases/latest/download/<file>` and the releases API follow. `update-self` reads the tag name from the API. A direct asset URL stays `releases/download/vX.Y.Z/<file>`: putting the word `latest` in the tag position returns 404.

The published files are `zserv_manager_install.sh` (the only installer, and the `curl | bash` entry point), `zserv_manager.sh`, `template.cfg`, `template.rsp`, `bfg_training.wad`, `sounds_.wad`, `getwad`, `getwad.ini`, `getwad.version`, plus `zserv-hosting-vX.Y.Z.tar.gz` and `SHA256SUMS` for a manual download.

The installer reads every one of those through `releases/latest/download/`, so a `curl | bash` install always takes whatever release currently holds the mark. `update-self` asks the API for that release's tag first, compares it with `MANAGER_VERSION` in the installed script, and only then downloads `zserv_manager.sh` into a temp file. The temp file is checked (version and `bash -n`) and replaces `~/bin/zserv_manager.sh` only when the tag is newer. The previous script is kept beside it. An older tag stays downloadable. It stops being the one either command offers as soon as a newer `v*` release is marked `latest`.

Do not tag `getwad-v*`. Nothing listens for it. The release workflow listens for the glob `v[0-9]*.[0-9]*.[0-9]*`, which is `v1.2.3` and not `getwad-v2.9.1`. A GetWAD-style tag publishes nothing and cannot take the `latest` mark. The `getwad` binary is built as part of the `vX.Y.Z` release.

To publish `1.0.1` later, change `MANAGER_VERSION`, commit, tag `v1.0.1`, and push the tag the same way. The new release takes the `latest` mark, so the install command starts installing that release. Installed copies pick the new manager up with `update` or `update-self`.

## License

The manager, the example templates, and the documentation written for this repository are MIT. See [LICENSE](LICENSE).

That grant stops at the boundary of other people's work:

| Work | Author | Terms |
| --- | --- | --- |
| GetWAD 2.9 in `getwad/` | Hippocrates Sendoukas | zlib-like, [getwad/COPYING](getwad/COPYING). Not MIT |
| `zserv`, `zdaemon.wad`, upstream `zserv.cfg`, `bots.cfg` | The ZDaemon Team | All rights reserved. Downloaded at install time, not relicensed here |
| `bfg_training.wad`, `sounds_.wad` | their own authors | Bundled so the example can start. Not relicensed |

## Authors

- [@drkop](https://github.com/drkop) (doctor[iddqd], The IDDQD Team) writes and maintains this manager.
- The ZDaemon Team wrote the server this project runs, the original auto-restart script it grew out of, and the server configuration reference. Their work is used with respect and is not claimed as ours.
- Hippocrates Sendoukas wrote GetWAD, which finds and installs the wads. The sources in `getwad/` are his. The Makefile and the two marked local changes (ini path, lowercase filenames) were added here and are not part of upstream 2.9.
