# zserv-hosting

Runs ZDaemon servers for one user. The installer puts `zserv_manager.sh` on your `PATH`. One daemon owns every server: each gets its own `tmux` or `screen` session, and the daemon brings a dead one back. `start`, `stop` and `restart` are requests to that daemon. The same tool updates itself, the `zserv` binary and `getwad`, and rotates logs. Cron keeps the daemon running.

The Linux `zserv` from ZDaemon is 32-bit. On a 64-bit machine, install the i386 loader and C++ runtime yourself. When something is missing, the manager prints the install command for your distribution. The kernel option `IA32_EMULATION` is on by default.

Official builds: <https://www.zdaemon.org/?CMD=downloads>

## What you need

bash 4 or newer, python 3, a user crontab, and:

```text
curl  tar  unzip  strings (binutils)  crontab  flock  gzip  install  python3
tmux or screen          tmux is used when both are installed
ss (iproute2)           checks that the server port is free
/lib/ld-linux.so.2      the 32-bit loader
```

The manager checks this before it runs a command. It also checks the server's `-port` on TCP and UDP before opening a session. A busy port stops that server, and the message names it.

```text
Debian, Ubuntu, Mint, Pop, Kali:
  sudo apt-get install tmux curl unzip tar binutils cron gzip python3 util-linux iproute2
  sudo dpkg --add-architecture i386 && sudo apt-get update
  sudo apt-get install libc6-i386 libstdc++6:i386

Fedora, RHEL, CentOS, Rocky, Alma:
  sudo dnf install tmux curl unzip tar binutils cronie gzip python3 util-linux iproute
  sudo dnf install glibc.i686 libstdc++.i686

Arch, with [multilib] enabled in /etc/pacman.conf:
  sudo pacman -S tmux curl unzip tar binutils cronie gzip python util-linux iproute2
  sudo pacman -S lib32-glibc lib32-gcc-libs

Gentoo, with ABI_X86="32 64" on glibc and gcc:
  sudo emerge --ask app-misc/tmux net-misc/curl app-arch/unzip app-arch/tar \
    sys-devel/binutils sys-process/cronie app-arch/gzip dev-lang/python sys-apps/util-linux \
    sys-apps/iproute2 sys-libs/glibc sys-devel/gcc

openSUSE:
  sudo zypper install tmux curl unzip tar binutils cron gzip python3 util-linux iproute2
  sudo zypper install glibc-32bit libstdc++6-32bit
```

Building `getwad` from a checkout also needs `cc`, `make`, the libcurl library and `zlib.h` (`zlib1g-dev` on Debian).

## Install

From the current GitHub release, without cloning:

```bash
curl -fsSL https://github.com/drkop/zserv-hosting/releases/latest/download/zserv_manager_install.sh | bash
```

`releases/latest/download/` follows whichever release GitHub marks latest. The installer downloads the manager, the templates, the bundled wads and `getwad`, and stops if a download fails.

From a checkout, the same installer copies the files next to it and builds `getwad`:

```bash
git clone https://github.com/drkop/zserv-hosting.git
cd zserv-hosting
./zserv_manager_install.sh
```

Run it again whenever you like. An example config you already have is kept, the crontab block is rewritten, and your other crontab lines stay. `~/bin` is added to `PATH` in `~/.profile` for new login shells. The first time, if `zserv` is absent, the manager downloads the latest `zserv*_linux26.tgz`.

`bfg_training.wad` and `sounds_.wad` land in `wads/` only when that name is not already there. `getwad` is installed when `bin/getwad` is missing, and replaced when `getwad.version` in the release is newer than the copy you have. The same version stays. The published `getwad` is one static file. It does not use the libcurl or the glibc on the machine that runs it.

If `~/bin/zserv_manager.sh` is already a different script, the installer stops. `--force` replaces it. When `MANAGER_VERSION` in the new file differs from the one that was installed, and the daemon is running, the daemon is stopped and started again from the new script. Server sessions stay as they are. The same version does not restart the daemon. The previous script stays beside the new one as `zserv_manager.sh.<old>`:

```bash
./zserv_manager_install.sh --force
# or, from the release:
curl -fsSL https://github.com/drkop/zserv-hosting/releases/latest/download/zserv_manager_install.sh | bash -s -- --force
```

## Commands

```text
zserv_manager.sh daemon start           run the daemon, or do nothing if it is already up
zserv_manager.sh daemon stop            stop the daemon; server sessions stay as they are
zserv_manager.sh daemon restart         stop the daemon, then start it
zserv_manager.sh daemon status          whether the daemon is up, then each server
zserv_manager.sh start <name>           ask the daemon to fetch wads and start that server
zserv_manager.sh start --all            clear stopped, then start every server that is down
zserv_manager.sh stop <name>            stop that server and leave it stopped
zserv_manager.sh stop --all             stop every server and leave them stopped
zserv_manager.sh restart <name>         stop that server, then start it
zserv_manager.sh restart --all          stop, then start the enabled servers
zserv_manager.sh status                 running, stopped, disabled, incomplete, or fetching wads
zserv_manager.sh update                 manager, zserv, and getwad
zserv_manager.sh update-self            manager only
zserv_manager.sh update-zserv           zserv binary only
zserv_manager.sh update-getwad          getwad only
zserv_manager.sh getwads <name>         wads for one server
zserv_manager.sh getwads --all          wads for every server
zserv_manager.sh rotate                 gzip logs, drop archives older than 30 days
zserv_manager.sh help
```

`start`, `stop` and `restart` go to the daemon over `run/manager.sock`. The daemon applies one command at a time, so a cron check and a command you type cannot start the same server twice. If the daemon is not running, the command starts it and then sends the request. `daemon start` while one is already running does nothing. The second argument of `start`, `stop` and `restart` is the server directory, or `--all`.

`start` and `restart` return as soon as the daemon has accepted the request. The daemon then takes servers one at a time: it fetches that server's wads, starts it or records that the wads were not found, and only then moves to the next name. `status` shows that on the server's own line:

```text
⏳ downloading wads
🟢 running (tmux)
🔴 wads not found
⚪ waiting
⏳ starting
```

The number after the name is that server's `-port`. A line above the list names the wad while it is actually transferring. `waiting` is a server still in the queue. `wads not found` means that server's files are not in `wads/` yet. The daemon tries that server again on a later pass, and the other servers are started in the meantime. A server that is already up stays up when the daemon is restarted.

`getwad` is given every missing name for that server at once. It reads a zip's directory before downloading it, and one download installs every requested member that archive holds. Its log names each file it installed and each file it did not find. The summary after that is the files still missing from `wads/`.

`update-self` compares `MANAGER_VERSION` in the installed script with the release GitHub marks latest. A newer release replaces `~/bin/zserv_manager.sh`, and the previous script stays beside it as `zserv_manager.sh.<old>`. When that version changes and the daemon is running, including while it is still fetching a wad, the daemon is stopped and started again from the new script. Server sessions stay as they are. The same version does not restart the daemon. Installing again with a newer `MANAGER_VERSION` does the same restart.

`update-zserv` stops running servers when the downloaded binary is a different version. The old binary stays as `bin/zserv.<old>`. `zdaemon.wad`, `bots.cfg` and `zserv.cfg` are replaced, and each previous file stays as `<name>.<new>.saved`. Enabled servers are started again.

`update-getwad` reads the release GitHub marks latest and replaces `getwad` and `getwad.ini` together when that release's `getwad.version` is newer than the copy you have. Both files are the build of `getwad/` published with that release. The binary is static. When the release API refuses the lookup, the message includes the reason and the command retries a few times before it stops.

## Where things go

```text
~/bin/zserv_manager.sh
~/zserv-hosting/
├── bin/                  zserv, zdaemon.wad, zserv.cfg, bots.cfg, getwad
├── cfg/<name>/
│   ├── <name>.cfg        server config
│   ├── <name>.rsp        command line, passed as @<name>.rsp
│   ├── launcher.sh       rewritten on each start
│   ├── nostart           this file means "skip this server"
│   ├── stopped           written by stop, cleared by start of this server
│   └── log/crash.log     one line when this server starts
├── wads/                 bfg_training.wad, sounds_.wad, and your IWADs
├── logs/                 daemon.log, update.log, rotate.log
└── run/                  manager.sock, manager.pid, daemon.lock, activity
```

`INSTALL_DIR` moves the whole tree. The other paths are the variables in [Environment](#environment). A normal install leaves them all at the defaults.

## A server

Each directory under `cfg/` is one server. ZDaemon runs one instance per directory, so the directory name is both the session name and the basename of the two config files. Stick to letters, digits, `.`, `_` and `-`, and give every server its own `-port`.

```bash
name=duel
base="${INSTALL_DIR:-$HOME/zserv-hosting}"
mkdir -p "$base/cfg/$name"
cp template.cfg "$base/cfg/$name/$name.cfg"
cp template.rsp "$base/cfg/$name/$name.rsp"
```

In the response file, `-cfg` has to name `$name.cfg`. Then:

```bash
~/bin/zserv_manager.sh start duel
~/bin/zserv_manager.sh status
tmux a -t duel          # or: screen -r duel
```

`nostart` keeps a server out of `start`, including `start --all` and the daemon. Delete the file when you want it to start. `stop` writes `stopped` in that directory, and the daemon leaves the server down until you `start` it. `start <name>` and `start --all` delete `stopped` and start the server. `restart` does the same and also restarts a server that is already up. A server with `nostart` stays down either way.

```bash
touch "$base/cfg/$name/nostart"
```

The example server is installed with `nostart` and `rcon_password` set to `change-me`. Its response file asks for `freedoom2.wad`, which arrives on the first start. Change the password, then:

```bash
rm ~/zserv-hosting/cfg/example/nostart
~/bin/zserv_manager.sh start example
```

`start` fetches the wads and then hands the window to `zserv`, so attaching shows the `zserv` console. After `zserv` exits the window stays. The daemon sees the dead pane and opens a fresh one. A change to `<name>.cfg` or `<name>.rsp` restarts that server once the file has sat still for a few seconds.

## Wads

Write wad names in lowercase in `-iwad`, `-file` and `optional_wads`. `zserv` opens the file under that exact name. A file already sitting in `wads/` is used as it is. A missing name is fetched on its own, and the summary at the end lists the ones you still have to copy in by hand, with the reason. Downloaded files are stored in lowercase.

`-iwad`, `-file` and `optional_wads` have to be in `wads/` before the session is opened. A client can join without an optional wad; the server listed it, so `start` still fetches it and waits for the file. Copy in by hand anything the summary still lists, then run `start` again. `getwads --all` prints the same summary for every server and leaves them stopped.

| Asked for | What happens |
| --- | --- |
| `doom.wad`, `doom1.wad` | `freedoom1.wad`, unless your own file is already there under that name |
| `doom2.wad` | `freedoom2.wad`, unless your own file is already there |
| `freedoom1.wad`, `freedoom2.wad`, `freedm.wad` | that file, from one FreeDoom zip |
| `tnt.wad`, `plutonia.wad` | used if you supply them. Final Doom has no free IWAD |
| `heretic.wad`, `heretic1.wad` | `blasphem.wad` is downloaded. Point `-iwad` at that name, or put the real Heretic IWAD in place: zserv only loads Blasphemer under its own name |
| `blasphem.wad` | Blasphemer, installed as `blasphem.wad` |
| `hexen.wad`, `strife.wad` and their expansions | listed in the summary. No finished free IWAD |
| anything else | GetWAD searches the public wad indexes, including the idgames mirror, the idgames filename search and doom.dogsoft.net. One search is given every name still missing. Directory listings are read first. Search pages come after every listing has missed, and Google is the last of those. A link whose own name has no extension, such as a filter or a login on the same page, is not fetched. The link taken is the wad itself, then the `.zip` of that basename. When neither is on the page, a `.zip` one letter shorter than the basename is tried, and then a longer `.zip` whose name starts with that basename. Each of those is read from its tail, and downloaded once when that directory names a file still missing. A found wad is not searched for again. |

Commercial Doom IWADs stay yours to supply. When `doom.wad` or `doom1.wad` is missing, the manager fetches `freedoom1.wad` and gives `doom.wad` a second directory entry for that same file, a hard link, so `-iwad doom.wad` opens an ordinary file. `doom2.wad` works the same way with `freedoom2.wad`. Drop the real wad on top of `doom.wad` when you have it. `freedoom1.wad` stays, and your own file under the commercial name stays too. A symlink left there by an older version becomes this hard link on the next run.

When the FreeDoom or Blasphemer release changes, the manager fetches it again. A server that still has the old file open keeps those bytes until its next start. A wad you copied in yourself stays where you put it.

`auto_altwads 1`, the zserv default, lets a FreeDoom client join a server that loaded the commercial IWAD.

GetWAD 2.9 by Hippocrates Sendoukas is patched here: installed names are lowercase, and the search list is `getwad.ini` next to the binary. Its license is [getwad/COPYING](getwad/COPYING), separate from the MIT license of this repository. `WAD_EXTENSIONS` (default `.wad`) is the list of archive members that are installed.

Server cvars and the upstream `zserv.cfg` notes are in [docs/server-reference.md](docs/server-reference.md).

## Schedule

The installer writes this block for the current user. Paths match that user.

```cron
# BEGIN zserv-hosting
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
HOME=/home/you
@reboot /home/you/bin/zserv_manager.sh daemon start
*/10 * * * * /home/you/bin/zserv_manager.sh daemon start >> /home/you/zserv-hosting/logs/daemon.log 2>&1
0 0 * * 3 /home/you/bin/zserv_manager.sh update >> /home/you/zserv-hosting/logs/update.log 2>&1
0 1 * * 3 /home/you/bin/zserv_manager.sh rotate >> /home/you/zserv-hosting/logs/rotate.log 2>&1
# END zserv-hosting
```

`PATH` and `HOME` sit inside the block so cron can find `tmux` and your home directory. `@reboot` runs when the cron daemon starts at boot, for this user. The ten-minute line starts the manager daemon when it is not already running. `crontab -l` shows the block. Running the installer again rewrites the block and leaves the rest of your crontab alone. A block left by an older install is replaced by this one.

## Logs

Each line starts with `[YYYY-MM-DD HH:MM:SS]`. A check that changed nothing writes nothing. `LOG_DEBUG=1` records those checks too.

| File | What lands there |
| --- | --- |
| `logs/daemon.log` | the daemon started or stopped; a wad download; a server started, stopped, or restarted because its config changed; a start that keeps failing |
| `logs/update.log` | the Wednesday `update` replaced the manager, `zserv`, or `getwad` |
| `logs/rotate.log` | the Wednesday `rotate` gzipped a log |
| `cfg/<name>/log/crash.log` | that server's session started |

`zserv` writes its own logs (`-log`, `-clog`, `-flog`, `-wlog`) in the server directory. `rotate` copies each log that has something in it, empties the original so a running server keeps writing to the same file, gzips the copy, and deletes archives older than 30 days. A Wednesday with nothing to gzip leaves `rotate.log` untouched.

## Environment

| Variable | Default |
| --- | --- |
| `INSTALL_DIR` | `~/zserv-hosting` |
| `USERBIN` | `~/bin` |
| `BINDIR`, `CFGDIR`, `WADDIR`, `LOGDIR`, `RUNDIR` | under `INSTALL_DIR` |
| `ZSERV_BIN` | `$INSTALL_DIR/bin/zserv` |
| `GETWAD_BIN` | `$INSTALL_DIR/bin/getwad` |
| `SESSION_TYPE` | `tmux` if installed, otherwise `screen` |
| `MAXCRASH` | `10` start failures before the daemon backs off |
| `RESTART_DELAY` | `10` seconds of backoff per failure after that |
| `DAEMON_INTERVAL` | `5` seconds between config checks |
| `CONFIG_SETTLE` | `3` seconds a config edit must sit still |
| `LOG_DEBUG` | unset. Set to `1` to also log checks that changed nothing |
| `GETWAD_REPO` | `drkop/zserv-hosting` |
| `ZSERV_DOWNLOADS_URL` | the ZDaemon downloads page |

## Cutting a release

Set `MANAGER_VERSION` near the top of `zserv_manager.sh` to the same `X.Y.Z` as the tag, then push the tag. The release job publishes only when the two match. `getwad/VERSION` belongs to the GetWAD program. The tag you push is the manager's version. A newer `getwad/VERSION` is a manager release too, so that change raises `MANAGER_VERSION` as well.

```bash
git tag v1.0.0
git push origin HEAD
git push origin v1.0.0
```

Pushing `vX.Y.Z` runs `.github/workflows/release.yml`, builds `getwad`, and publishes one GitHub release marked latest. That mark is what the install command and `update-self` follow. The release contains `zserv_manager_install.sh`, `zserv_manager.sh`, `template.cfg`, `template.rsp`, `bfg_training.wad`, `sounds_.wad`, `getwad`, `getwad.ini`, `getwad.version`, `zserv-hosting-vX.Y.Z.tar.gz` and `SHA256SUMS`.

A later `v1.0.1` takes the latest mark, so the install command starts installing it. Copies already installed pick it up from `update` or `update-self`.

## License

The manager, the example templates and this documentation are MIT. See [LICENSE](LICENSE).

| Work | Author | Terms |
| --- | --- | --- |
| GetWAD 2.9 in `getwad/` | Hippocrates Sendoukas | [getwad/COPYING](getwad/COPYING). Not MIT |
| `zserv`, `zdaemon.wad`, upstream `zserv.cfg`, `bots.cfg` | The ZDaemon Team | All rights reserved. Downloaded at install, under their terms |
| `bfg_training.wad`, `sounds_.wad` | their own authors | Bundled so the example can start, under their terms |

## Authors

- [@drkop](https://github.com/drkop) (doctor[iddqd], The IDDQD Team) writes and maintains this manager.
- The ZDaemon Team wrote the server, the original auto-restart script this grew out of, and the server configuration reference.
- Hippocrates Sendoukas wrote GetWAD. The Makefile and the two local changes (ini path, lowercase filenames) were added here, on top of upstream 2.9.
