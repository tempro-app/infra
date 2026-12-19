#!/usr/bin/env bash
# Starts (or updates) the core stack: PostgreSQL, its roles and Caddy.
# Idempotent: safe to run before every deploy.
#
#   bootstrap-core.sh
#
# Exit codes: 0 ok, 2 configuration error or /data not mounted, 3 locked,
# 11 core stack unhealthy, 21 an interrupted switch could not be undone or
# the state and Caddy disagree (manual action).

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly REQUIRED_SETTINGS=(TEMPRO_DOMAIN TEMPRO_ACME_EMAIL POSTGRES_PASSWORD TEMPRO_APP_DB_PASSWORD)

check_env_file() {
  local key mode
  [ -r "$TEMPRO_ENV_FILE" ] || die "$EXIT_USAGE" "missing $TEMPRO_ENV_FILE"
  mode="$(stat -c %a "$TEMPRO_ENV_FILE")"
  [ "$mode" = 600 ] || [ "$mode" = 400 ] ||
    die "$EXIT_USAGE" "$TEMPRO_ENV_FILE holds secrets and must be mode 0600 (is $mode)"
  for key in "${REQUIRED_SETTINGS[@]}"; do
    [ -n "$(env_value "$key")" ] || die "$EXIT_USAGE" "$key is not set in $TEMPRO_ENV_FILE"
  done
}

wait_postgres_healthy() {
  local attempt health
  for ((attempt = 1; attempt <= TEMPRO_READY_ATTEMPTS; attempt++)); do
    health="$(docker inspect -f '{{.State.Health.Status}}' "$POSTGRES_CONTAINER" 2> /dev/null || true)"
    [ "$health" = healthy ] && return 0
    sleep "$TEMPRO_POLL_INTERVAL"
  done
  return 1
}

main() {
  local roles_exit
  [ $# -eq 0 ] || die "$EXIT_USAGE" "usage: bootstrap-core.sh"
  check_env_file

  acquire_lock
  # Before Caddy can (re)load the upstream file: undo an interrupted switch.
  reconcile_state

  # Caddy mounts state/caddy, not the bundle, so swapping the bundle directory
  # never leaves the running container on a stale or deleted Caddyfile.
  write_atomic "$TEMPRO_STATE_DIR/caddy/Caddyfile" < "$BUNDLE_DIR/caddy/Caddyfile" ||
    die "$EXIT_CORE" "cannot install the Caddyfile"
  if [ ! -s "$(upstream_file)" ]; then
    log "fresh host: Caddy starts with the maintenance page"
    render_maintenance | write_atomic "$(upstream_file)" || die "$EXIT_CORE" "cannot write $(upstream_file)"
  fi

  log "starting the core stack"
  if ! compose_core up -d --remove-orphans; then
    dump_core_logs
    die "$EXIT_CORE" "docker compose up of the core stack failed"
  fi

  if ! wait_postgres_healthy; then
    dump_core_logs
    die "$EXIT_CORE" "PostgreSQL did not become healthy"
  fi

  # The one-shot role setup runs on every `up`; wait for it to finish.
  docker wait tempro-postgres-roles > /dev/null 2>&1 || true
  roles_exit="$(docker inspect -f '{{.State.ExitCode}}' tempro-postgres-roles 2> /dev/null || echo missing)"
  [ "$roles_exit" = 0 ] || die "$EXIT_CORE" "postgres-roles failed (exit $roles_exit): docker logs tempro-postgres-roles"

  [ "$(docker inspect -f '{{.State.Running}}' "$CADDY_CONTAINER" 2> /dev/null || true)" = true ] ||
    die "$EXIT_CORE" "Caddy is not running"
  # Picks up a Caddyfile changed by the bundle upload (a no-op otherwise).
  caddy_reload || die "$EXIT_CORE" "Caddy rejected its configuration"
  log "core stack is healthy"
}

main "$@"
