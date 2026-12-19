#!/usr/bin/env bats
# Core stack bootstrap: bootstrap-core.sh

load test_helper

setup() {
  setup_env
}

@test "fails clearly when a required setting is missing" {
  sed -i '/^TEMPRO_DOMAIN=/d' "$TEMPRO_ENV_FILE"
  chmod 0600 "$TEMPRO_ENV_FILE"

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"TEMPRO_DOMAIN"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "fails when the env file is readable by others" {
  chmod 0644 "$TEMPRO_ENV_FILE"
  # Some filesystems (bind mounts from Windows) ignore modes: skip there.
  [ "$(stat -c %a "$TEMPRO_ENV_FILE")" = "644" ] || skip "filesystem ignores modes"
  chmod 0640 "$TEMPRO_ENV_FILE"
  [ "$(stat -c %a "$TEMPRO_ENV_FILE")" = "640" ] || skip "filesystem ignores modes"
  chmod 0644 "$TEMPRO_ENV_FILE"

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"0600"* ]]
}

@test "creates the maintenance upstream on a fresh host" {
  chmod 0600 "$TEMPRO_ENV_FILE"

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 0 ]
  [[ "$(upstream)" == *"respond"*"503"* ]]
  assert_called "compose -p tempro-core"
  assert_called "up -d --remove-orphans"
}

@test "keeps the live upstream on later runs" {
  chmod 0600 "$TEMPRO_ENV_FILE"
  seed_active green "$(image_ref 2)"

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 0 ]
  [[ "$(upstream)" == *"tempro-green:8080"* ]]
}

@test "fails when PostgreSQL never becomes healthy" {
  chmod 0600 "$TEMPRO_ENV_FILE"
  export STUB_CORE_UNHEALTHY=1

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 11 ]
}

@test "prints the core container logs when PostgreSQL never becomes healthy" {
  chmod 0600 "$TEMPRO_ENV_FILE"
  export STUB_CORE_UNHEALTHY=1

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 11 ]
  assert_called "docker logs --tail 50 tempro-postgres"
  [[ "$output" == *"tempro-postgres:"*"stub log line"* ]]
  assert_called "docker inspect -f"
  assert_called "ls -land /d /d/postgres"
}

@test "prints the core container logs when compose up fails" {
  chmod 0600 "$TEMPRO_ENV_FILE"
  export STUB_UP_RC=1

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 11 ]
  assert_called "docker logs --tail 50 tempro-postgres-preflight"
  assert_called "docker logs --tail 50 tempro-postgres"
  assert_called "docker logs --tail 50 tempro-caddy"
  [[ "$output" == *"stub log line"* ]]
}

@test "fails when the role setup fails" {
  chmod 0600 "$TEMPRO_ENV_FILE"
  export STUB_ROLES_EXIT=1

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 11 ]
  [[ "$output" == *"postgres-roles"* ]]
}

@test "refuses to run when /data is not mounted" {
  chmod 0600 "$TEMPRO_ENV_FILE"
  export STUB_NOT_MOUNTED=1

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not mounted"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "installs the bundle's Caddyfile next to the upstream, readable by Caddy" {
  chmod 0600 "$TEMPRO_ENV_FILE"
  umask 077

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 0 ]
  cmp "$BIN_DIR/../caddy/Caddyfile" "$TEMPRO_STATE_DIR/caddy/Caddyfile"
  [ "$(stat -c %a "$TEMPRO_STATE_DIR/caddy/Caddyfile")" = "644" ]
  [ "$(stat -c %a "$TEMPRO_STATE_DIR/caddy/upstream.caddy")" = "644" ]
}

@test "an interrupted switch is undone before Caddy can load it" {
  chmod 0600 "$TEMPRO_ENV_FILE"
  seed_active blue "$(image_ref 1)"
  # Killed after writing the upstream file, before the reload.
  seed_interrupted deploy green "$(image_ref 2)" blue "$(image_ref 1)" green
  seed_loaded blue

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 0 ]
  [[ "$(upstream)" == *"tempro-blue:8080"* ]]
  [ ! -e "$TEMPRO_STATE_DIR/pending" ]
  up_line="$(grep -n 'up -d --remove-orphans' "$STUB_LOG" | cut -d: -f1)"
  [ -n "$up_line" ]
}

@test "the core failure dump never prints a secret from the env file" {
  chmod 0600 "$TEMPRO_ENV_FILE"
  export STUB_CORE_UNHEALTHY=1
  export STUB_LOGS_TEXT="STATEMENT: ALTER ROLE tempro_server PASSWORD 'server-secret-value' owner-secret-value"

  run bash "$BIN_DIR/bootstrap-core.sh"
  [ "$status" -eq 11 ]
  [[ "$output" == *"STATEMENT: ALTER ROLE"* ]]
  [[ "$output" != *"server-secret-value"* ]]
  [[ "$output" != *"owner-secret-value"* ]]
  [[ "$output" == *"PASSWORD '[redacted]' [redacted]"* ]]
}
