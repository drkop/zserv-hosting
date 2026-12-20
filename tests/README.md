# Regression tests

Run the checkout inside the existing `zserv-deb13` sandbox, with the repository mounted at `/src`. Keep the build directory, test state and downloads in the container. See [AGENTS.md](../AGENTS.md) for sandbox and dependency rules.

```bash
docker exec zserv-deb13 bash -c '
  set -e
  build=$(mktemp -d)
  trap '\''rm -rf -- "$build"'\'' EXIT
  for script in /src/src/*.sh /src/scripts/*.sh /src/tests/*.sh; do bash -n "$script"; done
  make -C "$build" -f /src/src/getwad/Makefile
  python3 /src/tests/wad_download_test.py "$build/getwad"
  PYTHONDONTWRITEBYTECODE=1 python3 /src/tests/zserv_web_test.py
  mkdir "$build/static"
  make -C "$build/static" -f /src/src/getwad/Makefile static
  python3 /src/tests/release_layout_test.py "$build/static/getwad"
  python3 /src/tests/release_update_test.py "$build/static/getwad"
  bash /src/tests/install_modes_test.sh "$build/static/getwad"
'
```

The download checks use a local HTTP server and take a little over a minute because they exercise the production inactivity timeout. They cover mixed response-file switches, WAD source order, archive retries, managed IWAD upgrades and preservation of local files. The web checks use temporary configurations and isolated session names. The release checks verify the standalone scripts, shared installation helpers, archive, static binary, stable asset names, checksums and packaging exclusions.

For the browser regression, install `chromium` and `chromium-driver` in the sandbox, then run:

```bash
docker exec -e PYTHONDONTWRITEBYTECODE=1 zserv-deb13 python3 /src/tests/zserv_web_browser_test.py
```

This opens the slot page locally and exercises the visible mask fields, grouped Advanced checkboxes, presets and the Start form in the real browser.

The update check serves a locally packaged release and records every request. It checks tag pinning, API quota handling, hash-based selection, backups and rejection of damaged assets before replacement. It simulates TLS handshake failures for all three manager and GetWAD update commands, checks API digests and tagged files, and exercises the full release mirror as a fallback and as a trusted primary, plus the optional binary mirror.

The installer check needs root in the sandbox. It creates and removes a disposable user and crontab, serves the release assets over loopback, and downloads the current ZDaemon server binary once. The archive and pipe cases use that freshly provisioned engine in separate installation trees. The pipe case injects transfer failures to exercise curl retries, hash checks and incomplete-download cleanup. Fresh installations exercise the pinned tag API and the full mirror, including rejection of a damaged coop sample before any configuration or crontab changes.

The checkout case skips IWAD downloads while the samples are disabled, then enables `coop`, verifies that the manager fetched FreeDoom 0.12.1 using its shipped settings, and checks that ZDaemon loads MAP01. It compares `status` and `daemon status` at startup, during WAD fetching and after automatic and requested launches. It exercises individual and bulk server commands, recovery from an invalid port, and daemon restarts during both self-update and reinstallation with a live game process.