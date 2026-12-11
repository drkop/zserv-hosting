# zserv-hosting

A user-level ZDaemon server manager. It installs itself into `~/bin`, keeps one `tmux` or `screen` session per server, restarts a crashed `zserv` up to a limit, updates the Linux server binary, and rotates logs. Scheduled work is a marked block in the installing user's crontab.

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

From the repository:

```bash
git clone https://github.com/drkop/zserv-hosting.git
cd zserv-hosting
./zserv_manager.sh install
```

A checkout has `getwad/Makefile` and the sources, so this install compiles `getwad` with `make` and does not download it. That needs `cc`, `make`, the libcurl shared library, `zlib1g-dev` (the `zlib.h` header) and `zlib1g`. Templates and the bundled wads are copied from the checkout. There is no download to fall back on if the build fails.

From the release, without cloning:

```bash
curl -fsSL https://github.com/drkop/zserv-hosting/releases/latest/download/zserv_manager.sh \
  | { f=$(mktemp); cat >"$f"; bash "$f" install; s=$?; rm -f "$f"; exit "$s"; }
```

`releases/latest/download/` is how a user always gets the current script. GitHub redirects that URL to the release marked `latest`, so the command does not name a version. The file has to land on disk before bash runs it. `bash <(curl ...)` and plain `bash -s` do not: bash reads the script from a pipe, and by the time `install` copies `$0` that pipe is already consumed, so `~/bin/zserv_manager.sh` would be empty.

The two paths are not the same word. `releases/download/latest/<file>` (latest in the tag position) is a 404, and so is `raw.githubusercontent.com/.../latest/`. Only `releases/latest/download/<file>` follows the flag.

What that script downloads next is pinned, not floating. `RELEASE_TAG` defaults to `v` plus `MANAGER_VERSION` inside the file just fetched, and templates, `bfg_training.wad`, `sounds_.wad`, and `getwad` come from `releases/download/vX.Y.Z/`. A script from the 1.0.0 release therefore installs the 1.0.0 files even after a newer release has taken the `latest` mark. `update-self` is what replaces the script.

This path never compiles. There is no checkout and no compiler step to fall back to. If a release file cannot be downloaded, `install` stops.

`install` is safe to repeat.

- The same script at `~/bin/zserv_manager.sh` is left in place.
- A different script already there is refused until you pass `--force`.
- Crontab entries live between `# BEGIN zserv-hosting` and `# END zserv-hosting` and are replaced as a block, so other user jobs are kept. An empty crontab is not an error.
- `~/bin` is appended to `PATH` from `~/.profile` for new login shells.
- If `~/zserv-hosting/bin/zserv` is missing, the latest `zserv*_linux26.tgz` is downloaded.

```bash
./zserv_manager.sh install --force
```

## Commands

```bash
zserv_manager.sh <command>
```

| Command | What it does |
| --- | --- |
| `install [--force]` | Install the manager, cron block, example server, bundled WADs, and `zserv` if missing. A checkout builds `getwad`; a curl install only downloads it |
| `start-all` | Start every enabled server that is not already in a session |
| `stop-all` | Stop the session of every known server |
| `restart` | `stop-all`, then `start-all`. Disabled servers stay down |
| `status` | Show running, stopped, disabled, or incomplete |
| `update` | Update the manager, `zserv`, and `getwad`. One failure does not skip the others |
| `update-self` | Replace `~/bin/zserv_manager.sh` when the latest `v*` release is newer. The previous script is kept beside it |
| `update-zserv` | Download the latest linux26 build and replace `zserv` when its embedded version differs |
| `update-getwad` | Download `getwad` from the release marked `latest` when its `getwad.version` is newer than the installed one |
| `getwads <name>` | Download missing wads for one server |
| `getwads --all` | Download missing wads for every server directory. One failure does not skip the rest |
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
│           ├── crash.log
│           └── stdout.log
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

`start-all` opens the session first. Inside it, before `zserv` is executed, the launcher runs `getwads <name>`. Missing files are downloaded into `wads/` and the server waits in that same `tmux` or `screen` session. If a download fails, `zserv` is not started and the reason is appended to `cfg/<name>/log/crash.log`. `getwads --all` does the same check for every server directory without starting them. A directory may still be named `all`; the flag is what means every server.

Names come from `-iwad`, `-file` and `optional_wads`. A file already present is left alone.

| Asked for | What is fetched |
| --- | --- |
| `doom.wad`, `doom1.wad` already in `wads/` | nothing; that file is used |
| `doom.wad`, `doom1.wad` missing | `freedoom1.wad` from the FreeDoom release |
| `doom2.wad` already in `wads/` | nothing; that file is used |
| `doom2.wad` missing | `freedoom2.wad` |
| `freedoom1.wad`, `freedoom2.wad`, `freedm.wad` | that file, from the same FreeDoom zip |
| `tnt.wad`, `plutonia.wad` already in `wads/` | nothing; that file is used |
| `tnt.wad`, `plutonia.wad` missing | the start fails. Final Doom has no free IWAD |
| `heretic.wad`, `heretic1.wad` already in `wads/` | nothing; that file is used |
| `heretic.wad`, `heretic1.wad` missing | the start fails. Use `-iwad blasphem.wad` for the free one |
| `blasphem.wad`, `blasphemer.wad` | Blasphemer 0.1.8, installed as `blasphem.wad` |
| `hexen.wad`, `strife.wad` and their expansions, if missing | the start fails. No finished free IWAD exists |
| anything else | GetWAD searches the public wad indexes |

`doom.wad`, `doom2.wad`, `tnt.wad` and `plutonia.wad` are commercial id Software data. This tree never downloads them. `auto_altwads 1` (the zserv default) lets a FreeDoom client join a server that loaded the commercial IWAD, but the server itself still needs a wad on disk. The example therefore loads FreeDoom.

GetWAD 2.9 by Hippocrates Sendoukas is patched locally and versioned in `getwad/VERSION` (currently 2.9.1: lowercase installed filenames, and the search list stored in `~/.getwad.ini` instead of `/usr/local/etc`). A checkout compiles it during `install`. A curl install does not: it downloads the binary published with this script's own `vX.Y.Z` tag, and stops if that file is missing. `update-getwad` also only downloads; it never compiles. It asks the releases API which release is marked `latest`, then downloads that tag's `getwad` when `getwad.version` is newer. There is no separate workflow for a `getwad-v*` tag. The installed version is remembered in `bin/getwad.version`. Its license is `getwad/COPYING` and is not the MIT license of this repository.

Server cvars, the command line and the upstream `zserv.cfg` notes are in [docs/server-reference.md](docs/server-reference.md).

## Cron

`install` writes this block for the current user:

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

`PATH` and `HOME` are set inside the block because cron's own environment is too small for `tmux` and `$HOME`. Re-running `install` refreshes the block and leaves every other crontab line alone.

Check it with `crontab -l`. `@reboot` runs only when the cron daemon starts at boot, and only for this user.

## Updates and crashes

`update` refreshes the manager, `zserv`, and `getwad`. `update-self` reads the GitHub release marked `latest`, compares its tag with `MANAGER_VERSION` inside the installed script, and replaces the script only when the release is newer. The old file stays as `~/bin/zserv_manager.sh.<old>`. Running servers are not stopped for this: they execute `zserv`, not the manager.

`update-zserv` fetches the downloads page, takes the first `zserv*_linux26.tgz` link, and reads `ZServ/x.y.z` from the binary with `strings`. It does not execute `zserv -version`, which fails on a 64-bit host before the i386 libraries are installed.

When the version changes, running servers are stopped, the old binary is kept as `bin/zserv.<old>`, and changed `zdaemon.wad`, `bots.cfg`, and `zserv.cfg` are replaced. The previous file is kept beside them as `<name>.<new>.saved`. Servers that are not disabled are started again.

Each launcher is `cfg/<name>/launcher.sh`. It is rewritten when that server starts and is not deleted out from under `tmux` or `screen`. The launcher runs `zserv` in the server directory, restarts it after `RESTART_DELAY` seconds (default 10), and exits after `MAXCRASH` failures (default 10). A stop signal to the session is forwarded to the `zserv` child.

`rotate` copies a non-empty log, truncates the original so the running server can keep the same file descriptor, gzips the copy, and deletes archives older than 30 days.

## Environment

| Variable | Default | Role |
| --- | --- | --- |
| `INSTALL_DIR` | `~/zserv-hosting` | Root of bin, cfg, wads, logs, run |
| `USERBIN` | `~/bin` | Where `install` copies this script |
| `ZSERV_BIN` | `$INSTALL_DIR/bin/zserv` | Server binary |
| `SESSION_TYPE` | unset | `tmux` or `screen`; otherwise autodetect |
| `MAXCRASH` | `10` | Restarts inside one launcher process |
| `RESTART_DELAY` | `10` | Seconds between those restarts |
| `ZSERV_DOWNLOADS_URL` | ZDaemon downloads page | Used by `update-zserv` |
| `RELEASE_TAG` | `v` + `MANAGER_VERSION` | Tag whose templates, wads, and `getwad` `install` downloads. The install command itself uses `releases/latest/download/` so it tracks the newest script. Set `vX.Y.Z` to pin the other files |
| `GETWAD_REPO` | `drkop/zserv-hosting` | GitHub repo of the `v*` releases |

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

The published files are `zserv_manager.sh` (so the `latest` install URL has something to redirect to), `template.cfg`, `template.rsp`, `bfg_training.wad`, `sounds_.wad`, `getwad`, `getwad.version`, plus `zserv-hosting-vX.Y.Z.tar.gz` and `SHA256SUMS` for a manual download.

The script then downloads `releases/download/vX.Y.Z/`, because `RELEASE_TAG` defaults to `v` plus the `MANAGER_VERSION` compiled into it. An older tag stays downloadable. It stops being the one the install URL and `update-self` offer as soon as a newer `v*` release is marked `latest`.

Do not tag `getwad-v*`. Nothing listens for it. The release workflow listens for the glob `v[0-9]*.[0-9]*.[0-9]*`, which is `v1.2.3` and not `getwad-v2.9.1`. A GetWAD-style tag publishes nothing and cannot take the `latest` mark. The `getwad` binary is built as part of the `vX.Y.Z` release.

To publish `1.0.1` later, change `MANAGER_VERSION`, commit, tag `v1.0.1`, and push the tag the same way. The new release takes the `latest` mark, so the install command starts returning that script. Installed copies pick it up with `update` or `update-self`.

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
