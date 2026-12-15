#!/usr/bin/env bash
set -Eeuo pipefail

log() { printf '[delainah-migrate] %s\n' "$*" >&2; }
die() { printf '[delainah-migrate] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage:
  scripts/migrate-postgres.sh dump [options]
  scripts/migrate-postgres.sh restore [options]
  scripts/migrate-postgres.sh migrate [options]

Commands:
  dump      Create a custom-format PostgreSQL dump on this machine.
  restore   Restore a custom-format dump on this machine.
  migrate   Dump the source, copy it over SSH, and restore it on the destination.

Dump options:
  --source-host HOST       Source PostgreSQL host (default: 127.0.0.1)
  --source-port PORT       Source PostgreSQL port (default: 5432)
  --source-db NAME         Source database name (required)
  --source-user NAME       Source PostgreSQL user (required)
  --output FILE            Output dump path (default: ./delainah-YYYYMMDD-HHMMSS.dump)

Restore options:
  --destination-host HOST  Destination PostgreSQL host (default: 127.0.0.1)
  --destination-port PORT  Destination PostgreSQL port (default: 5432)
  --destination-db NAME    Destination database name (required)
  --destination-user NAME  Destination PostgreSQL user (required)
  --destination-password   Destination database password (required)
  --input FILE             Dump file to restore (required)

Migrate options:
  All dump and restore options, plus:
  --ssh-target TARGET      SSH destination, for example ubuntu@203.0.113.10 (required)
  --remote-backup-dir DIR  Remote temporary dump directory (default: /var/tmp)

Environment fallbacks:
  SOURCE_HOST, SOURCE_PORT, SOURCE_DB, SOURCE_USER
  DESTINATION_HOST, DESTINATION_PORT, DESTINATION_DB
  DESTINATION_USER, DESTINATION_PASSWORD
  SSH_TARGET, PG_PASSWORD

Examples:
  scripts/migrate-postgres.sh dump \
    --source-db delainah_production --source-user delainah

  scripts/migrate-postgres.sh restore \
    --destination-db delainah_production \
    --destination-user delainah \
    --destination-password 'strong-password' \
    --input ./delainah.dump

  scripts/migrate-postgres.sh migrate \
    --source-db delainah_production --source-user delainah \
    --destination-db delainah_production --destination-user delainah \
    --destination-password 'strong-password' \
    --ssh-target ubuntu@203.0.113.10 --replace
USAGE
}

command="${1:-}"
[[ -n "$command" ]] || { usage; exit 1; }
if [[ "$command" == "--help" || "$command" == "-h" ]]; then
  usage
  exit 0
fi
shift

SOURCE_HOST="${SOURCE_HOST:-127.0.0.1}"
SOURCE_PORT="${SOURCE_PORT:-5432}"
SOURCE_DB="${SOURCE_DB:-}"
SOURCE_USER="${SOURCE_USER:-}"
DESTINATION_HOST="${DESTINATION_HOST:-127.0.0.1}"
DESTINATION_PORT="${DESTINATION_PORT:-5432}"
DESTINATION_DB="${DESTINATION_DB:-}"
DESTINATION_USER="${DESTINATION_USER:-}"
DESTINATION_PASSWORD="${DESTINATION_PASSWORD:-}"
SSH_TARGET="${SSH_TARGET:-}"
REMOTE_BACKUP_DIR="${REMOTE_BACKUP_DIR:-/var/tmp}"
INPUT=""
OUTPUT=""
REPLACE=false

while (($#)); do
  case "$1" in
    --source-host) SOURCE_HOST="$2"; shift 2 ;;
    --source-port) SOURCE_PORT="$2"; shift 2 ;;
    --source-db) SOURCE_DB="$2"; shift 2 ;;
    --source-user) SOURCE_USER="$2"; shift 2 ;;
    --destination-host) DESTINATION_HOST="$2"; shift 2 ;;
    --destination-port) DESTINATION_PORT="$2"; shift 2 ;;
    --destination-db) DESTINATION_DB="$2"; shift 2 ;;
    --destination-user) DESTINATION_USER="$2"; shift 2 ;;
    --destination-password) DESTINATION_PASSWORD="$2"; shift 2 ;;
    --ssh-target) SSH_TARGET="$2"; shift 2 ;;
    --remote-backup-dir) REMOTE_BACKUP_DIR="$2"; shift 2 ;;
    --input) INPUT="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    --replace) REPLACE=true; shift ;;
    --help|-h) usage; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

sql_identifier() {
  printf '"%s"' "$(printf '%s' "$1" | sed 's/"/""/g')"
}

sql_literal() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

create_dump() {
  [[ -n "$SOURCE_DB" ]] || die "--source-db is required"
  [[ -n "$SOURCE_USER" ]] || die "--source-user is required"
  [[ -n "$OUTPUT" ]] || OUTPUT="./delainah-$(date +%Y%m%d-%H%M%S).dump"

  require_command pg_dump
  mkdir -p "$(dirname "$OUTPUT")"

  log "Creating custom-format dump: $OUTPUT"
  PGPASSWORD="${PG_PASSWORD:-}" pg_dump \
    --host="$SOURCE_HOST" \
    --port="$SOURCE_PORT" \
    --username="$SOURCE_USER" \
    --dbname="$SOURCE_DB" \
    --format=custom \
    --compress=9 \
    --no-owner \
    --no-acl \
    --file="$OUTPUT"

  pg_restore --list "$OUTPUT" >/dev/null
  log "Dump created and verified: $OUTPUT"
  printf '%s\n' "$OUTPUT"
}

prepare_destination_database() {
  local db_name="$1" db_user="$2" db_password="$3" dump_path="$4"
  local db_sql user_sql password_sql extensions extension extension_sql=""

  [[ "$db_name" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] ||
    die "Destination database name contains unsupported characters"
  [[ "$db_user" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] ||
    die "Destination user name contains unsupported characters"

  db_sql="$(sql_identifier "$db_name")"
  user_sql="$(sql_identifier "$db_user")"
  password_sql="$(sql_literal "$db_password")"

  log "Preparing destination database $db_name"

  if [[ "$REPLACE" == true ]]; then
    ssh "$SSH_TARGET" "sudo -u postgres psql --set=ON_ERROR_STOP=1" <<SQL
SELECT pg_terminate_backend(pid)
FROM pg_stat_activity
WHERE datname = '$db_name' AND pid <> pg_backend_pid();
DROP DATABASE IF EXISTS $db_sql;
SQL
  fi

  ssh "$SSH_TARGET" "sudo -u postgres psql --set=ON_ERROR_STOP=1" <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$db_user') THEN
    CREATE ROLE $user_sql LOGIN PASSWORD $password_sql;
  ELSE
    ALTER ROLE $user_sql LOGIN PASSWORD $password_sql;
  END IF;
END
\$\$;
SQL

  if ! ssh "$SSH_TARGET" "sudo -u postgres psql --tuples-only --no-align --dbname=postgres \
    --command=\"SELECT 1 FROM pg_database WHERE datname='$db_name'\"" | grep -qx 1; then
    ssh "$SSH_TARGET" "sudo -u postgres createdb --owner=$db_user --template=template0 $db_name"
  else
    ssh "$SSH_TARGET" "sudo -u postgres psql --dbname=postgres --set=ON_ERROR_STOP=1 \
      --command=\"ALTER DATABASE $db_sql OWNER TO $user_sql\""
  fi

  extensions="$(pg_restore --list "$dump_path" |
    awk '{
      for (i = 1; i <= NF; i++) {
        if ($i == "EXTENSION" && $(i + 1) == "-") {
          print $(i + 2)
          break
        }
      }
    }' |
    sort -u)"

  while IFS= read -r extension; do
    [[ -n "$extension" ]] || continue
    [[ "$extension" =~ ^[a-zA-Z0-9_]+$ ]] ||
      die "Unsupported extension name in dump: $extension"
    extension_sql+="CREATE EXTENSION IF NOT EXISTS \"$extension\";"$'\n'
  done <<< "$extensions"

  if [[ -n "$extension_sql" ]]; then
    printf '%s' "$extension_sql" |
      ssh "$SSH_TARGET" "sudo -u postgres psql --dbname=$db_name --set=ON_ERROR_STOP=1"
  fi
}

restore_dump() {
  [[ -n "$INPUT" ]] || die "--input is required"
  [[ -f "$INPUT" ]] || die "Dump file not found: $INPUT"
  [[ -n "$DESTINATION_DB" ]] || die "--destination-db is required"
  [[ -n "$DESTINATION_USER" ]] || die "--destination-user is required"
  [[ -n "$DESTINATION_PASSWORD" ]] || die "--destination-password is required"

  require_command pg_restore
  require_command psql

  pg_restore --list "$INPUT" >/dev/null

  log "Restoring dump into $DESTINATION_DB"
  PGPASSWORD="${DESTINATION_PASSWORD}" pg_restore \
    --host="$DESTINATION_HOST" \
    --port="$DESTINATION_PORT" \
    --username="$DESTINATION_USER" \
    --dbname="$DESTINATION_DB" \
    --no-owner \
    --no-acl \
    --no-comments \
    --exit-on-error \
    "$INPUT"

  log "Restore completed"
}

case "$command" in
  dump)
    create_dump
    ;;

  restore)
    restore_dump
    ;;

  migrate)
    [[ -n "$SSH_TARGET" ]] || die "--ssh-target is required"
    [[ -n "$DESTINATION_DB" ]] || die "--destination-db is required"
    [[ -n "$DESTINATION_USER" ]] || die "--destination-user is required"
    [[ -n "$DESTINATION_PASSWORD" ]] || die "--destination-password is required"
    require_command scp
    require_command ssh

    dump_path="$(create_dump)"
    remote_dump="$REMOTE_BACKUP_DIR/$(basename "$dump_path")"
    toc_list="$(mktemp)"
    toc_full_list="$(mktemp)"
    topology_toc_list="$(mktemp)"
    remote_toc_list="$REMOTE_BACKUP_DIR/$(basename "$dump_path").list"
    remote_topology_toc_list="$REMOTE_BACKUP_DIR/$(basename "$dump_path").topology.list"
    trap 'rm -f -- "$toc_list" "$toc_full_list" "$topology_toc_list"' EXIT

    log "Uploading dump to $SSH_TARGET:$remote_dump"
    scp "$dump_path" "$SSH_TARGET:$remote_dump"
    ssh "$SSH_TARGET" "sudo chown postgres:postgres '$remote_dump' &&
      sudo chmod 0600 '$remote_dump'"

    prepare_destination_database "$DESTINATION_DB" "$DESTINATION_USER" "$DESTINATION_PASSWORD" "$dump_path"

    existing_schemas="$(ssh "$SSH_TARGET" "sudo -u postgres psql \
      --tuples-only --no-align --dbname=$DESTINATION_DB \
      --command='SELECT nspname FROM pg_namespace'")"
    extension_tables="$(ssh "$SSH_TARGET" "sudo -u postgres psql \
      --tuples-only --no-align --dbname=$DESTINATION_DB \
      --command=\"SELECT n.nspname || '.' || c.relname
        FROM pg_depend d
        JOIN pg_class c ON d.classid = 'pg_class'::regclass AND c.oid = d.objid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE d.refclassid = 'pg_extension'::regclass
          AND d.deptype = 'e'\"
      ")"
    pg_restore --list "$dump_path" > "$toc_full_list"
    {
      printf 'S:%s\n' "$existing_schemas"
      printf 'T:%s\n' "$extension_tables"
    } |
      awk -v topology_list="$topology_toc_list" '
        FILENAME == "-" {
          if (substr($0, 1, 2) == "S:" && length($0) > 2) {
            existing_schemas[substr($0, 3)] = 1
          } else if (substr($0, 1, 2) == "T:" && length($0) > 2) {
            extension_tables[substr($0, 3)] = 1
          }
          next
        }
        {
          skip = 0
          for (i = 1; i <= NF; i++) {
            if ($i == "EXTENSION" && $(i + 1) == "-") {
              skip = 1
              break
            }
            if ($i == "SCHEMA" && $(i + 1) == "-") {
              schema_name = $(i + 2)
              if (schema_name == "topology" || existing_schemas[schema_name]) {
                skip = 1
                break
              }
            }
            if (($i == "TABLE" && $(i + 1) == "DATA") || ($i == "SEQUENCE" && $(i + 1) == "SET")) {
              schema_index = i + 2
              schema_name = $(schema_index)
              relation = $(schema_index) "." $(schema_index + 1)
              if (schema_name == "topology") {
                print > topology_list
                skip = 1
                break
              }
              if (extension_tables[relation]) {
                skip = 1
                break
              }
            }
          }
          if (!skip) print
        }
      ' - "$toc_full_list" > "$toc_list"
    remaining_topology_schema="$(awk '{
        for (i = 1; i <= NF; i++) {
          if ($i == "SCHEMA" && $(i + 1) == "-" && $(i + 2) == "topology") {
            print
          }
        }
    }' "$toc_list")"
    if [[ -n "$remaining_topology_schema" ]]; then
        die "Restore list still contains CREATE SCHEMA topology; refusing to restore"
    fi

    scp "$toc_list" "$SSH_TARGET:$remote_toc_list"
    if [[ -s "$topology_toc_list" ]]; then
      scp "$topology_toc_list" "$SSH_TARGET:$remote_topology_toc_list"
      ssh "$SSH_TARGET" "sudo chown postgres:postgres '$remote_topology_toc_list' &&
        sudo chmod 0600 '$remote_topology_toc_list'"
    fi
    ssh "$SSH_TARGET" "sudo chown postgres:postgres '$remote_toc_list' &&
      sudo chmod 0600 '$remote_toc_list'"

    log "Restoring dump on $SSH_TARGET"
    if [[ -s "$topology_toc_list" ]]; then
      ssh "$SSH_TARGET" "sudo -u postgres pg_restore \
        --dbname=$DESTINATION_DB \
        --use-list='$remote_topology_toc_list' \
        --data-only \
        --no-owner \
        --no-acl \
        --no-comments \
        --exit-on-error \
        '$remote_dump'"
    fi

    ssh "$SSH_TARGET" "sudo -u postgres pg_restore \
      --dbname=$DESTINATION_DB \
      --role=$DESTINATION_USER \
      --use-list='$remote_toc_list' \
      --no-owner \
      --no-acl \
      --no-comments \
      --exit-on-error \
      '$remote_dump' &&
      sudo rm -f -- '$remote_dump' '$remote_toc_list' '$remote_topology_toc_list'"

    log "Migration completed"
    ;;

  *)
    usage
    die "Unknown command: $command"
    ;;
esac
