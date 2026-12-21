# SonarQube Server 8.9 to 2026.5 LTA: upgrade scripts

These scripts upgrade a SonarQube Server zip installation on Linux, with systemd and Microsoft SQL Server, from 8.9 to 2026.5 LTA. The path has four hops: 8.9.10 to 9.9.9, then 2025.1.8, then 2026.1.9, then 2026.5.7. They were tested on RHEL 8.9 with SQL Server 2019; "What was checked" at the end says exactly what ran.

## How it works

You run one command, `sudo ./sonar-upgrade.sh`, and it repeats the same steps for each of the four versions. This works because of how a zip installation is laid out:

- Every version sits in its own folder: `/opt/sonarqube-8.9.10.61524`, `/opt/sonarqube-9.9.9.104369`, and so on.
- `/opt/sonarqube` is a symlink that points at the folder in use.
- The systemd unit starts SonarQube from that path (`java -jar /opt/sonarqube/lib/sonar-application-<version>.jar`).

A hop unpacks the next zip beside the running version, points the symlink at it, rewrites the `ExecStart` line of the unit (new jar, and the Java that version needs) and starts the service. The old folder stays on disk untouched. Keep it, and the database backup taken before the hop, until you have accepted the new version: a rollback needs both.

For each hop, in this order:

1. **Checks, while SonarQube is still running.** The zip and its checksum (a missing `.sha256` file only gives a warning), the Java binary, the symlink layout, that the running version is the one this hop starts from, and a dry run of `sonar-hop.sh`. Any problem stops the run before anything is changed.
2. **Stop** the service and confirm it is stopped.
3. **Back up the database** with your backup command (`backup-mssql.sh` by default). If it fails, the run stops with the old version still in place.
4. **Switch** (`sonar-hop.sh`): unpack the zip, write the new `sonar.properties` (database and listener settings carried over, plus `EXTRA_PROPERTIES_FILE`), point the symlink and the unit at the new folder.
5. **Start** the new version. It answers with `DB_MIGRATION_NEEDED` (or `UP` if there is nothing to migrate).
6. **Migrate**: the script calls `/api/system/migrate_db` and waits for `UP`. It gives up early if the status stays `DOWN`, comes back as `DB_MIGRATION_NEEDED`, or systemd reports that the service exited or is waiting to restart it.
7. **Check** that the server reports exactly the version the hop installed, then run your optional `POST_HOP_CMD`.
8. **Next hop.** Sonar's upgrade path goes through each long-term-active release in turn, so you cannot skip ahead to 2026.5.

If a step fails, the script stops there and tells you which of three states you are in: nothing changed, not switched yet, or switched (the new version may or may not have started). The next-step advice for each is in "If a hop fails" below. If your own `POST_HOP_CMD` fails, the new version is up and the script stops after it: fix the check, then continue with `--from` the next hop, or roll back. `sonar-rollback.sh` reverses a hop: it stops the service, restores the database backup taken before that hop, points the symlink and unit back at the earlier folder, and starts it.

**How the scripts find your database.** There are two separate connections, and both must point at the same database.

- SonarQube's own connection. The upgrade copies `sonar.jdbc.url`, `sonar.jdbc.username` and `sonar.jdbc.password` from the old `sonar.properties` into the new one, so every version connects to your database the way the old one did. The migration runs over that connection; the script only starts it and waits. If the old file has no username and password (for example with Windows integrated authentication), the scripts stop before they change anything.
- The backup and restore. `backup-mssql.sh` and `restore-mssql.sh` run `sqlcmd` from the SonarQube host, using the `DB_HOST`, `DB_NAME`, `DB_USER` and `SQLCMDPASSWORD` in your settings file, and the backup file is written on the SQL Server machine.

The scripts do not take the server or database name for the backup from the JDBC URL, but they compare the two before each hop, and stop before changing anything if `DB_HOST` or `DB_NAME` names a different server or database than `sonar.jdbc.url`. The comparison ignores case, treats `localhost` and the loopback address as the same, and also compares the instance name and the port when both sides give one. A URL without `databaseName` only gives a warning, because SonarQube then uses the default database of its login. If your backup address and the host name in the URL are two names for one server, set `DB_CHECK=0` in the settings file. Without this check SonarQube would upgrade one database while the backup copied another.

| File (in the order you use them) | What it does |
|---|---|
| `sonar-upgrade.conf.example` | Start here: copy it to `sonar-upgrade.conf` and edit it. The settings and their defaults. |
| `sonar-upgrade.sh` | The one you run. Runs the hops in order: checks, stop, your database backup, `sonar-hop.sh`, start, wait for the migration prompt, run the migration, wait for UP, check the version, your optional check. Stops at the first failure. `--check` checks the inputs and changes nothing. |
| `backup-mssql.sh`, `restore-mssql.sh` | SQL Server backup (`CHECKSUM`, then `RESTORE VERIFYONLY`) and restore. Replace them with your own procedure if you prefer. |
| `sonar-rollback.sh` | Goes back to an earlier version: stop, restore the database backup, switch to the earlier tree, start, check the version. |
| `sonar-hop.sh` | Called by `sonar-upgrade.sh` and `sonar-rollback.sh`; you do not run it yourself. One hop on the SonarQube host: checks the zip, unpacks it next to the running version, writes a fresh `sonar.properties` with the database and listener settings, points the symlink and the service at the new tree. Does not start it. |

## Before you start

- **Install layout.**
  - `/opt/sonarqube` must be a symlink to the active tree, with each version in its own folder beside it (`/opt/sonarqube-<full version>`). The full version has four parts, for example `8.9.10.61524`; `ls /opt/sonarqube/lib/sonar-application-*.jar` shows yours.
  - If `/opt/sonarqube` is a plain directory, convert it once with the service stopped: `sudo mv /opt/sonarqube /opt/sonarqube-<full version>`, then `sudo ln -s /opt/sonarqube-<full version> /opt/sonarqube`, check that the unit still points at `/opt/sonarqube/...`, and start the service again. The scripts refuse to run on a plain directory.
  - The systemd unit must start SonarQube with `java -jar .../sonar-application-<version>.jar`. With the default `UPDATE_UNIT=1`, the script replaces the whole `ExecStart=` line with `java -jar`, the new jar and `-Dsonar.log.console=true` (so SonarQube logs to the journal), and it rewrites the `Description=` line. Other options on that line, such as `-Xmx` or other `-D` flags, are dropped: move them to `EXTRA_PROPERTIES_FILE` as `*.javaOpts` settings.
  - If your unit starts SonarQube another way, set `UPDATE_UNIT=0` and switch Java in the unit yourself. In that mode run one hop at a time (`sudo ./sonar-upgrade.sh 1`, then 2, and so on), change the unit's Java before hop 1 (to 17) and before hop 3 (to 21), and do the same by hand before a rollback: `sonar-rollback.sh` does not change the unit then.
- **Zips.** Put the four zips and their `.sha256` files in `/opt/staging`, named `sonarqube-enterprise-<full version>.zip` (set `ZIP_PREFIX` for another edition). The test runs downloaded them from `https://binaries.sonarsource.com/CommercialDistribution/sonarqube-enterprise/`. The versions are the ones listed at the top; to use a newer patch release of the same line, change its version in `HOPS` in your settings file and download that zip instead.
- **Java.** Java 17 for hops 1 and 2, Java 21 for hops 3 and 4. On RHEL 8 the validated run installed `java-17-openjdk-headless` and `java-21-openjdk-devel`. 2026.1 needs a full JDK and drops Java 17 on the server. Keep Java 11 (`java-11-openjdk-headless`) until 2026.5 is accepted: a rollback to 8.9 needs it. Each Java install has its own certificate store, so certificates you imported into the old one (for LDAPS, SAML or your SQL Server) must be imported again into Java 17 and Java 21.
- **Tools and access.** Run as root on the SonarQube host. It needs `curl`, `unzip` and `sha256sum`. For `backup-mssql.sh` it also needs `sqlcmd` (Microsoft's `mssql-tools18`) and network access to the database port. `sqlcmd` checks the SQL Server certificate; set `SQLCMD_OPTS=-C` in the settings file if your host does not trust it. The login needs the right to back up and restore the database; the restore puts the database in single-user mode and replaces it, which may not work on a database in an Always On availability group; use your own procedure there. `BACKUP_DIR` is a folder on the SQL Server machine that the SQL Server service can write to.
- **Space.** Keep the database volume under 50% full, because a migration can temporarily double the database disk usage. Each hop leaves one more install tree in `/opt`, and the migrations also write to the SQL Server transaction log, so check that space too. Stop CI and scanner traffic for the whole window: each hop stops the service, and anything submitted while an intermediate version is up is lost on a rollback.
- **Settings and plugins.** Only the database settings and the listener host and port carry over. Everything else you set in `sonar.properties` (LDAP, SAML, proxy, `sonar.web.context`, `sonar.path.*`, the `*.javaOpts` memory settings, `sonar.secretKeyPath`) must go in a file named by `EXTRA_PROPERTIES_FILE`; it can hold passwords, so make it readable by root only. In the validated run LDAP sign-in returned 401 after every upgrade until the settings were re-applied. Third-party plugins do not carry over either: install a release that supports the target version, or leave the plugin out.

## Run it

Do steps 1 to 3 on a copy of your instance first (see step 4), then repeat them on the real one in the maintenance window.

1. Copy the folder to the host and keep it writable by root only: the scripts run as root, and they run the commands you put in the settings file. Copy `sonar-upgrade.conf.example` to `sonar-upgrade.conf` in the same folder and edit it. `BACKUP_CMD` and `RESTORE_CMD` are required and point at the SQL Server scripts in the example; uncomment and fill in the `DB_*` lines they read, and add `JDBC_FIX` (see below) if you expect the certificate error. For a large database, raise `MIGRATION_TIMEOUT`. If the backup login's password goes in that file as `export SQLCMDPASSWORD=...`, run `chmod 600 sonar-upgrade.conf`: `sudo` drops variables exported in your own shell, so they would never reach the backup, and the file keeps the password out of your shell history and the process list. Also set `SONAR_USER` in that file to the account that owns your install tree (default `sonarqube`). The scripts only check that the account exists, and a wrong one would become the owner of every new tree.
2. Try the backup once by hand, with the settings from that file, and look at the file it makes: `sudo bash -c 'here=$PWD; . ./sonar-upgrade.conf; HOP_NUMBER=0 HOP_VERSION=trial bash -c "$BACKUP_CMD"'`. The backup is `COPY_ONLY`, so it does not disturb your own backup schedule. The backup file is on the SQL Server machine, in `BACKUP_DIR`; delete the trial file there afterwards, and make sure that folder has room for one backup per hop (the validated run's backups were 25 to 60 MB each).
3. Check the inputs. This changes nothing, but it does not test your backup command, the database login, disk space or `POST_HOP_CMD`:

   `sudo ./sonar-upgrade.sh --check`

4. Rehearse on a copy of your instance: restore a backup of your database onto a second SQL Server database and a second host, and run everything on that. Before you start, check that the copy's `sonar.properties` and the `DB_HOST` and `DB_NAME` in your settings file all name the copy's database, not production: the upgrade stops the service and restores over the database it is pointed at. Then, in the maintenance window and inside `tmux` or `screen` so that a dropped SSH session cannot interrupt a hop (neither is installed on RHEL 8.9 by default: `sudo dnf install tmux`):

   `sudo ./sonar-upgrade.sh`

   One hop only: `sudo ./sonar-upgrade.sh 2`. A hop and every hop after it: `sudo ./sonar-upgrade.sh --from 2`. The log is written to `LOG_DIR`.

Sonar documents two settings for the SQL Server JDBC URL: "If your Microsoft SQL Server does not support encryption, you must add `encrypt=false`", and "If your Microsoft SQL Server requires encryption but you do not want SonarQube to validate the certificate, you must add `trustServerCertificate=true`". In the validated run the first start on hop 1 failed with `PKIX path building failed` and `;encrypt=false` fixed it on SQL Server 2019. Choose the setting that matches your server, and set `JDBC_FIX=encrypt=false` or `JDBC_FIX=trustServerCertificate=true` (no leading semicolon) to have it applied on hop 1, only when that error is in the service log (this needs the unit's default console logging). It is empty by default, so the script does not change your connection security unless you ask it to.

## If a hop fails

The script stops at the first failed step and never restarts the old version by itself: the database may already be migrated. After the service was stopped, a failure can leave SonarQube running but not usable (status `DB_MIGRATION_NEEDED`, `DB_MIGRATION_RUNNING` or `DOWN`); the log shows the status. Read the log and the service log first. Check which version the link points at (`readlink -f /opt/sonarqube`) before you start anything, then choose. The commands below use the default service name `sonarqube` and the address `http://localhost:9000`; use your own if you changed them in the settings file.

- **The hop failed before the switch** (the log says the install was NOT switched: the backup or `sonar-hop.sh` failed; if the service did not stop, nothing was changed and the old version is still running). The link still points at the old version. Fix the cause, start the old version (`sudo systemctl start sonarqube`), remove `/opt/sonarqube-<new full version>` if it was left behind, and run the same hop again: `sudo ./sonar-upgrade.sh <same hop number>`.
- **Continue** (the hop failed after the switch). Fix the cause. If the new version is not running, start it: `sudo systemctl start sonarqube`. If its status is `DB_MIGRATION_NEEDED`, run the migration: `curl -s -X POST http://localhost:9000/api/system/migrate_db`, and wait until `curl -s http://localhost:9000/api/system/status` shows `UP` with the version you expect. Then run the remaining hops: `sudo ./sonar-upgrade.sh --from <next hop number>` (after hop 4 there is nothing left to run). For a certificate error on hop 1, first add the setting from the previous section to the database line of the new tree's `sonar.properties` (only root and the `sonarqube` account can read it), for example: `sudo sed -i -E '/^sonar.jdbc.url=/{s/;encrypt=[^;]*//g;s/$/;encrypt=false/;}' /opt/sonarqube/conf/sonar.properties`; then start the service and run the migration as described here. This path ran on RHEL 8.9, with the later hops started one at a time (`sudo ./sonar-upgrade.sh 2`, then 3, then 4).
- **Roll back.** The restore replaces the whole database, so anything written after the backup is lost, and it disconnects every session. Check the server, the database and the backup file before you run it. Use the backup taken before the hop you are undoing, or the one taken before hop 1 to go all the way back to 8.9. The backup path is printed by `backup-mssql.sh` ("backup verified: ..."). The earlier tree must still be in `/opt`:

  `sudo ./sonar-rollback.sh 8.9.10.61524 /usr/lib/jvm/jre-11-openjdk/bin/java /var/opt/mssql/backup/sonarqube-pre-9.9.9.104369-20261221T141432Z.bak`

  The first argument is the full version you are going back to (check `ls /opt`), the second is the Java that version runs on (Java 11 for 8.9, Java 17 for 9.9.9 and 2025.1.8, Java 21 for 2026.1.9), and the third is the path of the backup file on the SQL Server machine, ending in `.bak` and without spaces. If you moved `sonar.path.data` out of the install folder, rehearse a rollback first: the scripts do not touch that folder.

  The backup must be the one taken before the hop you are undoing (the file name carries the version the hop upgraded to), and the version you give must be the one that backup holds. If the restore ran but the switch then failed, the database and the install are out of step: do not start the service; fix the cause and run the same rollback command again, which restores again and then switches.

  Trees of the later versions stay on disk; remove them (`/opt/sonarqube-<later full version>`) before you run the upgrade again, because `sonar-upgrade.sh` refuses to start a hop whose tree exists.

In an earlier validation run on the same environment, eight rollbacks to 8.9.10 (six from 2026.5.7, one from 9.9.9, one from 2025.1.8) took 27 to 32 seconds from the completed stop to UP, restore included. Those ran on a small database (about 45 MB), without FIPS mode, and only one was followed by a comparison of the data, so expect longer on a large database and check your data after a rollback.

## After the upgrade

Check your quality gates and settings after the upgrade. On the test instance the default quality gate changed from "Sonar way" to "Sonar way (legacy)", the five projects that used "Sonar way" moved with it with their conditions and status unchanged, and the migration deleted the setting `sonar.lf.aboutText`.

Three things stay with you. Update custom quality profiles that use rules Sonar removed. Move scanners and CI agents to Java 21 (Sonar's 2026.5 release notes: "Starting with version 2026.4, Java 21 is required" when JRE auto-provisioning is not used). Update your CLI and scanner versions.

Once you have accepted the new version, you can remove the old install trees in `/opt`, the SQL Server backups, and the Java versions you no longer need.

## What was checked

- **Run on a real host.** These scripts, as packaged, ran on RHEL 8.9 with SonarQube Server 8.9.10 Enterprise (zip installation) and SQL Server 2019, without FIPS mode, on two days (2026-12-18 and 2026-12-21). On the second day the final package ran end to end: `sonar-rollback.sh` back to 8.9.10, then one `sudo ./sonar-upgrade.sh` with `JDBC_FIX=encrypt=false` set. It took the instance through all four hops to 2026.5.7 in 6 minutes 32 seconds, with migrations of 42, 73, 57 and 87 seconds and a verified `COPY_ONLY` backup before each hop. The check that `DB_HOST` and `DB_NAME` match `sonar.jdbc.url` ran on the 8.9.10 host: matching settings passed, and a wrong database name, a wrong server and a wrong port were each refused before anything changed. An earlier run that day, before one fix to the restore check, needed a second rollback attempt, which is the path "If a hop fails" describes. On hop 1 it met the certificate error and applied the setting by itself. On the first day, the data then matched the 8.9 snapshot in all 76 sections compared, with the expected differences listed in the comparison: two custom quality profiles changed in rule content because Sonar removed rules, the default quality gate changed to "Sonar way (legacy)", and one setting was deleted. A rollback from 2026.5.7 to 8.9.10 was UP again about 30 seconds after the stop, on a database of about 120 MB. The same path without `JDBC_FIX` also ran: hop 1 stopped on the certificate error, the steps in "If a hop fails" got it moving, and hops 2 to 4 were then run one at a time. Sonar keeps the logs and the comparison from these runs and can share them on request. The live runs showed two mistakes that the simulated tests could not, and both are fixed: a check after the restore failed on a collation difference in `master`, and a start failure took 5 minutes to be reported.
- **Not run on a real host.** The warning when only one side names a SQL Server instance, `--from`, the other failure cases (a failing backup, a failed stop, a wrong service user), a restore that fails half way, FIPS mode, and large databases. These were checked with ShellCheck and a harness of 111 checks that runs the scripts against a simulated install tree (it passed on macOS and on Rocky Linux 8 with bash 4.4 and GNU sed, the versions on RHEL 8).
- The snapshot comparison used to check that the data was carried over (76 sections) is not included. It is built around the validation instance's data and would need rewriting for yours.

These scripts are an example to adapt, provided as is. They are not part of the SonarQube product and are outside the scope of Sonar Support. Read them, and rehearse on a copy of your instance, before you run them as root.
