#!/bin/bash

# - @copyright Copyright (c) 2022 Martin Pleiß <martin@playnary.de>
# - @author Martin Pleiß <martin@playnary.de>
# - @modified 2025-03-27: strict errors, quoting, find instead of ** glob, fix broken array, safer prompts
# - @modified 2026-12-12: installation from installations.txt or argument, updater/data directory read from Nextcloud config
# -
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

# remove-backups.sh 2.0 — post-upgrade housekeeping for one Nextcloud installation
#
# Usage: ./remove-backups.sh [installation]
#   installation: path relative to the account root, e.g. domain.com/nextcloud.
#   Without argument the only entry of installations.txt is used; with several entries the argument is required.
#
# Order of operations:
# 1. chmod occ, occ files:scan --all (first full scan — intentional), DB maintenance (missing indices / columns / PKs / bigint)
# 2. DB/DAV cleanup: maintenance:repair, drain background queue (orphan calendarchanges etc.), dav:retention:clean-up, activity expire (30 days), OPTIMIZE TABLE calendarchanges + activity
# 3. List Nextcloud updater backup directory; optional interactive delete (entire backups folder)
# 4. List files_versions and files_trashbin under data/; optional occ version:cleanup, then occ files:scan --all again (second full scan — intentional after version cleanup)
#
# Two files:scan --all runs are by design: early rescan/cache sync before DB fixes, and a second rescan after version:cleanup when you confirm that step (keeps filecache consistent with storage).
#
# Note: files_trashbin is listed for visibility only; this script does NOT run trashbin:cleanup.
# Deleting updater backups and file versions needs a confirmation each; everything else runs without asking.
#
# list_version_and_trash_dirs uses a pipe (not bash < <(find …)) — some shared hosts break /dev/fd used by process substitution.
# find uses -maxdepth 2 (data/<user>/files_versions|files_trashbin only); unbounded find walks every file under data/<user>/files/ and appears to hang on large instances.

set -euo pipefail

script_dir=$(dirname "$0")
account_base="/www/htdocs/${USER//ssh-}" # ! check your folder structure and modify if necessary !
installations="${script_dir}/installations.txt"

# Set by select_installation / read_instance_paths
install_dir=""
nc_base=""
DATAfolderPath=""
UBfolderPath=""

php_vs="85"
php_bin="php${php_vs}"
php_memory_limit="1024M"
# maintenance:repair queues CleanupOrphanedChildrenJob in batches (up to 1000 rows/run).
orphan_cleanup_max_runs=5000
# General queue drain (unfiltered) — keep low: RefreshWebcal/Deck jobs bloat activity + calendarchanges.
background_job_max_runs=50
orphan_cleanup_job_class='OCA\DAV\BackgroundJob\CleanupOrphanedChildrenJob'
activity_expire_job_class='OCA\Activity\BackgroundJob\ExpireActivities'


function logger()
{
	local text="$1"
	if [[ "${text}" != "" ]]; then
		# printf — not echo -e: job class names contain "\E" (ExpireActivities) which echo -e corrupts.
		printf '\033[33m%s\033[0m\n' "${text}"
	fi
}


function occ_run() {
	logger "- run occ $*"
	if ! "${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" "$@"; then
		logger "- ERROR: occ failed: $*"
		exit 1
	fi
}


# Pick the installation from the argument or from installations.txt and check that it is a Nextcloud root.
function select_installation()
{
	local line count=0 required

	install_dir="${1:-}"
	if [[ -z "${install_dir}" ]]; then
		if [[ ! -f "${installations}" ]]; then
			logger "- ERROR: ${installations} missing, pass the installation as argument"
			exit 1
		fi
		while IFS= read -r line || [[ -n "${line}" ]]; do
			line="${line%$'\r'}"
			[[ "${line}" =~ ^[[:space:]]*$ || "${line}" =~ ^[[:space:]]*# ]] && continue
			install_dir="${line}"
			count=$((count + 1))
		done < "${installations}"
		if [[ ${count} -ne 1 ]]; then
			logger "- ERROR: ${count} installations in ${installations}, pass one as argument"
			exit 1
		fi
	fi

	case "/${install_dir}/" in
		//*|*/../*)
			logger "- ERROR: path must be relative and stay below ${account_base}: ${install_dir}"
			exit 1
			;;
	esac

	nc_base="${account_base}/${install_dir%/}"
	for required in occ config/config.php; do
		if [[ ! -f "${nc_base}/${required}" ]]; then
			logger "- ERROR: ${nc_base}/${required} not found"
			exit 1
		fi
	done
	logger "- Nextcloud installation: ${nc_base}"
}


# Read data directory and instance id; the updater keeps its backups in <data>/updater-<instanceid>/backups.
function read_instance_paths()
{
	local data_dir instance_id

	data_dir=$("${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" config:system:get datadirectory 2>/dev/null | tail -n 1) || true
	instance_id=$("${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" config:system:get instanceid 2>/dev/null | tail -n 1) || true

	# Both values end up in an rm -rf path: accept only what is clearly valid.
	if [[ "${data_dir}" != /* || ! -d "${data_dir}" || ! "${instance_id}" =~ ^[a-z0-9]+$ ]]; then
		logger "- ERROR: could not read datadirectory/instanceid via occ"
		exit 1
	fi

	DATAfolderPath="${data_dir%/}/"
	UBfolderPath="${DATAfolderPath}updater-${instance_id}/backups/"
}


# Non-fatal occ (e.g. config:app:get when key was never set).
function occ_run_optional() {
	logger "- run occ $* (optional)"
	if ! "${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" "$@"; then
		logger "- note: occ returned non-zero (continuing): $*"
	fi
}


# Explain what maintenance:repair queues and what the worker executes (see RemoveOrphanEventsAndContacts repair step).
function log_background_jobs_info()
{
	logger "Background jobs — what happens here:"
	echo "  maintenance:repair queues jobs; it does NOT delete orphan DB rows synchronously."
	echo "  This script drains the queue now with: occ background-job:worker --once"
	echo ""
	echo "  DAV orphan cleanup (${orphan_cleanup_job_class}):"
	echo "    - Deletes child rows whose parent row no longer exists (LEFT JOIN → parent.id IS NULL)."
	echo "    - Up to 1000 rows per job run; re-queues itself if the batch was full."
	echo "    - Queued by repair step 'Queue jobs to clean up orphan event and contact data':"
	echo "        calendarchanges       → calendars              (calendartype 0, own calendars)"
	echo "        calendarchanges       → calendarsubscriptions  (calendartype 1, webcal/Outlook abos)"
	echo "        calendarobjects       → calendars / calendarsubscriptions"
	echo "        calendarobjects_props → calendarobjects"
	echo "        cards                 → addressbooks"
	echo "        cards_properties      → cards"
	echo "        addressbookchanges    → addressbooks"
	echo "    - calendarchanges: sync changelog for CalDAV clients; orphans often bloat the DB after"
	echo "      deleted calendars/subscriptions. Rows with wrong calendartype are NOT removed."
	echo ""
	echo "  The worker may also run other queued jobs (Activity, Files, Polls, …) — mixed order is normal."
	echo "  Max orphan-cleanup iterations: ${orphan_cleanup_max_runs}; general queue drain: ${background_job_max_runs}"
	echo ""
}


function log_pending_orphan_cleanup_jobs()
{
	local list_output count
	logger "- queued ${orphan_cleanup_job_class} (showing up to 20):"
	list_output=$("${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" background-job:list \
		-c "${orphan_cleanup_job_class}" -l 20 2>/dev/null || true)
	if [[ -z "${list_output//[[:space:]]/}" ]]; then
		echo "    (none listed — queue empty or class filter returned nothing)"
		return 0
	fi
	while IFS= read -r line; do
		echo "    ${line}"
	done <<< "${list_output}"
	count=$(grep -c "${orphan_cleanup_job_class}" <<< "${list_output}" || true)
	if [[ "${count:-0}" -gt 0 ]]; then
		logger "- ${count} orphan-cleanup job(s) still listed (each run deletes up to 1000 rows)"
	fi
}


function log_background_job_output()
{
	local processed="$1" output="$2" line

	while IFS= read -r line; do
		[[ -z "${line//[[:space:]]/}" ]] && continue
		echo "    ${line}"
	done <<< "${output}"

	if [[ "${processed}" -eq 1 ]] \
		&& [[ "${output}" != *"cleaned up"* ]] \
		&& [[ "${output}" != *"CleanupOrphaned"* ]] \
		&& [[ "${output}" != *"calendarchanges"* ]]; then
		echo "    (first job may be a different queued task — orphan DAV jobs follow in the queue)"
	fi
}


function occ_drain_class_jobs()
{
	local job_class="$1" max_runs="$2" label="$3"
	local i processed=0 idle=0 output exit_code

	logger "- drain ${label} (class ${job_class}, max ${max_runs} runs)"
	for ((i=1; i<=max_runs; i++)); do
		exit_code=0
		output=$("${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" background-job:worker "${job_class}" --once --interval 0 2>&1) || exit_code=$?
		if [[ ${exit_code} -ne 0 ]]; then
			logger "- worker exit ${exit_code} after ${processed} job(s) (${label})"
			break
		fi
		if [[ -z "${output//[[:space:]]/}" ]] \
			|| [[ "${output}" == *"Found 0 jobs"* ]] \
			|| [[ "${output}" == *"found 0 jobs"* ]] \
			|| [[ "${output}" == *"No job"* ]] \
			|| [[ "${output}" == *"no job"* ]]; then
			idle=$((idle + 1))
			if [[ ${idle} -ge 2 ]]; then
				logger "- queue idle for ${label} after ${processed} job(s)"
				break
			fi
		else
			idle=0
			processed=$((processed + 1))
			if [[ ${processed} -le 3 ]] || [[ $((processed % 25)) -eq 0 ]]; then
				logger "- ${label} job #${processed}:"
				log_background_job_output "${processed}" "${output}"
			fi
		fi
	done
	logger "- ${label} finished (${processed} jobs processed)"
	if [[ ${processed} -ge ${max_runs} ]]; then
		logger "- WARNING: hit max runs (${max_runs}) for ${label} — re-run or increase orphan_cleanup_max_runs"
	fi
}


function occ_drain_background_jobs()
{
	local max_runs="${background_job_max_runs}" i processed=0 idle=0 output exit_code

	logger "- drain general background queue (unfiltered, max ${max_runs} — RefreshWebcal etc. may add activity/calendar noise)"
	for ((i=1; i<=max_runs; i++)); do
		exit_code=0
		output=$("${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" background-job:worker --once --interval 0 2>&1) || exit_code=$?
		if [[ ${exit_code} -ne 0 ]]; then
			logger "- background worker exit ${exit_code} after ${processed} job(s)"
			break
		fi
		if [[ -z "${output//[[:space:]]/}" ]] \
			|| [[ "${output}" == *"Found 0 jobs"* ]] \
			|| [[ "${output}" == *"found 0 jobs"* ]] \
			|| [[ "${output}" == *"No job"* ]] \
			|| [[ "${output}" == *"no job"* ]]; then
			idle=$((idle + 1))
			if [[ ${idle} -ge 2 ]]; then
				logger "- background queue idle after ${processed} job(s)"
				break
			fi
		else
			idle=0
			processed=$((processed + 1))
			if [[ ${processed} -le 3 ]] || [[ $((processed % 25)) -eq 0 ]]; then
				logger "- background job #${processed}:"
				log_background_job_output "${processed}" "${output}"
			fi
		fi
	done

	echo ""
	logger "- background queue drain finished (${processed} jobs processed)"
	if [[ ${processed} -ge ${max_runs} ]]; then
		logger "- WARNING: hit background_job_max_runs (${max_runs}); queue may still have jobs — increase limit and re-run step 2"
	fi
	log_pending_orphan_cleanup_jobs
}


# Force-run a timed background job by class (worker --once skips jobs that are not due).
function occ_force_execute_job_by_class()
{
	local job_class="$1" label="$2"
	local list_output job_id

	logger "- force-execute background job: ${label}"
	list_output=$("${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" background-job:list \
		-c "${job_class}" -l 5 2>/dev/null || true)
	if [[ -z "${list_output//[[:space:]]/}" ]]; then
		logger "- note: no job listed for class ${job_class}"
		return 0
	fi
	# First column is numeric job id (skip table header lines).
	job_id=$(awk -F'|' 'NF > 1 {
		gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1);
		if ($1 ~ /^[0-9]+$/) { print $1; exit }
	}' <<< "${list_output}")
	if [[ -z "${job_id}" ]]; then
		logger "- note: could not parse job id for ${job_class}"
		return 0
	fi
	logger "- run occ background-job:execute --force-execute ${job_id}"
	occ_run_optional background-job:execute --force-execute "${job_id}"
}


function occ_cleanup_activity()
{
	local before_app="" before_sys=""

	if ! "${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" app:list 2>/dev/null | grep -qE '(^|[[:space:]])activity:'; then
		logger "- activity app not installed, skipping activity_expire_days / ExpireActivities"
		return 0
	fi

	logger "- activity retention (activity_expire_days=30, system config — used by ExpireActivities)"
	before_sys=$("${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" config:system:get activity_expire_days 2>/dev/null || true)
	before_app=$("${php_bin}" -d "memory_limit=${php_memory_limit}" "${nc_base}/occ" config:app:get activity expire_days 2>/dev/null || true)
	logger "- activity_expire_days (system) was: ${before_sys:-(not set, default 365)}"
	logger "- activity expire_days (app, ignored by job) was: ${before_app:-(not set)}"
	occ_run config:system:set activity_expire_days --value=30 --type=integer
	occ_run_optional config:app:set activity expire_days --value=30 --type=integer
	occ_force_execute_job_by_class "${activity_expire_job_class}" "Activity ExpireActivities"
}


function occ_add_indices()
{
	occ_run db:add-missing-indices
	occ_run db:add-missing-columns
	occ_run db:add-missing-primary-keys
	occ_run -n db:convert-filecache-bigint
}


function occ_cleanup_maintenance()
{
	logger "- DB/DAV cleanup (orphans, CalDAV retention, activity)"
	logger "- step 1/5: maintenance:repair (queues orphan-cleanup background jobs among other repair steps)"
	occ_run maintenance:repair
	logger "- step 2/5: DAV orphan cleanup (class-filtered, then short general queue drain)"
	log_background_jobs_info
	log_pending_orphan_cleanup_jobs
	echo ""
	occ_drain_class_jobs "${orphan_cleanup_job_class}" "${orphan_cleanup_max_runs}" "DAV orphan cleanup"
	log_pending_orphan_cleanup_jobs
	echo ""
	occ_drain_background_jobs
	logger "- step 3/5: CalDAV trash past retention"
	occ_run dav:retention:clean-up
	logger "- step 4/5: activity expire (30 days)"
	occ_cleanup_activity
	logger "- step 5/5: OPTIMIZE TABLE (reclaim InnoDB disk space after DELETEs)"
	db_optimize_tables
}


# Reclaim InnoDB disk space after DELETE-heavy cleanup (reads dbtableprefix from config.php).
function db_optimize_tables()
{
	local config="${nc_base}/config/config.php"
	logger "- OPTIMIZE TABLE calendarchanges, activity (may take a few minutes; brief table locks)"
	if [[ ! -r "${config}" ]]; then
		logger "- ERROR: config not readable: ${config}"
		exit 1
	fi
	if ! NC_CONFIG_PATH="${config}" "${php_bin}" -d "memory_limit=${php_memory_limit}" <<'PHP'
<?php
$configPath = getenv('NC_CONFIG_PATH');
if ($configPath === false || $configPath === '' || !is_readable($configPath)) {
	fwrite(STDERR, "config not readable\n");
	exit(1);
}
require $configPath;
if (($CONFIG['dbtype'] ?? '') !== 'mysql') {
	echo "- not a MySQL/MariaDB database, skipping OPTIMIZE TABLE\n";
	exit(0);
}
if (!isset($CONFIG['dbhost'], $CONFIG['dbuser'], $CONFIG['dbpassword'], $CONFIG['dbname'], $CONFIG['dbtableprefix'])) {
	fwrite(STDERR, "missing DB keys in config.php\n");
	exit(1);
}
$mysqli = @new mysqli(
	$CONFIG['dbhost'],
	$CONFIG['dbuser'],
	$CONFIG['dbpassword'],
	$CONFIG['dbname']
);
if ($mysqli->connect_error) {
	fwrite(STDERR, 'DB connect failed: ' . $mysqli->connect_error . PHP_EOL);
	exit(1);
}
$prefix = $CONFIG['dbtableprefix'];
foreach (['calendarchanges', 'activity'] as $suffix) {
	$table = $prefix . $suffix;
	if (!preg_match('/^[A-Za-z0-9_]+$/', $table)) {
		fwrite(STDERR, "invalid table name: {$table}\n");
		exit(1);
	}
	echo "- OPTIMIZE TABLE {$table}...\n";
	if (!$mysqli->query("OPTIMIZE TABLE `{$table}`")) {
		fwrite(STDERR, "OPTIMIZE failed for {$table}: " . $mysqli->error . PHP_EOL);
		exit(1);
	}
	do {
		if ($result = $mysqli->store_result()) {
			while ($row = $result->fetch_assoc()) {
				$name = $row['Table'] ?? $table;
				$type = $row['Msg_type'] ?? '';
				$text = $row['Msg_text'] ?? '';
				echo "  {$name}: {$type} - {$text}\n";
			}
			$result->free();
		}
	} while ($mysqli->next_result());
}
PHP
	then
		logger "- ERROR: OPTIMIZE TABLE failed"
		exit 1
	fi
}


# List files_versions and files_trashbin dirs under the instance datadir (du + short summary).
# NC layout: data/<username>/files_versions and data/<username>/files_trashbin (depth 2 from data/).
# Newline-separated paths from find (NC datadir paths normally contain no newlines).
function list_version_and_trash_dirs() {
	local d n
	logger "- scanning for files_versions / files_trashbin (user datadirs only)..."
	( find "${DATAfolderPath}" -maxdepth 2 -type d \( -name 'files_versions' -o -name 'files_trashbin' \) -print 2>/dev/null || true ) |
		while IFS= read -r d; do
			[[ -d "$d" ]] || continue
			logger "- size of ${d}:"
			du -sh "$d" || true
			n=$(find "$d" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d '[:space:]')
			echo "Top-level entries: ${n:-0}"
			if [[ "${n:-0}" -gt 0 ]]; then
				find "$d" -mindepth 1 -maxdepth 1 2>/dev/null | head -5
				[[ "${n:-0}" -gt 5 ]] && echo "... (${n} total)"
			fi
			echo ""
		done
	logger "- scan listing done."
}


select_installation "${1:-}"
read_instance_paths

logger "- chmod 744 ${nc_base}/occ .."
chmod 744 "${nc_base}/occ"

echo ""

logger "- Scan/recache user files with occ files:scan --all"
occ_run files:scan --all

echo ""

logger "- Maintenance DB operations (missing indices, columns, primary keys and bigint)"
occ_add_indices

echo ""

logger "- Orphan cleanup, CalDAV retention, activity expire"
occ_cleanup_maintenance

echo ""

echo "------------------------"
echo " UPDATER-BACKUPS Folder:"

if [[ -d "${UBfolderPath}" ]]; then

	echo "${UBfolderPath}"
	ls -lA "${UBfolderPath}"
	echo ""
	echo "- Folder Size:"
	du -sh "${UBfolderPath}"

	echo -n "Do you want to proceed with deleting the update-backups? (y/n): "
	read -r response

	if [[ "${response}" == "y" || "${response}" == "Y" ]]; then

		if rm -rf "${UBfolderPath}"; then
			echo "!! Folder successfully DELETED !!"
		else
			echo "!! Could not delete folder ${UBfolderPath} !!"
			exit 1
		fi

	else
		echo "OK, No Backups deleted"
	fi

else
	echo "No Backup-Folder from a previous update does currently exist in the specified uploader directory."
fi
echo "------------------------"

echo ""

echo "------------------------"
echo " FILES VERSIONS / TRASHBIN (before version:cleanup; trashbin is info-only):"

list_version_and_trash_dirs

echo -n "Delete ALL file versions for all users (occ version:cleanup)? This removes files under data/*/files_versions/ (y/n): "
read -r response

if [[ "${response}" == "y" || "${response}" == "Y" ]]; then

	occ_run version:cleanup

	echo ""
	echo " FILES VERSIONS / TRASHBIN (after version:cleanup — versions on disk are deleted; trashbin unchanged):"
	list_version_and_trash_dirs

	occ_run files:scan --all

else
	echo "OK, No File-Versions deleted"
fi

echo "------------------------"
