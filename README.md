# all-inkl-nc-updater

Autoupdater for nextcloud installations of all-inkl.com customers

Fork of [dartcafe/all-inkl-nc-updater](https://github.com/dartcafe/all-inkl-nc-updater) with stricter error handling and some opinionated settings. If you only need the basic updater, use the original.

This script

- sets memory_limit, upload_max_filesize and max_execution_time in .user.ini, if not set yet
- adds missing OPcache lines to .user.ini and sets `opcache.enable` on every run
- makes sure, missing indices and columns are added (before updates and again after a core update)
- updates apps, if available
- updates the nextcloud instance
- sets preview size, limits and JPEG quality (see below)
- supports multiple instances inside one hoster account
- checks the configured paths first and stops at the first failed command

## Settings you should check

All settings are variables at the top of `update.sh`:

| Variable | Default | Meaning |
| --- | --- | --- |
| `php_vs` | `85` | PHP CLI version, `85` calls `php85` |
| `php_memory_limit` | `1024M` | used for occ and for .user.ini |
| `upload_max_filesize`, `max_execution_time` | `2048M`, `800` | only written if missing |
| `enable_opcache_in_user_ini` | `0` | forces `opcache.enable` to 0 or 1 |
| `preview_max_x`, `preview_max_y` | `1024` | largest preview in pixels |
| `preview_max_memory`, `preview_max_filesize_image` | `1024`, `256` | limits in MB |
| `preview_jpeg_quality` | `75` | JPEG quality of previews |

**Previews:** the script overwrites existing preview settings. When size or quality differ from the last run, it runs `occ preview:cleanup` once. This deletes all generated previews, not your files; Nextcloud creates them again on demand. The applied values are stored in `.preview-profile.<installation>` next to the script.

Make sure, that this script runs on your installation. It works for me. Use it on your own risk!
Before the first run, edit your installations.txt as described below and in the updater script.
To update call the update.sh file

# Cleaning up after updates: remove-backups.sh

A separate, interactive script for one installation. Run it by hand after a successful update; it can take a long time on large instances.

```shell
chmod 744 remove-backups.sh
./remove-backups.sh                        # the only entry of installations.txt
./remove-backups.sh domain.com/nextcloud   # or name the installation
```

Without asking, it

- rescans all user files (`occ files:scan --all`) and adds missing indices and columns
- runs `occ maintenance:repair` and works off orphaned calendar/contact rows
- cleans up the calendar trash bin past its retention time
- **sets `activity_expire_days` to 30** and deletes older activity entries
- runs `OPTIMIZE TABLE` on the `calendarchanges` and `activity` tables (MySQL/MariaDB only)

After a confirmation (y/n) each, it

- deletes the backups of the Nextcloud updater. You need them to go back to the previous version, so check your updated instance first
- deletes **all file versions of all users** (`occ version:cleanup`)

The trash bin is only shown, not emptied. Like `update.sh`, the script calls `php85`; change `php_vs` at the top if needed.

# Important changes

- Moved the installations.txt to the script directory
- Patching $evalScriptAllowed is not necessary anymore and got removed
- Added remove-backups.sh 2.0
- 0.8: path checks, Windows line endings in installations.txt allowed, indices are also added after a core update
- 0.7: preview settings
- 0.6: OPcache lines in .user.ini
- 0.5: stops at the first failed command

# Installation

## Via git (recommended)

- log into your server via ssh
- create a new directory in your account i.e. /helpers
- cd into it
- clone the repository
- make the script executable
- create the definition file
  ```shell
  mkdir helpers
  cd helpers
  git clone https://github.com/Playnary/all-inkl-nc-updater.git
  chmod 744 ./all-inkl-nc-updater/update.sh
  touch ./all-inkl-nc-updater/installations.txt
  ```
- open installations.txt in your editor and enter your installations relative to your accounts root
  - i.e. if your install directory (nextcloud root) is /www/htdocs/w000000/domain.com/nextcloud
  - then add "domain.com/nextcloud" to the `installations.txt`
  - for multiple installations add more lines with the correct path to the installation (see [`installations.txt.sample`](https://github.com/Playnary/all-inkl-nc-updater/blob/master/installations.txt.sample))

## Get updates (via git)

- log in to your server via ssh
- cd into the script directory cloned by git (`helpers/all-inkl-nc-updater` in this example)
  ```shell
  cd helpers/all-inkl-nc-updater
  ```
- execute the following commands:
  ```shell
  chmod 644 update.sh
  git fetch
  git pull
  chmod 744 update.sh
  ```
- You may want to remove alloweval.txt
  ```shell
  rm ./alloweval.txt
  ```
