# deploy

`deploy.sh` deploys a released version (GitHub Release `vX.Y.Z`) of one Disc Golf app on the VPS:

```
./deploy.sh deploy disc-golf-service 1.0.1   # download, verify SHA256SUMS, switch, restart, health check
./deploy.sh rollback disc-golf-service       # back to the previously deployed version
./deploy.sh status                           # current / previous version and service state of every app
./deploy.sh versions disc-golf-service       # downloaded versions
./deploy.sh install-unit disc-golf-service   # install/replace the systemd unit (does not start it)
./deploy.sh backup-db                        # dump the database to ~/dg-apps/backups/db-<date>.sql.gz
./deploy.sh backups                          # list database backups
```

Apps: `axion-api-gateway`, `axion-auth-service`, `disc-golf-service`, `axion-mail-service` (systemd services)
and `disc-golf-ui` (static files copied to the nginx web root).

Run it as the user that owns the apps (not root). It calls `sudo` for `systemctl`, `ss`, `journalctl` and `rsync`.

## What a deploy does

1. Downloads `<app>-<version>.jar|zip` and `SHA256SUMS` into `~/dg-apps/releases/<app>-<version>/`
   (skipped if already there) and verifies the checksum.
2. Prepares `<release>/app/` (`app.jar` for Java apps, the unzipped files for mail and UI).
3. Refuses to continue if the app port is held by a process that is not the app's systemd service
   (for example an old `nohup java -jar ...` process).
4. Points the `~/dg-apps/current/<app>` symlink at the new release and restarts the service
   (for the UI: `rsync --delete` into the web root).
5. Health check: the service is active, its main process listens on the app port, and it stays up
   for 10 seconds. A crash or restart during startup fails the check.
6. On failure it rolls back to the previous version automatically. If there is no previous version
   (first deploy with the script), the service is stopped.

Every deploy and rollback is appended to `~/dg-apps/deploy-history.log`.

| App | Kind | Port | Secrets (`EnvironmentFile`) |
|---|---|---|---|
| axion-api-gateway | jar | 24001 | - |
| axion-auth-service | jar | 24003 | `/etc/disc-golf/db.env` |
| disc-golf-service | jar | 25001 | `/etc/disc-golf/db.env` |
| axion-mail-service | dotnet | 24004 | `/etc/disc-golf/mail.env` |
| disc-golf-ui | static | - | - |

Settings (environment variables): `DG_APPS_DIR` (default `~/dg-apps`), `DG_WEB_ROOT`
(default `/var/www/html/app.disc-golf.pl`), `DG_HEALTH_TIMEOUT` (default 120 s), `GITHUB_OWNER`,
`DG_BACKUP_DATABASES` (default `disc_golf`), `DG_BACKUP_KEEP` (default 14).

## Database backup

Run `backup-db` before deploying a version with a database migration (Flyway runs it on startup).
It runs `sudo mariadb-dump --single-transaction` (no downtime), checks that the dump is complete,
saves it as `~/dg-apps/backups/db-<date>-<time>.sql.gz` (readable only by the app user) and deletes
backups beyond the newest `DG_BACKUP_KEEP`. Backups stay on the same server, so copy important ones
elsewhere.

Restore (overwrites the tables in the dump; stop the apps that use the database first):

```
sudo systemctl stop disc-golf-service axion-auth-service
zcat ~/dg-apps/backups/db-<date>-<time>.sql.gz | sudo mariadb
sudo systemctl start disc-golf-service axion-auth-service
```

## Server layout

```
~/dg-apps/
  releases/<app>-<version>/       downloaded artifact, SHA256SUMS, app/
  current/<app> -> ../releases/<app>-<version>
  current/<app>.previous          release used by `rollback`
  backups/db-<date>-<time>.sql.gz database backups (`backup-db`)
  deploy-history.log
/etc/disc-golf/                   root:root 700
  db.env, mail.env                root:root 600, never in git (see env/*.example)
  backup/                         unit files replaced by install-unit
/etc/systemd/system/<app>.service rendered from systemd/<app>.service.in
```

systemd reads the `EnvironmentFile` as root before starting the app as the app user, so the secrets
are not readable by other users and are not visible in `systemctl cat` or `ps`.

Logs go to journald: `sudo journalctl -u <app> -f`.

## One-time setup

Prerequisites: `java` (21), `dotnet` (ASP.NET Core 8 runtime), `curl`, `rsync`, `flock`, and `unzip` or `python3`.

```
git clone https://github.com/Mickss/Axion-scripts.git ~/Axion-scripts
sudo install -d -m 700 /etc/disc-golf
```

Create the secret files with `sudo` (for example `sudo nano /etc/disc-golf/db.env`), using the
`env/*.example` files as the template, then `sudo chmod 600 /etc/disc-golf/*.env`.

### Moving an app from `nohup java -jar` to systemd

Do one app at a time. The app is down between stopping the old process and the end of the deploy.

```
~/Axion-scripts/deploy/deploy.sh install-unit axion-api-gateway
pgrep -a java                      # find the PID of the old process
kill <PID>                         # wait until `pgrep -a java` no longer shows it
~/Axion-scripts/deploy/deploy.sh deploy axion-api-gateway 1.0.0
```

If the first deploy fails, the new service is stopped. Start the old jar again the way it was started before.

## Updating the script on the server

```
git -C ~/Axion-scripts pull
```

After a change in `systemd/*.service.in`, run `install-unit <app>` and then restart the app
(`sudo systemctl restart <app>`) or deploy a new version.
