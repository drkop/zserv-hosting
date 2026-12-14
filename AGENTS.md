# zserv-hosting

## Tests run in the Debian 13 sandbox

Do not test this project on the host. The host is Ubuntu and is not the
target, and sudo there asks for a password.

Run tests inside the isolated Debian 13 sandbox, the Docker container
`zserv-deb13` (image `zserv-debian13-test`, Debian 13 / trixie). sudo works
there without a password, including `sudo -n`, so install whatever the test
needs instead of stubbing around a missing package:

```bash
docker exec zserv-deb13 sudo -n apt-get update
docker exec zserv-deb13 sudo -n apt-get install -y <packages>
```

Keep test home directories, crontab changes, and downloads inside that
container. Do not write them onto the host and do not touch the host user's
real crontab.

If the container is not running, start the existing one. Do not invent a
second sandbox while `zserv-deb13` is available.

## A getwad version bump bumps the manager

`getwad/VERSION` and `MANAGER_VERSION` in `zserv_manager.sh` move together.
When you change `getwad/VERSION`, raise `MANAGER_VERSION` in the same change,
one patch step, unless that change already raised it. The release tag is
`v<MANAGER_VERSION>`, and the release job refuses a tag that does not match
the script.

## Tests run the code in the tree

Build and run the sources in this checkout. A binary, script, or ini copied
into the sandbox earlier is stale. The exception is a test whose subject is
an upgrade: that one starts from the old version on purpose.

## Wad files come from the manager

A test does not download a wad itself, and it does not copy a wad into
`wads/` to stand in for a download. `start` and `restart` fetch every name
in `-iwad`, `-file` and `optional_wads` through the manager, which calls
`getwad` for anything that is not a FreeDoom or Blasphemer file. Put the
server configs in place, leave `wads/` empty of those names, and run
`zserv_manager.sh`. The file that lands in `wads/` is the one the manager
fetched. A wad you downloaded beside the test does not count.

## Docs describe the current behavior

README and the docs are instructions for someone using the project as it is
now. They are not a changelog and not a record of how the code got here.

Write what the reader does and what happens. Leave out what the software no
longer does, what it never did, and what an earlier version used to do.
"It does not write crash.log", "it never compiles", "it no longer uses a
symlink" are history. If a behavior was removed, that belongs in the commit
message or a changelog, not in the guide.

Say a limitation only when the reader would otherwise do the wrong thing:
"give each server its own port", "point -iwad at blasphem.wad". Phrase it as
the action, not as a defense of the implementation.

Prefer one place for each fact. A command list, a layout tree, or a table
already said it; a following paragraph should not say it again, and should
not say the inverse. Use the reader's own actions ("you", "your file")
instead of the implementation's refusals ("the manager will not", "this tree
never"). Internal reasons, inode details, and rejected alternatives stay in
the code comments.
