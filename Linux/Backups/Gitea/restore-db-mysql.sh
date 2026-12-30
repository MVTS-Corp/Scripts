#!/usr/bin/env bash
#
# restore-db-mysql.sh
# 2026-12-30
# Version: v1.0.0
#
# Replaces the database in a running MySQL container with a gitea dump's
# gitea-db.sql. Called by gitea-restore.sh, both as DB_RESTORE_CMD (real
# restore) and by --test-restore (throwaway MySQL container).
#
# USAGE:
#   RESTORE_SQL_HOST_PATH=/path/gitea-db.sql restore-db-mysql.sh <mysql-container>
#
# The database name and root password are read from the container's own
# environment (MYSQL_DATABASE, MYSQL_ROOT_PASSWORD), so neither is stored in
# the config or visible on the host's command line.
#
# Unless SKIP_PRE_RESTORE_DUMP=1, the current database is first dumped next
# to the restore work directory (mode 600). Nothing is dropped if that fails.

set -Eeuo pipefail

container="${1:?usage: restore-db-mysql.sh <mysql-container>}"
sql="${RESTORE_SQL_HOST_PATH:?RESTORE_SQL_HOST_PATH is not set}"

fail() { echo "restore-db-mysql: $*" >&2; exit 1; }

[[ -s "$sql" ]] || fail "SQL dump is missing or empty: ${sql}"
[[ "$(docker inspect -f '{{.State.Running}}' "$container")" == "true" ]] \
    || fail "container ${container} is not running"

name="$(docker exec "$container" printenv MYSQL_DATABASE)"
[[ "$name" =~ ^[A-Za-z0-9_]+$ ]] || fail "unexpected MYSQL_DATABASE value"

# Runs a MySQL client tool as root inside the container. stdin is passed on.
in_db() {
    docker exec -i "$container" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec "$@"' sh "$@"
}

# Keep the existing character set and collation across the drop and create.
read -r charset collation <<< "$(echo "SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='${name}';" | in_db mysql -uroot -N)"

if [[ "${SKIP_PRE_RESTORE_DUMP:-0}" != "1" ]]; then
    backup="$(dirname "$(dirname "$sql")")/pre-restore-db-$(date '+%Y%m%d-%H%M%S').sql"
    (umask 077; in_db mysqldump -uroot --single-transaction --routines --triggers --events --no-tablespaces "$name" < /dev/null > "$backup") \
        || fail "could not back up the current database; nothing was changed"
    echo "restore-db-mysql: current database saved to ${backup}"
fi

printf 'DROP DATABASE IF EXISTS `%s`; CREATE DATABASE `%s` CHARACTER SET %s COLLATE %s;\n' \
    "$name" "$name" "${charset:-utf8mb4}" "${collation:-utf8mb4_0900_ai_ci}" \
    | in_db mysql -uroot

in_db mysql -uroot --default-character-set=utf8mb4 "$name" < "$sql" \
    || fail "import failed; the database is now incomplete"

users="$(echo 'SELECT COUNT(*) FROM `user`;' | in_db mysql -uroot -N "$name")"
[[ "$users" =~ ^[0-9]+$ ]] && (( users > 0 )) || fail "import finished but the user table is empty"
echo "restore-db-mysql: import complete (${users} rows in the user table)"
