# zserv-hosting

Runs ZDaemon servers for one user. The installer puts `zserv_manager.sh` on your `PATH`. One daemon owns every server: each gets its own `tmux` or `screen` session, and the daemon brings a dead one back. `start`, `stop` and `restart` are requests to that daemon. The same tool updates itself, the `zserv` binary and `getwad`, and rotates logs. Cron keeps the daemon running.

The Linux `zserv` from ZDaemon is 32-bit. On a 64-bit machine, install the i386 loader and C++ runtime yourself. When something is missing, the manager prints the install command for your distribution. The kernel option `IA32_EMULATION` is on by default.

Official builds: <https://www.zdaemon.org/?CMD=downloads>

## What you need

bash 4 or newer, python 3, a user crontab, and:

```text
curl  tar  unzip  strings (binutils)  crontab  flock  gzip  install  sha256sum  python3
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

`releases/latest/download/` selects the installer GitHub marks latest. Each published installer uses its own release tag for `SHA256SUMS` and all project files. It checks the files before installing the manager, GetWAD and the `example` and `coop` server configurations. It obtains the engine separately from ZDaemon. Follow [Try the cooperative server](#try-the-cooperative-server) to start playing.

From a checkout, the installer copies the source script and templates and builds `getwad`:

```bash
git clone https://github.com/drkop/zserv-hosting.git
cd zserv-hosting
./src/zserv_manager_install.sh
```

To select a specific release, download its `zserv_manager_install.sh` from **Assets** and run it in an empty directory. The installer retries transient connection and transfer failures with `curl`. Alternatively, unpack `zserv-hosting-v<version>.tar.gz` and run `./zserv_manager_install.sh` in the unpacked `zserv-hosting/` directory. The archive includes checksums for its files.

Run the release installer again to fetch only missing or changed files. It keeps existing server configurations, enable/stop markers, WADs and unrelated crontab entries. It adds `~/bin` to `PATH` in `~/.profile` for new login shells. Release builds of GetWAD are statically linked.

If `~/bin/zserv_manager.sh` is already a different script, the installer stops. `--force` replaces it. When `MANAGER_VERSION` in the new file differs from the one that was installed, and the daemon is running, the daemon is stopped and started again from the new script. Server sessions stay as they are. The same version does not restart the daemon. The previous script stays beside the new one as `zserv_manager.sh.<old>`:

```bash
./src/zserv_manager_install.sh --force
# or, from the release:
curl -fsSL https://github.com/drkop/zserv-hosting/releases/latest/download/zserv_manager_install.sh | bash -s -- --force
```

## Commands

```text
zserv_manager.sh daemon start           run the daemon, or do nothing if it is already up
zserv_manager.sh daemon stop            stop the daemon; server sessions stay as they are
zserv_manager.sh daemon restart         stop the daemon, then start it
zserv_manager.sh daemon status          whether the daemon is up, then each server
zserv_manager.sh enable <name>|--all    enable configured servers and start the daemon if needed
zserv_manager.sh disable <name>|--all   disable configured servers so the daemon stops them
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

`start` and `restart` return as soon as the daemon has accepted the request. The daemon fetches the WADs and checks the port for one server at a time. Follow each launch on that server's `status` line:

```text
⏳ downloading wads
🟢 running (tmux)
🔴 wads not found
🔴 port unavailable
⚪ waiting
⏳ starting
```

The number after the name is the server's `-port`. Both `status` and `daemon status` show WAD progress above the list. `waiting` means the server is still in the queue. For `wads not found`, check the missing files in `wads/`. For `port unavailable`, choose a port free on both TCP and UDP in the server's `.rsp` file. The daemon continues with other servers and retries failed launches on a later pass. A running server stays up when the daemon restarts.

`getwad` is given every missing name for that server at once. It reads a zip's directory before downloading it, and one download installs every requested member that archive holds. Its log names each file it installed and each file it did not find. The summary after that is the files still missing from `wads/`.

`update` selects one release for the manager and GetWAD. The manager compares installed files with that release's `SHA256SUMS` and verifies each download before replacing files. `update-self` refreshes the manager alone, including a changed script with the same version. Keep local settings in the environment. The previous script is saved as `zserv_manager.sh.<old>`; a version change restarts a running daemon and keeps its server sessions.

The manager and release installer retry connection failures, including TLS handshake failures (`curl: (35)`), and interrupted transfers with increasing delays. This also applies to ZDaemon, FreeDoom and Blasphemer downloads.

By default, `update`, `update-self` and `update-getwad` use GitHub's API to select a release. If the API hits its rate limit or the connection repeatedly fails, the manager reads the tag from the latest `SHA256SUMS` instead. If the release server is unreachable, the API can supply checksums and source files from the selected tag. The compiled `getwad` gets up to six attempts when it has no [mirror](#release-mirror).

`update-zserv` stops running servers when the downloaded binary is a different version. The old binary stays as `bin/zserv.<old>`. `zdaemon.wad`, `bots.cfg` and `zserv.cfg` are replaced, and each previous file stays as `<name>.<new>.saved`. Enabled servers are started again.

`update-getwad` checks the binary, version file and search list separately. It preserves a newer installed GetWAD and local edits to `getwad.ini`. The stock search list is tracked by `bin/.getwad.ini.sha256`. To restore the release defaults, move your `getwad.ini` aside and run `update-getwad`.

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
├── wads/                 downloaded and operator-supplied WADs
├── logs/                 daemon.log, update.log, rotate.log
└── run/                  manager.sock, manager.pid, daemon.lock, activity
```

`INSTALL_DIR` moves the whole tree. The other paths are the variables in [Environment](#environment). A normal install leaves them all at the defaults.

## A server

Each directory under `cfg/` is one server. ZDaemon runs one instance per directory, so the directory name is both the session name and the basename of the two config files. Stick to letters, digits, `.`, `_` and `-`, and give every server its own `-port`.

From the checkout root, copy the server templates:

```bash
name=duel
base="${INSTALL_DIR:-$HOME/zserv-hosting}"
mkdir -p "$base/cfg/$name"
cp templates/server/template.cfg "$base/cfg/$name/$name.cfg"
cp templates/server/template.rsp "$base/cfg/$name/$name.rsp"
```

If you unpacked a release archive, copy `template.cfg` and `template.rsp` from the archive root instead. In the response file, set `-cfg` to `$name.cfg` and give the server its own `-port`. Then:

```bash
~/bin/zserv_manager.sh start duel
~/bin/zserv_manager.sh status
tmux a -t duel          # or: screen -r duel
```

Use `disable <name>` to set `nostart` and `enable <name>` to remove it. Pass `--all` to change every server under `cfg/`. The daemon applies the change on its next pass; enabling starts the daemon if needed. If the daemon is down when you disable a server, the marker takes effect when the daemon next starts. A server you explicitly stopped keeps its `stopped` marker until you use `start` or `restart` after enabling it.

### Try the cooperative server

The installer supplies `coop` and `example` disabled by default. Check that the port in `cfg/coop/coop.rsp` is free (default: `10667`), then run:

```bash
~/bin/zserv_manager.sh enable coop
~/bin/zserv_manager.sh status
```

On the first launch, the manager fetches `freedoom2.wad` if it is missing and opens MAP01 in cooperative mode. Use `disable coop` when you want to take it offline. Both samples have RCON disabled; set a private `rcon_password` if you need remote administration.

`start` fetches the wads and then hands the window to `zserv`, so attaching shows the `zserv` console. After `zserv` exits the window stays. The daemon sees the dead pane and opens a fresh one. A change to `<name>.cfg` or `<name>.rsp` restarts that server once the file has sat still for a few seconds.

## Wads

Write wad names in lowercase in `-iwad`, `-file` and `optional_wads`. `zserv` opens the file under that exact name. The manager reuses complete files in `wads/` and checks each requested `.wad` header, directory and data bounds. If a requested file is empty or fails that check, the manager removes it and tries to fetch it again. Keep your own copy of any IWAD that you supply. The summary lists files you still need to provide.

Downloads are staged and checked before they appear under their final names. If a transfer is interrupted, retry `start`, `restart` or `getwads` to clear abandoned staging and fetch missing files. Keep the hidden `.zserv-wad.lock` file in place so concurrent downloads use the same lock. The check detects incomplete WAD structure, not every possible alteration to the contents.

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
| Anything else | [GetWAD](docs/server-reference.md#getwad) searches the configured sources for the missing names. |

To replace a FreeDoom stand-in with a commercial IWAD you own, place the real file under the commercial name by replacing the file rather than overwriting its contents.

When the configured FreeDoom or Blasphemer release changes, the manager refreshes the files it installed and keeps valid copies you supplied yourself. A running server uses the files it already opened until its next start.

`auto_altwads 1`, the zserv default, lets a FreeDoom client join a server that loaded the commercial IWAD.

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

## Repository layout

| Directory | Contents |
| --- | --- |
| `src/` | Manager, installer, experimental web app and GetWAD sources |
| `templates/` | Default server, GetWAD and web configuration files |
| [`examples/`](examples/README.md) | Sample server, GetWAD and web-slot configuration |
| [`tests/`](tests/README.md) | Debian 13 regression tests |
| `scripts/` | Release packaging |
| `docs/` | Server reference, upstream references and project decisions |

For checkout-only web testing, use the [web setup guide](docs/web-development.md) and [decision log](docs/web-decisions.md).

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
| `GETWAD_DOWNLOAD_BASE` | `https://github.com/<GETWAD_REPO>/releases/download`; trusted primary for release files and checksums |
| `RELEASE_PRIMARY_BASE` | unset; [trusted release mirror](#release-mirror) for version selection, checksums and files instead of GitHub |
| `RELEASE_MIRROR_BASE` | unset; [fallback for the whole release](#release-mirror) |
| `GETWAD_MIRROR_BASE` | unset; overrides `RELEASE_MIRROR_BASE` for the `getwad` binary only |
| `ZSERV_DOWNLOADS_URL` | the ZDaemon downloads page |

## Release mirror

Publish the complete output of `scripts/package-release.sh` under `vX.Y.Z/` on your mirror. Use the same files as the GitHub release, including the packaged installer, public `SHA256SUMS`, archive and licenses. Check them with `sha256sum -c SHA256SUMS` before pointing `latest/` at that directory.

For **fallback downloads**, export `RELEASE_MIRROR_BASE` with the parent URL. After three failed connections the installer and manager can fetch the remaining files from the mirror. They still check each file against the primary manifest or GitHub's published digests.

For **installation and updates without GitHub**, use `RELEASE_PRIMARY_BASE` only with a server you trust to supply executable code and checksums. Replace the example URL and run in an empty directory:

```bash
export RELEASE_PRIMARY_BASE=https://example.org/zserv-hosting
curl -fsSL "$RELEASE_PRIMARY_BASE/latest/zserv_manager_install.sh" -o zserv_manager_install.sh &&
    bash ./zserv_manager_install.sh
```

Use the same environment variable for subsequent updates, including in cron. The manager reads `latest/SHA256SUMS` once and downloads from the versioned directory. You can also unpack `zserv-hosting-vX.Y.Z.tar.gz` from the mirror and run the enclosed installer. The engine comes from ZDaemon and the manager fetches WADs at server startup.

## Cutting a release

Commit the release version in `src/zserv_manager.sh`, then push a matching `vX.Y.Z` tag. Use `src/getwad/VERSION` to version GetWAD independently.

```bash
version=$(sed -n 's/^MANAGER_VERSION="\([0-9.]*\)"$/\1/p' src/zserv_manager.sh)
git tag "v$version"
git push origin HEAD
git push origin "v$version"
```

The [release workflow](.github/workflows/release.yml) builds static GetWAD and runs [`scripts/package-release.sh`](scripts/package-release.sh). Packaging stamps the standalone installer with the tag and embeds the manager's download and verification functions. The GitHub assets and the manual-install archive provide the core manager, installer, server templates, the coop configuration, GetWAD with its configuration and version, and licenses. Check the standalone assets and archive against `SHA256SUMS`.

## License

The manager, the example templates and this documentation are MIT. See [LICENSE](LICENSE).

| Work | Author | Terms |
| --- | --- | --- |
| GetWAD 2.9 in `src/getwad/` | Hippocrates Sendoukas | [GetWAD license](src/getwad/COPYING). Not MIT |
| `zserv`, `zdaemon.wad`, upstream `zserv.cfg`, `bots.cfg` | The ZDaemon Team | All rights reserved. Downloaded at install, under their terms |

## Authors

- [@drkop](https://github.com/drkop) (doctor[iddqd], The IDDQD Team) writes and maintains this manager.
- The ZDaemon Team wrote the server, the original auto-restart script this grew out of, and the server configuration reference.
- Hippocrates Sendoukas wrote GetWAD. This repository maintains its Unix build and release integration.
