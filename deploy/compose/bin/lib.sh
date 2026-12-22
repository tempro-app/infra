# shellcheck shell=bash
# Shared helpers of the tempro blue-green deploy scripts. Sourced, not run.
#
# Host layout (overridable through the environment, which the tests use):
#   TEMPRO_HOME       /opt/tempro               the .env file lives here
#   TEMPRO_STATE_DIR  $TEMPRO_HOME/state        on the /data volume (symlink)
#     active            slot serving traffic (blue|green); absent before the
#                       first successful deploy. Writing it is the commit
#                       point of a deploy or rollback.
#     previous          slot that served before it (kept for rollback)
#     pending           tab-separated `op target image from from_image` of a
#                       switch in flight; written before Caddy is switched and
#                       removed once it is committed or undone
#     schema-revert     tab-separated `slot image from from_image version dump`
#                       of a requested schema revert that has not finished
#                       (rollback.sh --revert-schema); `dump` is `-` until
#                       the first down may run
#     images/<slot>     image reference (by digest) last started in <slot>
#     history.log       one tab-separated line per deploy/rollback/finalize
#     caddy/            mounted read-only at /etc/caddy in the Caddy container:
#       Caddyfile       installed from the bundle by bootstrap-core.sh
#       upstream.caddy  reverse_proxy snippet the Caddyfile imports
#   TEMPRO_BACKUP_DIR /data/backups             pre-deploy/pre-revert dumps
#   TEMPRO_DATA_MOUNT /data                     must be a mountpoint
#
# Interrupted runs: the scripts that switch traffic trap INT, TERM, HUP and
# PIPE (a dropped SSH session without a tty shows up as SIGPIPE on the next
# log line) and undo a switch in flight. A run killed outright (SIGKILL,
# reboot) leaves `pending` behind; the next deploy, rollback or bootstrap
# reconciles it against the config Caddy actually serves before doing
# anything else, so a half-done switch is never mistaken for the state.
#
# Exit codes shared by the scripts:
#   0  success
#   2  usage or configuration error (nothing was changed)
#   3  another deploy/rollback holds the lock
#   4  nothing to roll back
#   5  active slot unhealthy: finalize refused (previous slot kept running)
#   10 failed before the traffic switch: traffic untouched
#   11 core stack (PostgreSQL, roles, Caddy) not healthy
#   20 failed after the switch: traffic rolled back automatically
#   21 failed after the switch and the automatic rollback failed too (page!)
#   21 also: the state and Caddy disagree (manual action, see status.sh)
#   30 rollback failed: traffic still on the slot it was on
#   31 rolled back and healthy, but the schema revert asked for with
#      --revert-schema did not finish (rollback.sh --revert-schema resumes it)

set -Eeuo pipefail

# Used by the scripts that source this file.
# shellcheck disable=SC2034
readonly EXIT_USAGE=2 EXIT_LOCKED=3 EXIT_NOTHING_TO_ROLL_BACK=4 EXIT_ACTIVE_UNHEALTHY=5
# shellcheck disable=SC2034
readonly EXIT_PRE_SWITCH=10 EXIT_CORE=11 EXIT_ROLLED_BACK=20 EXIT_ROLLBACK_FAILED=21
# shellcheck disable=SC2034
readonly EXIT_MANUAL_ROLLBACK_FAILED=30 EXIT_SCHEMA_REVERT_FAILED=31

BUNDLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMPRO_HOME="${TEMPRO_HOME:-/opt/tempro}"
TEMPRO_STATE_DIR="${TEMPRO_STATE_DIR:-$TEMPRO_HOME/state}"
TEMPRO_BACKUP_DIR="${TEMPRO_BACKUP_DIR:-/data/backups}"
TEMPRO_ENV_FILE="${TEMPRO_ENV_FILE:-$TEMPRO_HOME/.env}"
TEMPRO_BACKUP_KEEP="${TEMPRO_BACKUP_KEEP:-14}"
TEMPRO_READY_ATTEMPTS="${TEMPRO_READY_ATTEMPTS:-60}"
TEMPRO_VERIFY_ATTEMPTS="${TEMPRO_VERIFY_ATTEMPTS:-30}"
TEMPRO_POLL_INTERVAL="${TEMPRO_POLL_INTERVAL:-2}"
TEMPRO_DATA_MOUNT="${TEMPRO_DATA_MOUNT:-/data}"
# The pre-deploy dump is refused (before the switch) below this much free space.
TEMPRO_BACKUP_MIN_FREE_MB="${TEMPRO_BACKUP_MIN_FREE_MB:-2048}"

readonly CADDY_CONTAINER=tempro-caddy
readonly POSTGRES_CONTAINER=tempro-postgres
readonly REVERT_CONTAINER=tempro-schema-revert
readonly APP_PORT=8080
# The network Caddy reaches the slots on (compose.core.yml).
readonly APP_NETWORK=tempro

# ---- Logging -------------------------------------------------------------------

# Never fails: after a dropped SSH session stderr is a broken pipe, and a
# failing log line must not abort an undo in progress.
log() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2 2> /dev/null || true
}

die() {
  local code="$1"
  shift
  log "ERROR: $*"
  exit "$code"
}

# ---- Validation ----------------------------------------------------------------

# True for registry/repository[:tag]@sha256:<64 hex>, the only form deployed.
is_digest_ref() {
  [[ "${1:-}" =~ ^[a-z0-9]([a-z0-9._/-]*[a-z0-9])?(:[0-9]+)?(/[a-z0-9]([a-z0-9._-]*[a-z0-9])?)*(:[A-Za-z0-9_][A-Za-z0-9._-]{0,127})?@sha256:[0-9a-f]{64}$ ]]
}

is_slot() {
  [[ "${1:-}" == blue || "${1:-}" == green ]]
}

# ---- Env file ------------------------------------------------------------------

# Prints the value of one KEY from the env file (last one wins, surrounding
# quotes removed). Never sources the file, so no secret enters the shell.
env_value() {
  local key="$1" line value
  [ -r "$TEMPRO_ENV_FILE" ] || return 0
  line="$(grep -E "^${key}=" "$TEMPRO_ENV_FILE" | tail -n1 || true)"
  value="${line#*=}"
  value="${value%\"}"
  value="${value#\"}"
  value="${value%\'}"
  value="${value#\'}"
  printf '%s' "$value"
}

domain() {
  local value
  value="$(env_value TEMPRO_DOMAIN)"
  [ -n "$value" ] || die "$EXIT_USAGE" "TEMPRO_DOMAIN is not set in $TEMPRO_ENV_FILE"
  printf '%s' "$value"
}

# ---- State ---------------------------------------------------------------------

# The Caddy container runs as root without capabilities (no DAC override), so
# it reads caddy/ through the "other" permission bits only.
ensure_state_dirs() {
  mkdir -p "$TEMPRO_STATE_DIR/images" "$TEMPRO_STATE_DIR/caddy" "$TEMPRO_BACKUP_DIR" &&
    chmod 0755 "$TEMPRO_STATE_DIR/caddy"
}

# Writes stdin to a file atomically (temp file in the same dir + rename) with
# an explicit mode, 0644 by default: mktemp creates 0600 files, which Caddy
# could not read. No state file holds a secret. Refuses empty input and
# returns non-zero on any failure, leaving the old file in place; callers
# often run in `if`/`||` context, where `set -e` does not apply.
write_atomic() {
  local target="$1" mode="${2:-0644}" tmp
  tmp="$(mktemp "$target.XXXXXX")" || {
    log "ERROR: cannot create a temp file next to $target"
    return 1
  }
  if ! cat > "$tmp" || [ ! -s "$tmp" ] || ! chmod "$mode" "$tmp" || ! mv -f "$tmp" "$target"; then
    rm -f "$tmp"
    log "ERROR: could not write $target"
    return 1
  fi
}

read_state() {
  local file="$TEMPRO_STATE_DIR/$1"
  if [ -s "$file" ]; then
    head -n1 "$file"
  fi
}

active_slot() {
  local slot
  slot="$(read_state active)"
  if [ -z "$slot" ]; then
    echo none
    return 0
  fi
  is_slot "$slot" || die "$EXIT_USAGE" "corrupt state: active slot '$slot'"
  echo "$slot"
}

previous_slot() {
  local slot
  slot="$(read_state previous)"
  if [ -n "$slot" ] && ! is_slot "$slot"; then
    die "$EXIT_USAGE" "corrupt state: previous slot '$slot'"
  fi
  printf '%s' "$slot"
}

slot_image() {
  read_state "images/$1"
}

other_slot() {
  case "$1" in
    blue) echo green ;;
    green | none) echo blue ;;
    *) die "$EXIT_USAGE" "unknown slot '$1'" ;;
  esac
}

# history.log columns: time action slot image from_slot from_image result
record_history() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$@" \
    >> "$TEMPRO_STATE_DIR/history.log"
}

# ---- Host preconditions ---------------------------------------------------------

# PostgreSQL, the dumps and this state must never land on the boot volume.
require_data_mount() {
  mountpoint -q "$TEMPRO_DATA_MOUNT" ||
    die "$EXIT_USAGE" "$TEMPRO_DATA_MOUNT is not mounted: refusing to run (see RUNBOOK)"
}

# ---- Locking -------------------------------------------------------------------

# Serializes deploy, rollback and finalize on this host. The lock is released
# when the process exits.
acquire_lock() {
  require_data_mount
  ensure_state_dirs
  exec 9> "$TEMPRO_STATE_DIR/deploy.lock"
  flock -n 9 || die "$EXIT_LOCKED" "another deploy, rollback or finalize is running"
}

# ---- Docker Compose ------------------------------------------------------------

# Runs docker compose for one app slot. The project name and container alias
# are derived from the slot; the image comes from the caller.
compose_app() {
  local slot="$1" image="$2"
  shift 2
  TEMPRO_SLOT="$slot" TEMPRO_IMAGE="$image" docker compose \
    -p "tempro-$slot" \
    -f "$BUNDLE_DIR/compose.app.yml" \
    --env-file "$TEMPRO_ENV_FILE" \
    "$@"
}

compose_core() {
  docker compose \
    -p tempro-core \
    -f "$BUNDLE_DIR/compose.core.yml" \
    --env-file "$TEMPRO_ENV_FILE" \
    "$@"
}

# Prints whose X-Forwarded-For the app believes: TEMPRO_TRUSTED_PROXIES of the
# env file or, by default, the subnets of the network shared with Caddy. The
# slots publish no port, so only the containers of this bundle and the host
# itself can connect from there. Not Caddy's own address: it changes when the
# container is recreated, while a running slot keeps its settings.
trusted_proxies() {
  local configured subnets
  configured="$(env_value TEMPRO_TRUSTED_PROXIES)"
  # Blank is unset, as for the server.
  if [[ "$configured" =~ [^[:space:]] ]]; then
    printf '%s' "$configured"
    return 0
  fi
  subnets="$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}},{{end}}' "$APP_NETWORK" 2> /dev/null)" || return 1
  subnets="${subnets%,}"
  [[ "$subnets" =~ ^[0-9A-Fa-f.:]+/[0-9]+(,[0-9A-Fa-f.:]+/[0-9]+)*$ ]] || return 1
  printf '%s' "$subnets"
}

# compose_app up of the app. Fails without starting it when nobody could be
# trusted: every visitor would then share the rate limit of Caddy.
start_slot() {
  local slot="$1" image="$2" proxies
  shift 2
  proxies="$(trusted_proxies)" || {
    log "cannot find out the subnet of the Docker network $APP_NETWORK"
    return 1
  }
  TEMPRO_TRUSTED_PROXIES="$proxies" compose_app "$slot" "$image" up -d "$@" app
}

# Best effort: a slot that keeps running is only a warning.
stop_slot() {
  local slot="$1" image
  image="$(slot_image "$slot")"
  log "stopping slot $slot (kept for a later start)"
  compose_app "$slot" "${image:-unused}" stop app || log "WARN: could not stop slot $slot"
}

# True only when Docker answers and lists no such running container.
slot_is_stopped() {
  local running
  running="$(docker ps -q --filter "name=^tempro-$1\$")" && [ -z "$running" ]
}

# ---- Probes --------------------------------------------------------------------

# One HTTP GET from inside the Docker network (through the Caddy container).
probe_internal() {
  local slot="$1" path="$2"
  docker exec "$CADDY_CONTAINER" wget -q -T 3 -O /dev/null "http://tempro-$slot:$APP_PORT$path" > /dev/null 2>&1
}

wait_ready() {
  local slot="$1" attempt
  for ((attempt = 1; attempt <= TEMPRO_READY_ATTEMPTS; attempt++)); do
    if probe_internal "$slot" /readyz; then
      log "slot $slot is ready (attempt $attempt)"
      return 0
    fi
    sleep "$TEMPRO_POLL_INTERVAL"
  done
  log "slot $slot did not become ready after $TEMPRO_READY_ATTEMPTS attempts"
  return 1
}

# Checks run against the new slot directly, before it receives traffic.
smoke_test() {
  local slot="$1" path
  for path in /healthz /readyz; do
    probe_internal "$slot" "$path" || {
      log "smoke test failed: GET $path on slot $slot"
      return 1
    }
  done
  log "smoke tests passed on slot $slot"
}

# Verifies through Caddy, with TLS on the real domain, that the app answers and
# that the loaded config points at the expected slot (or the maintenance page).
verify_via_caddy() {
  local slot="$1" host attempt
  host="$(domain)"
  for ((attempt = 1; attempt <= TEMPRO_VERIFY_ATTEMPTS; attempt++)); do
    if caddy_points_to "$slot" &&
      curl -fsS -o /dev/null --max-time 5 --resolve "$host:443:127.0.0.1" "https://$host/readyz" 2> /dev/null; then
      log "verified https://$host/readyz through Caddy on slot $slot"
      return 0
    fi
    sleep "$TEMPRO_POLL_INTERVAL"
  done
  log "verification through Caddy failed for slot $slot"
  return 1
}

# The config Caddy holds in memory (JSON), from its admin API.
caddy_config() {
  docker exec "$CADDY_CONTAINER" wget -q -T 3 -O - http://127.0.0.1:2019/config/ 2> /dev/null
}

caddy_points_to() {
  local config
  config="$(caddy_config)" || return 1
  grep -q "tempro-$1:$APP_PORT" <<< "$config"
}

# Where traffic goes: blue, green or maintenance. Caddy's loaded config is the
# source of truth; while its admin API is unreachable (Caddy stopped), the
# upstream file it will load on start.
live_slot() {
  local config
  config="$(caddy_config)" || config="$(cat "$(upstream_file)" 2> /dev/null || true)"
  case "$config" in
    *"tempro-blue:$APP_PORT"*) echo blue ;;
    *"tempro-green:$APP_PORT"*) echo green ;;
    *) echo maintenance ;;
  esac
}

dump_slot_logs() {
  docker logs --tail 50 "tempro-$1" 2>&1 | redact_secrets >&2 || true
}

# True for a non-empty value made only of postgres-preflight's characters.
is_redactable_secret() {
  [[ "$1" =~ ^[A-Za-z0-9._~-]+$ ]]
}

# Matches a line that assigns $1 in any form docker compose accepts: optional
# indentation, export prefix, spaces around = or the KEY: value form. Compose
# skips a UTF-8 byte order mark, so the first line may start with one.
assignment_of() {
  printf '^(\xEF\xBB\xBF)?[[:space:]]*(export[[:space:]]+)?%s[[:space:]]*[=:]' "$1"
}

# True when env_value reads $1 exactly as docker compose would: the key is
# not set in the process environment (compose would prefer it), the env file
# assigns it on exactly one line in any form compose accepts, a quoted value
# closes on that same line, and no unquoted value ends in a quote (env_value
# would strip it, compose would not).
secret_source_is_unambiguous() {
  local key="$1" line raw
  [ -z "${!key+set}" ] || return 1
  [ -r "$TEMPRO_ENV_FILE" ] || return 1
  [ "$(grep -cE "$(assignment_of "$key")" "$TEMPRO_ENV_FILE")" = 1 ] || return 1
  line="$(grep -E "^${key}=" "$TEMPRO_ENV_FILE")" || return 1
  raw="${line#*=}"
  case "$raw" in
    \"*) [ "${#raw}" -ge 2 ] && [ "${raw: -1}" = '"' ] ;;
    \'*) [ "${#raw}" -ge 2 ] && [ "${raw: -1}" = "'" ] ;;
    *\" | *\') return 1 ;;
    *) return 0 ;;
  esac
}

# True when docker compose could take $1 from anywhere, in any form.
secret_is_mentioned() {
  [ -n "${!1+set}" ] || grep -qsE "$(assignment_of "$1")" "$TEMPRO_ENV_FILE"
}

# Indents stdin for the log and replaces every literal occurrence of the
# database passwords and the Turnstile secret key with [redacted]: PostgreSQL prints the text of a failing
# statement (log_min_error_statement), and roles.sql's ALTER ROLE carries
# TEMPRO_APP_DB_PASSWORD. Pure bash matching, so no character of a value is
# treated as a pattern; longer values go first, so one secret inside another
# cannot leave a fragment behind.
#
# Fails closed: when either password cannot be read, or does not have the
# only shape postgres-preflight lets through (A-Za-z0-9._~-), nothing is
# printed. env_value is not docker compose's parser; an inline comment, an
# export prefix, trailing whitespace or a CR makes the two disagree, and each
# of those leaves a character outside that set (or an empty value). A second
# assignment, a multi-line quoted value or an override from the process
# environment is caught by secret_source_is_unambiguous.
# The Turnstile key is optional: only when the env file or the environment
# mentions it with a value does the same rule apply to it.
# Caddy access log lines (client IPs, request paths) are dropped and counted.
redact_secrets() {
  local line secret owner app turnstile omitted=0 i j
  owner="$(env_value POSTGRES_PASSWORD)"
  app="$(env_value TEMPRO_APP_DB_PASSWORD)"
  if ! secret_source_is_unambiguous POSTGRES_PASSWORD || ! secret_source_is_unambiguous TEMPRO_APP_DB_PASSWORD ||
    ! is_redactable_secret "$owner" || ! is_redactable_secret "$app"; then
    cat > /dev/null
    printf '    %s\n' "(output suppressed: the database passwords to redact could not be read from $TEMPRO_ENV_FILE as plain KEY=value lines)"
    return 0
  fi
  local -a secrets=("$owner" "$app")
  if secret_is_mentioned TEMPRO_TURNSTILE__SECRET_KEY; then
    turnstile="$(env_value TEMPRO_TURNSTILE__SECRET_KEY)"
    if ! secret_source_is_unambiguous TEMPRO_TURNSTILE__SECRET_KEY ||
      { [ -n "$turnstile" ] && ! is_redactable_secret "$turnstile"; }; then
      cat > /dev/null
      printf '    %s\n' "(output suppressed: the Turnstile secret key to redact could not be read from $TEMPRO_ENV_FILE as a plain KEY=value line)"
      return 0
    fi
    [ -z "$turnstile" ] || secrets+=("$turnstile")
  fi
  for ((i = 0; i < ${#secrets[@]}; i++)); do
    for ((j = i + 1; j < ${#secrets[@]}; j++)); do
      if [ "${#secrets[j]}" -gt "${#secrets[i]}" ]; then
        secret="${secrets[i]}"
        secrets[i]="${secrets[j]}"
        secrets[j]="$secret"
      fi
    done
  done
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *'"logger":"http.log.access'*)
        omitted=$((omitted + 1))
        continue
        ;;
    esac
    for secret in "${secrets[@]}"; do
      line="${line//"$secret"/[redacted]}"
    done
    printf '    %s\n' "$line"
  done
  [ "$omitted" -eq 0 ] || printf '    %s\n' "($omitted access log line(s) omitted)"
}

# Last log lines of every core container, for a failed core start, through
# redact_secrets.
dump_core_logs() {
  local container
  for container in tempro-postgres-preflight tempro-postgres-datadir "$POSTGRES_CONTAINER" tempro-postgres-roles "$CADDY_CONTAINER"; do
    log "$container:"
    docker logs --tail 50 "$container" 2>&1 | redact_secrets >&2 || true
  done
  dump_postgres_context
}

# How PostgreSQL runs and what its data directory looks like on the host,
# seen through a throwaway container of the same image (no SSH needed).
dump_postgres_context() {
  local image
  log "$POSTGRES_CONTAINER runtime:"
  docker inspect -f 'user={{.Config.User}} userns={{.HostConfig.UsernsMode}} capdrop={{.HostConfig.CapDrop}} secopt={{.HostConfig.SecurityOpt}} mounts={{json .Mounts}}' \
    "$POSTGRES_CONTAINER" 2>&1 | redact_secrets >&2 || true
  docker info -f 'security={{.SecurityOptions}} driver={{.Driver}}' 2>&1 | redact_secrets >&2 || true
  image="$(docker inspect -f '{{.Config.Image}}' "$POSTGRES_CONTAINER" 2> /dev/null || true)"
  [ -n "$image" ] || return 0
  log "data directory on the host:"
  docker run --rm --network none --entrypoint sh -v "${TEMPRO_DATA_DIR:-/data}:/d:ro" "$image" \
    -c 'id; ls -land /d /d/postgres; ls -lan /d/postgres' 2>&1 | redact_secrets >&2 || true
}

# ---- Caddy upstream ------------------------------------------------------------

upstream_file() {
  echo "$TEMPRO_STATE_DIR/caddy/upstream.caddy"
}

render_upstream() {
  local slot="$1"
  cat << EOF
# Managed by deploy.sh/rollback.sh: do not edit. Active slot: $slot
reverse_proxy tempro-$slot:$APP_PORT {
	health_uri /readyz
	health_interval 2s
	health_timeout 2s
	health_status 200
	fail_duration 5s
	max_fails 3
	lb_try_duration 10s
	lb_try_interval 250ms
}
EOF
}

render_maintenance() {
  cat << 'EOF'
# Managed by the deploy scripts: no slot is serving yet.
header Retry-After 120
respond "tempro is being deployed. Please retry in a few minutes." 503
EOF
}

render_target() {
  if [ "$1" = maintenance ]; then render_maintenance; else render_upstream "$1"; fi
}

caddy_reload() {
  docker exec "$CADDY_CONTAINER" caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile > /dev/null 2>&1
}

# Points Caddy at `target` (blue|green|maintenance). Caddy validates the new
# config on reload and keeps the old one when it is rejected; the file is then
# restored too, so disk and memory never disagree.
#
# Usually called in `if`/`||` context, where `set -e` is off: every step is
# checked explicitly and Caddy is only reloaded once the new file is in place.
switch_upstream() {
  local target="$1" file backup
  file="$(upstream_file)"
  backup="$file.prev"
  ensure_state_dirs || {
    log "ERROR: cannot create $TEMPRO_STATE_DIR/caddy; caddy untouched"
    return 1
  }
  if [ -f "$file" ]; then
    cp -p "$file" "$backup" || {
      log "ERROR: cannot back up $file; caddy untouched"
      return 1
    }
  else
    render_maintenance | write_atomic "$backup" || return 1
  fi

  render_target "$target" | write_atomic "$file" || {
    log "ERROR: cannot write $file; caddy untouched"
    return 1
  }

  if caddy_reload; then
    log "caddy now routes to $target"
    return 0
  fi
  log "caddy rejected the new upstream; restoring the previous one"
  write_atomic "$file" < "$backup"
  caddy_reload || log "WARN: reloading the restored upstream failed as well"
  return 1
}

# ---- Database ------------------------------------------------------------------

# Prints the highest migration applied to the database, `failed` when one is
# marked as failed (or none is recorded). Read-only.
database_schema_version() {
  docker exec -e PGOPTIONS="-c default_transaction_read_only=on" "$POSTGRES_CONTAINER" \
    psql -X -At -v ON_ERROR_STOP=1 -U tempro -d tempro \
    -c "SELECT CASE WHEN bool_and(success) THEN max(version)::text ELSE 'failed' END FROM _sqlx_migrations"
}

# ---- Backups -------------------------------------------------------------------

# The file written by the last successful backup_database.
LAST_DUMP=""

check_backup_space() {
  local kind="$1" free_mb
  free_mb="$(df -Pm "$TEMPRO_BACKUP_DIR" 2> /dev/null | awk 'NR == 2 { print $4 }')"
  if ! [[ "$free_mb" =~ ^[0-9]+$ ]] || ((free_mb < TEMPRO_BACKUP_MIN_FREE_MB)); then
    log "not enough free space for the $kind dump in $TEMPRO_BACKUP_DIR: ${free_mb:-unknown} MB free, $TEMPRO_BACKUP_MIN_FREE_MB MB required (TEMPRO_BACKUP_MIN_FREE_MB)"
    return 1
  fi
}

# Dumps the database; `kind` (pre-deploy or pre-revert) goes in the file name.
# Called in `||` context: every failure is checked explicitly. The dump holds
# every row of the database, so it is created private (umask 077).
backup_database() {
  local kind="${1:-pre-deploy}" stamp file
  check_backup_space "$kind" || return 1
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  file="$TEMPRO_BACKUP_DIR/tempro-$stamp-$kind.dump"
  log "$kind dump to $file"
  if ! (umask 077 && docker exec "$POSTGRES_CONTAINER" pg_dump -U tempro -d tempro -Fc > "$file.partial"); then
    rm -f "$file.partial"
    return 1
  fi
  mv -f "$file.partial" "$file" || return 1
  LAST_DUMP="$file"
  prune_backups
}

# Keeps the newest TEMPRO_BACKUP_KEEP dumps of both kinds together. Never
# deletes the one just taken, nor the first dump of a revert being resumed.
prune_backups() {
  local dumps=() file excess
  # One glob, not one per kind: its results are sorted and the names start
  # with a UTC stamp of fixed width, so this is oldest first.
  for file in "$TEMPRO_BACKUP_DIR"/tempro-*-pre-*.dump; do
    [[ "${file##*/}" =~ ^tempro-[0-9]{8}T[0-9]{6}Z-pre-(deploy|revert)\.dump$ ]] && dumps+=("$file")
  done
  excess=$((${#dumps[@]} - TEMPRO_BACKUP_KEEP))
  for file in "${dumps[@]}"; do
    ((excess > 0)) || break
    [ "$file" != "$LAST_DUMP" ] && [ "$file" != "${REVERT_DUMP:-}" ] || continue
    log "pruning old dump ${file##*/}"
    rm -f -- "$file"
    excess=$((excess - 1))
  done
}

# ---- Schema revert ---------------------------------------------------------------

schema_revert_file() {
  echo "$TEMPRO_STATE_DIR/schema-revert"
}

# Reads the recorded schema revert into REVERT_*. False unless it is valid
# and its slot and image still serve: any later deploy or rollback makes it
# obsolete, and resuming it then would revert the schema of a newer release.
read_schema_revert() {
  REVERT_SLOT="" REVERT_IMAGE="" REVERT_FROM="" REVERT_FROM_IMAGE="" REVERT_VERSION="" REVERT_DUMP=""
  [ -s "$(schema_revert_file)" ] || return 1
  IFS=$'\t' read -r REVERT_SLOT REVERT_IMAGE REVERT_FROM REVERT_FROM_IMAGE REVERT_VERSION REVERT_DUMP \
    < "$(schema_revert_file)" || true
  is_slot "$REVERT_SLOT" && is_digest_ref "$REVERT_IMAGE" &&
    is_slot "$REVERT_FROM" && is_digest_ref "$REVERT_FROM_IMAGE" &&
    is_schema_version "$REVERT_VERSION" && [ -n "$REVERT_DUMP" ] &&
    [ "$(active_slot)" = "$REVERT_SLOT" ] && [ "$(slot_image "$REVERT_SLOT")" = "$REVERT_IMAGE" ]
}

# At most 18 digits, so bash arithmetic never overflows.
is_schema_version() {
  [[ "${1:-}" =~ ^[1-9][0-9]{0,17}$ ]]
}

# A killed run or a dropped session can leave the one-shot revert container
# running on its own. Killing it is safe: PostgreSQL rolls back the down in
# flight. Fails when the container is still there.
remove_revert_container() {
  local left
  docker rm -f "$REVERT_CONTAINER" > /dev/null 2>&1 || true
  left="$(docker ps -aq --filter "name=^$REVERT_CONTAINER\$")" && [ -z "$left" ]
}

# ---- Interrupted switches --------------------------------------------------------

pending_file() {
  echo "$TEMPRO_STATE_DIR/pending"
}

# Records a switch about to happen: op (deploy|rollback), target slot and
# image, the slot traffic comes from (or none) and its image.
write_pending() {
  printf '%s\t%s\t%s\t%s\t%s\n' "$@" | write_atomic "$(pending_file)"
}

clear_pending() {
  rm -f "$(pending_file)"
}

# Set by reconcile_state: none, completed or rolled-back.
RECONCILED=none

# Brings the state and Caddy back in line after an interrupted switch. Run
# under the lock before anything else, and by the signal traps. Caddy's live
# config decides; a switch that did not reach its commit point (`active`
# written) is undone, one that did is completed. Without a pending switch the
# state and Caddy must already agree; otherwise it refuses (exit 21) rather
# than guess which slot serves traffic.
reconcile_state() {
  local op target image from from_image active live desired
  RECONCILED=none
  active="$(active_slot)"
  live="$(live_slot)"

  if [ ! -s "$(pending_file)" ]; then
    desired="$active"
    [ "$active" != none ] || desired=maintenance
    [ "$live" = "$desired" ] ||
      die "$EXIT_ROLLBACK_FAILED" "Caddy routes to $live but the state says $active: manual action required (see status.sh)"
    return 0
  fi

  IFS=$'\t' read -r op target image from from_image < "$(pending_file)" || true
  if ! { [ "$op" = deploy ] || [ "$op" = rollback ]; } || ! is_slot "$target" ||
    ! { [ "$from" = none ] || is_slot "$from"; }; then
    die "$EXIT_ROLLBACK_FAILED" "corrupt $(pending_file): manual action required"
  fi

  if [ "$active" = "$target" ]; then
    log "the interrupted $op to $target passed its commit point: completing it"
    if [ "$from" = none ]; then
      rm -f "$TEMPRO_STATE_DIR/previous"
    else
      printf '%s\n' "$from" | write_atomic "$TEMPRO_STATE_DIR/previous" ||
        die "$EXIT_ROLLBACK_FAILED" "cannot record the previous slot: manual action required"
    fi
    record_history "$op" "$target" "$image" "$from" "$from_image" ok-reconciled
    clear_pending
    RECONCILED=completed
    return 0
  fi

  [ "$active" = "$from" ] ||
    die "$EXIT_ROLLBACK_FAILED" "pending $op from $from but the state says $active: manual action required"
  desired="$from"
  [ "$from" != none ] || desired=maintenance
  log "an interrupted $op to $target left Caddy on $live: routing back to $desired"

  if [ "$live" = "$desired" ]; then
    # Killed before the reload: make the file agree with what Caddy serves.
    render_target "$desired" | write_atomic "$(upstream_file)" ||
      die "$EXIT_ROLLBACK_FAILED" "cannot rewrite $(upstream_file): manual action required"
  elif [ "$live" != "$target" ]; then
    die "$EXIT_ROLLBACK_FAILED" "Caddy routes to $live, neither $desired nor $target: manual action required"
  elif ! caddy_config > /dev/null; then
    # Caddy is stopped: it loads the file when it starts.
    render_target "$desired" | write_atomic "$(upstream_file)" ||
      die "$EXIT_ROLLBACK_FAILED" "cannot rewrite $(upstream_file): manual action required"
  elif ! switch_upstream "$desired" || { [ "$desired" != maintenance ] && ! verify_via_caddy "$desired"; }; then
    record_history "$op" "$target" "$image" "$from" "$from_image" interrupted-rollback-failed
    die "$EXIT_ROLLBACK_FAILED" "routing back to $desired after an interrupted $op failed: manual action required"
  fi

  # A rollback's target is the slot kept for rollbacks: leave it running.
  [ "$op" != deploy ] || stop_slot "$target"
  record_history "$op" "$target" "$image" "$from" "$from_image" interrupted-rolled-back
  clear_pending
  RECONCILED=rolled-back
}

# Name of a function that on_interrupt calls once the state is reconciled, for
# a script with work left after its commit point. It exits if it applies.
AFTER_INTERRUPT=""

on_interrupt() {
  local signal="$1" undone="$2" untouched="$3"
  trap '' INT TERM HUP PIPE
  log "interrupted by SIG$signal"
  reconcile_state
  [ -z "$AFTER_INTERRUPT" ] || "$AFTER_INTERRUPT"
  case "$RECONCILED" in
    completed)
      log "the switch had been committed before the interruption"
      exit 0
      ;;
    rolled-back) die "$undone" "interrupted after the switch: traffic routed back" ;;
    *) die "$untouched" "interrupted before the switch: traffic untouched" ;;
  esac
}

# Installs the traps of a script that switches traffic, with its exit codes
# for "switch undone" and "nothing switched yet".
trap_interrupts() {
  local signal
  for signal in INT TERM HUP PIPE; do
    # shellcheck disable=SC2064 # expanded now on purpose
    trap "on_interrupt $signal $1 $2" "$signal"
  done
}
