#!/bin/bash

# - @copyright Copyright (c) 2020 René Gieling <github@dartcafe.de>
# -
# - @author René Gieling <github@dartcafe.de>
# - @modified 2022-23 by Playnary <martin@playnary.de>
# - @modified 2025-03-27 by Playnary: strict errors, single update:check, skip blank lines, reset update flag per instance, eval removed
# - @modified 2026-04-01 by Playnary: OPcache in .user.ini (ensure static lines; toggle opcache.enable only)
# - @modified 2026-12-12 by Playnary: preview size/quality via occ, one-time preview:cleanup when these values change
# - @modified 2026-12-12 by Playnary: path checks, CRLF-safe installations.txt, DB indices after core update (ideas from dartcafe/all-inkl-nc-updater#6 by galonga)

# - @license GNU AGPL version 3 or any later version
# -
# - This program is free software: you can redistribute it and/or modify
# - it under the terms of the GNU Affero General Public License as
# - published by the Free Software Foundation, either version 3 of the
# - License, or (at your option) any later version.
# -
# - This program is distributed in the hope that it will be useful,
# - but WITHOUT ANY WARRANTY; without even the implied warranty of
# - MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# - GNU Affero General Public License for more details.
# -
# - You should have received a copy of the GNU Affero General Public License
# - along with this program. If not, see <http://www.gnu.org/licenses/>.

# Autoupdater 0.8 for nextcloud installation of all-inkl.com customers
# This script
# - @playnary added: streamlines output and errors, occ_run function with strict failure handling
# - @playnary added: uses customizable php version
# - sets the memory_limit in .user.ini
# - @playnary added: sets the upload_max_filesize and max_execution_time in .user.ini
# - @playnary added: OPcache lines in .user.ini (static keys ensured once; only opcache.enable toggled each run)
# - @playnary added: sets preview size, limits and JPEG quality; clears the preview cache once per changed profile
# - makes sure, missing indices and columns are added (before updates and again after a core update)
# - updates apps, if available
# - updates the nextcloud instance
# - @playnary added: checks file and cache integrity afterwards
# - supports multiple instances in one account

# @Playnary Roadmap for future version:
# - fixing opCache locally? -> currently not possible with AllINKL shared server configs
# - integration of a remove-backups script to delete the automatic backups after successful core upgrade -> exists as seperate script already

# HOW TO:
# 1. fill in installations.txt
# 2. Check all directories and PhP versions in this script below to make sure that this script runs on your installation. It worked for us.
# 3. automate this script via cron-job or run it via ssh
# ! Use it at your own risk !

set -euo pipefail

# define the php version
php_vs="85"
php_bin="php${php_vs}"

script_dir=$(dirname "$0")
# get account directory from username (/www/htdocs/w000000 in the example above)
# This is especially for all-inkl.com, other providers may need another strategy
account_base="/www/htdocs/${USER//ssh-}"

# define file with list of installation directories
# see installations.txt.default
# set your installation directory under your root account
# i.e. if your install directory (nextcloud root) is /www/htdocs/w000000/domain.com/nextcloud
# then add "domain.com/nextcloud" to the installations.txt
installations="${script_dir}/installations.txt"

# define the php_memory_limit, max_execution_time and upload_max_filesize
max_execution_time="800"
upload_max_filesize="2048M"
php_memory_limit="1024M"

# OPcache in Nextcloud root .user.ini: static opcache.* lines are appended once if missing;
# each run only forces opcache.enable to 1 or 0 (see enable_opcache_in_user_ini).
# Currently allInkl uses opcache.* in .user.ini; but it is not configured properly. To prevent error-messages, toggle off.
enable_opcache_in_user_ini=0

# Previews: the Photos app/viewer shows previews, never the original file.
# Sizes in pixels, limits in MB. preview_jpeg_quality is app config (core ignores it in config.php).
# Every viewed image gets a stored max preview, so larger values cost disk space.
preview_max_x=1024
preview_max_y=1024
preview_max_memory=1024
preview_max_filesize_image=256
preview_jpeg_quality=75


function logger()
{
    local text="$1"
    if [[ "${text}" != "" ]] ; then
			echo -e "\e[33m${text}\e[0m"
    fi
}


function test_installations() {
    if [[ ! -f "${installations}" ]]; then
        logger "- installations.txt missing"
        exit 1

       else
       	logger "- installations.txt found"
    fi
}


# Stop before anything is changed if the configured path is not a Nextcloud root.
function check_installation() {
	case "/${install_dir}/" in
		//*|*/../*)
			logger "- ERROR: path must be relative and stay below ${account_base}: ${install_dir}"
			exit 1
			;;
	esac

	local required
	for required in occ config/config.php updater/updater.phar; do
		if [[ ! -f "${nc_base}/${required}" ]]; then
			logger "- ERROR: ${nc_base}/${required} not found, check installations.txt"
			exit 1
		fi
	done
}


# Run occ with strict failure handling (exits script on non-zero).
function occ_run() {
	logger "- run occ $*"
	if ! "${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" "$@"; then
		logger "- ERROR: occ failed: $*"
		exit 1
	fi
}


function occ_add_indices()
{
	# occ db:add-missing-indices and :add-missing-columns is called blind
	occ_run db:add-missing-indices
	occ_run db:add-missing-columns
	occ_run db:add-missing-primary-keys
	occ_run -n db:convert-filecache-bigint
}

function set_php_limit()
{
	# set memory_limit to $php_memory_limit, if no memory_limit is set
	if [[ -f "${nc_base}/.user.ini" ]] && grep -q "memory_limit" "${nc_base}/.user.ini"; then
		logger "- leave ${nc_base}/.user.ini untouched, memory_limit is already set"
	else
		echo "memory_limit=${php_memory_limit}" >> "${nc_base}/.user.ini"
		logger "- ${nc_base}/.user.ini memory_limit=${php_memory_limit} added"
	fi
}

function set_uploadsize_executiontime()
{
	# set, if is not set
	if [[ -f "${nc_base}/.user.ini" ]] && grep -q "upload_max_filesize" "${nc_base}/.user.ini"; then
		logger "- leave ${nc_base}/.user.ini untouched, upload_max_filesize is already set"
	else
		echo "upload_max_filesize=${upload_max_filesize}" >> "${nc_base}/.user.ini"
		logger "- ${nc_base}/.user.ini upload_max_filesize=${upload_max_filesize} added"
	fi

	if [[ -f "${nc_base}/.user.ini" ]] && grep -q "max_execution_time" "${nc_base}/.user.ini"; then
		logger "- leave ${nc_base}/.user.ini untouched, max_execution_time is already set"
	else
		echo "max_execution_time=${max_execution_time}" >> "${nc_base}/.user.ini"
		logger "- ${nc_base}/.user.ini max_execution_time=${max_execution_time} added"
	fi
}


# Append one line to .user.ini if no line matches the extended regex (key at line start).
function user_ini_ensure_line() {
	local f="$1"
	local pattern="$2"
	local line="$3"
	if [[ -f "$f" ]] && grep -qE "${pattern}" "$f"; then
		return 0
	fi
	echo "${line}" >> "$f"
}


# Set opcache.enable to 0 or 1 (replace existing line or append).
function user_ini_set_opcache_enable() {
	local f="$1"
	local val="$2"
	if [[ -f "$f" ]] && grep -qE '^[[:space:]]*opcache\.enable[[:space:]]*=' "$f"; then
		local tmp
		tmp=$(mktemp "${f}.tmp.XXXXXX")
		sed -E 's/^[[:space:]]*opcache\.enable[[:space:]]*=.*/opcache.enable = '"${val}"'/' "$f" > "${tmp}"
		mv "${tmp}" "$f"
	else
		echo "opcache.enable = ${val}" >> "$f"
	fi
}


function set_opcache_user_ini() {
	local f="${nc_base}/.user.ini"
	local en
	if [[ "${enable_opcache_in_user_ini}" == "1" ]]; then
		en=1
	else
		en=0
	fi

	user_ini_ensure_line "$f" '^[[:space:]]*opcache\.interned_strings_buffer[[:space:]]*=' "opcache.interned_strings_buffer = 8"
	user_ini_ensure_line "$f" '^[[:space:]]*opcache\.max_accelerated_files[[:space:]]*=' "opcache.max_accelerated_files = 10000"
	user_ini_ensure_line "$f" '^[[:space:]]*opcache\.memory_consumption[[:space:]]*=' "opcache.memory_consumption = 256"
	user_ini_ensure_line "$f" '^[[:space:]]*opcache\.save_comments[[:space:]]*=' "opcache.save_comments = 1"
	user_ini_ensure_line "$f" '^[[:space:]]*opcache\.revalidate_freq[[:space:]]*=' "opcache.revalidate_freq = 1"

	user_ini_set_opcache_enable "$f" "${en}"
	logger "- ${f}: OPcache directives ensured, opcache.enable = ${en}"
}


function occ_update_check() {
	local check_output
	logger "- run occ update:check"
	check_output=$("${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" update:check) || {
		logger "- ERROR: occ update:check failed"
		exit 1
	}

	update_available=0
	if echo "${check_output}" | grep -q "Everything up to date"; then
	    logger "- NO app or core versions updates available"
	else
		logger "- Some updates found.."
		update_available=1
	fi

	if echo "${check_output}" | grep "Get more information on how to update"; then
		logger "- A new Nextcloud version is available."
		update_available=2
	fi
}

function occ_app_update()
{
	logger "- Start updating apps"
	occ_run app:update --all -n
}

function update_nc_version()
{
	# run directly start updater.phar
	logger "- Start update Nextcloud version directly"
	# updater.phar (stable35) still calls curl_close(), deprecated since PHP 8.5 and without effect;
	# fixed upstream in nextcloud/updater master. Hide deprecations only, keep all other messages.
	if ! "${php_bin}" -d "memory_limit=${php_memory_limit}" -d "error_reporting=E_ALL & ~E_DEPRECATED" "${nc_base}/updater/updater.phar" -n; then
		logger "- ERROR: updater.phar failed"
		exit 1
	fi
}

function occ_upgrade()
{
	# run occ upgrade / alternative way of starting general updater
	logger "- Start Nextcloud OCC updater"
	occ_run upgrade
}


function occ_files_scan()
{
	logger "- Scan app files and check cache integrity"
	occ_run files:scan-app-data
}


# Apply preview settings (idempotent). Existing max previews are reused by Nextcloud regardless of
# their size, so the cache must be cleared when size or quality changes. The applied profile is kept in
# a file next to this script and only written after a successful cleanup: no purge on every run,
# and a failed cleanup is retried. Previews are then regenerated on demand.
function occ_set_previews()
{
	local profile="x=${preview_max_x} y=${preview_max_y} jpeg_quality=${preview_jpeg_quality}"
	local profile_file="${script_dir}/.preview-profile.${install_dir//\//_}"

	logger "- Preview settings"
	occ_run config:system:set preview_max_x --value="${preview_max_x}" --type=integer
	occ_run config:system:set preview_max_y --value="${preview_max_y}" --type=integer
	occ_run config:system:set preview_max_memory --value="${preview_max_memory}" --type=integer
	occ_run config:system:set preview_max_filesize_image --value="${preview_max_filesize_image}" --type=integer
	# -n: no confirmation prompt if the key is already stored with another type
	occ_run -n config:app:set preview jpeg_quality --value="${preview_jpeg_quality}" --type=integer

	if [[ -f "${profile_file}" ]] && [[ "$(cat "${profile_file}")" == "${profile}" ]]; then
		logger "- preview cache already built with: ${profile}"
		return 0
	fi

	logger "- preview profile is new (${profile}): clearing preview cache once, this may take a while"
	occ_run preview:cleanup
	echo "${profile}" > "${profile_file}"
}


# Script Runtime

test_installations
#logger "– Script running with \e[96m$installations in $account_base"

installation_count=0

while IFS= read -r install_dir || [[ -n "${install_dir}" ]]; do
	# Strip Windows line ending
	install_dir="${install_dir%$'\r'}"
	# Skip empty lines, whitespace-only lines, and # comments
	[[ "${install_dir}" =~ ^[[:space:]]*$ ]] && continue
	[[ "${install_dir}" =~ ^[[:space:]]*# ]] && continue

	update_available=0
	nc_base="${account_base}/${install_dir}"
	installation_count=$((installation_count + 1))

	logger " "
	logger "=================================="
	logger "- nextcloud installation: \e[96m${install_dir}"
	logger "=================================="
	logger "- account base: \e[32m${account_base}"
	logger "- nextcloud base dir: \e[32m${nc_base}"
	logger "=================================="

	check_installation

	logger "- chmod 744 ${nc_base}/occ"
	chmod 744 "${nc_base}/occ"

	set_php_limit
	set_uploadsize_executiontime
	set_opcache_user_ini
	occ_add_indices
	occ_update_check

	# assuming that occ update:check still reports the same strings
	# "Everything up to date" means, there are no updates, end script in this case
	# "update for" means there is an update for at least one app
	# "Get more information on how to update" means, there is a Nextcloud update available
	if [ "${update_available}" != "0" ] ; then

		logger " "
		occ_app_update
		logger " "

		if [ "${update_available}" = "2" ] ; then

			update_nc_version
			# occ_upgrade # we are using the direct command above for now
			
			logger " "
			logger "- Post-update treatment: Reset memory limits, upload sizes, execution times, and opcache.enable per enable_opcache_in_user_ini"
			set_php_limit
			set_uploadsize_executiontime
			set_opcache_user_ini
			# The new core version may need indices/columns the old one did not know
			occ_add_indices
			occ_files_scan

		fi
	fi

	logger " "
	occ_set_previews
done < "${installations}"

if [[ "${installation_count}" -eq 0 ]]; then
	logger "- ERROR: no installations configured in ${installations}"
	exit 1
fi
