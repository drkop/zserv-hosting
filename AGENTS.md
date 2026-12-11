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
