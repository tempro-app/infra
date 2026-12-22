#!/usr/bin/env bats
# Pure helpers of bin/lib.sh

load test_helper

setup() {
  setup_env
  # shellcheck source=../bin/lib.sh
  source "$BIN_DIR/lib.sh"
}

@test "the other slot of blue is green and vice versa" {
  [ "$(other_slot blue)" = "green" ]
  [ "$(other_slot green)" = "blue" ]
}

@test "the first deploy targets blue" {
  [ "$(other_slot none)" = "blue" ]
}

@test "the active slot defaults to none" {
  [ "$(active_slot)" = "none" ]
}

@test "a corrupt active slot is an error" {
  mkdir -p "$TEMPRO_STATE_DIR"
  echo purple > "$TEMPRO_STATE_DIR/active"
  run active_slot
  [ "$status" -ne 0 ]
}

@test "accepts digest references only" {
  is_digest_ref "$(image_ref 1)"
  is_digest_ref "ghcr.io/tempro-app/tempro:edge@sha256:$(printf '%064d' 7)"
  ! is_digest_ref "ghcr.io/tempro-app/tempro:edge"
  ! is_digest_ref "ghcr.io/tempro-app/tempro@sha256:abc"
  ! is_digest_ref "ghcr.io/tempro-app/tempro@sha256:$(printf '%064d' 1) ; rm -rf /"
  ! is_digest_ref ""
}

@test "the upstream checks /readyz actively and retries during switches" {
  out="$(render_upstream green)"
  [[ "$out" == *"reverse_proxy tempro-green:8080"* ]]
  [[ "$out" == *"health_uri /readyz"* ]]
  [[ "$out" == *"lb_try_duration"* ]]
}

@test "reads single values from the env file without exposing the rest" {
  [ "$(env_value TEMPRO_DOMAIN)" = "tempro.example.test" ]
  [ -z "$(env_value MISSING_KEY)" ]
}

@test "reads quoted values from the env file" {
  echo 'TEMPRO_ACME_EMAIL="quoted@example.test"' >> "$TEMPRO_ENV_FILE"
  [ "$(env_value TEMPRO_ACME_EMAIL)" = "quoted@example.test" ]
}

@test "write_atomic leaves files Caddy (another uid, no capabilities) can read" {
  umask 077
  ensure_state_dirs
  render_upstream blue | write_atomic "$(upstream_file)"
  [ "$(stat -c %a "$(upstream_file)")" = "644" ]
  [ "$(stat -c %a "$TEMPRO_STATE_DIR/caddy")" = "755" ]
}

@test "write_atomic takes an explicit mode and leaves no temp file behind" {
  mkdir -p "$TEMPRO_STATE_DIR"
  echo value | write_atomic "$TEMPRO_STATE_DIR/file" 0600
  [ "$(stat -c %a "$TEMPRO_STATE_DIR/file")" = "600" ]
  [ "$(ls "$TEMPRO_STATE_DIR")" = "file" ]
}

@test "write_atomic refuses empty input and keeps the old file" {
  mkdir -p "$TEMPRO_STATE_DIR"
  echo old > "$TEMPRO_STATE_DIR/file"
  run write_atomic "$TEMPRO_STATE_DIR/file" < /dev/null
  [ "$status" -ne 0 ]
  [ "$(cat "$TEMPRO_STATE_DIR/file")" = "old" ]
  [ "$(ls "$TEMPRO_STATE_DIR")" = "file" ]
}

@test "switch_upstream fails without reloading when the upstream cannot be written" {
  ensure_state_dirs
  render_upstream blue > "$(upstream_file)"
  mv() { return 1; }

  run switch_upstream green
  [ "$status" -eq 1 ]
  [[ "$(cat "$(upstream_file)")" == *"tempro-blue:8080"* ]]
  refute_called "caddy reload"
}

@test "switch_upstream fails without reloading when the backup cannot be taken" {
  ensure_state_dirs
  render_upstream blue > "$(upstream_file)"
  cp() { return 1; }

  run switch_upstream green
  [ "$status" -eq 1 ]
  [[ "$(cat "$(upstream_file)")" == *"tempro-blue:8080"* ]]
  refute_called "caddy reload"
}

@test "the live slot comes from Caddy, and from the file while Caddy is down" {
  ensure_state_dirs
  render_upstream blue > "$(upstream_file)"
  seed_loaded green
  [ "$(live_slot)" = "green" ]
  export STUB_CADDY_DOWN=1
  [ "$(live_slot)" = "blue" ]
  render_maintenance > "$(upstream_file)"
  [ "$(live_slot)" = "maintenance" ]
}

@test "the admin API client and bind use 127.0.0.1, never localhost (::1 first)" {
  seed_active blue "$(image_ref 1)"
  [ "$(live_slot)" = "blue" ]
  assert_called "wget -q -T 3 -O - http://127.0.0.1:2019/config/"
  grep -qx $'\tadmin 127.0.0.1:2019' "$BIN_DIR/../caddy/Caddyfile"
  ! grep -rq "localhost:2019" "$BIN_DIR" "$BIN_DIR/../caddy/Caddyfile"
}

@test "redact_secrets replaces both database passwords" {
  run redact_secrets <<< "a owner-secret-value b server-secret-value"
  [ "$status" -eq 0 ]
  [ "$output" = "    a [redacted] b [redacted]" ]
}

@test "redact_secrets suppresses the dump when a password cannot be read" {
  sed -i '/^TEMPRO_APP_DB_PASSWORD=/d' "$TEMPRO_ENV_FILE"

  run redact_secrets <<< "STATEMENT: ALTER ROLE tempro_server PASSWORD 'leaked-value' owner-secret-value"
  [ "$status" -eq 0 ]
  [[ "$output" != *"leaked-value"* ]]
  [[ "$output" != *"owner-secret-value"* ]]
  [[ "$output" == *"suppressed"* ]]
}

@test "redact_secrets drops Caddy access log lines and counts them" {
  input='{"level":"info","logger":"http.log.access.log0","msg":"handled request","request":{"remote_ip":"203.0.113.7"}}
{"level":"error","logger":"tls","msg":"could not get certificate"}'

  run redact_secrets <<< "$input"
  [ "$status" -eq 0 ]
  [[ "$output" != *"203.0.113.7"* ]]
  [[ "$output" == *"could not get certificate"* ]]
  [[ "$output" == *"1 access log line(s) omitted"* ]]
}

@test "redact_secrets leaves no fragment when one password contains the other" {
  sed -i '/^TEMPRO_APP_DB_PASSWORD=/d' "$TEMPRO_ENV_FILE"
  echo 'TEMPRO_APP_DB_PASSWORD=pre-owner-secret-value-post' >> "$TEMPRO_ENV_FILE"

  run redact_secrets <<< "x pre-owner-secret-value-post y owner-secret-value"
  [ "$output" = "    x [redacted] y [redacted]" ]
}

# Any env line env_value reads differently from docker compose yields a value
# outside the preflight character set, so the dump must be suppressed.
assert_misread_value_suppresses() {
  sed -i '/^TEMPRO_APP_DB_PASSWORD=/d' "$TEMPRO_ENV_FILE"
  printf '%s\n' "$1" >> "$TEMPRO_ENV_FILE"

  run redact_secrets <<< "STATEMENT: PASSWORD 'server-secret-value'"
  [ "$status" -eq 0 ]
  [[ "$output" != *"server-secret-value"* ]]
  [[ "$output" == *"suppressed"* ]]
}

@test "redact_secrets suppresses the dump on an inline comment" {
  assert_misread_value_suppresses 'TEMPRO_APP_DB_PASSWORD=server-secret-value # rotated'
}

@test "redact_secrets suppresses the dump on an export prefix" {
  assert_misread_value_suppresses 'export TEMPRO_APP_DB_PASSWORD=server-secret-value'
}

@test "redact_secrets suppresses the dump on trailing whitespace or CR" {
  assert_misread_value_suppresses 'TEMPRO_APP_DB_PASSWORD=server-secret-value '
  assert_misread_value_suppresses $'TEMPRO_APP_DB_PASSWORD=server-secret-value\r'
}

@test "redact_secrets suppresses the dump on a quoted value with a comment" {
  assert_misread_value_suppresses 'TEMPRO_APP_DB_PASSWORD="server-secret-value" # rotated'
}

@test "redact_secrets suppresses the dump when the env file is missing" {
  rm -f "$TEMPRO_ENV_FILE"

  run redact_secrets <<< "owner-secret-value"
  [ "$status" -eq 0 ]
  [[ "$output" != *"owner-secret-value"* ]]
  [[ "$output" == *"suppressed"* ]]
}

# The valid line stays; a later line that docker compose would also read
# (and that wins) must suppress the dump.
assert_conflicting_line_suppresses() {
  printf '%s\n' "$1" >> "$TEMPRO_ENV_FILE"

  run redact_secrets <<< "STATEMENT: PASSWORD 'other-secret-value'"
  [ "$status" -eq 0 ]
  [[ "$output" != *"other-secret-value"* ]]
  [[ "$output" == *"suppressed"* ]]
}

@test "redact_secrets suppresses the dump on a later export duplicate" {
  assert_conflicting_line_suppresses 'export TEMPRO_APP_DB_PASSWORD=other-secret-value'
}

@test "redact_secrets suppresses the dump on a later indented duplicate" {
  assert_conflicting_line_suppresses '  TEMPRO_APP_DB_PASSWORD = other-secret-value'
}

@test "redact_secrets suppresses the dump on a multi-line quoted value" {
  sed -i '/^TEMPRO_APP_DB_PASSWORD=/d' "$TEMPRO_ENV_FILE"
  printf '%s\n%s\n' 'TEMPRO_APP_DB_PASSWORD="server-secret' 'value-rest"' >> "$TEMPRO_ENV_FILE"

  run redact_secrets <<< "server-secret value-rest"
  [ "$status" -eq 0 ]
  [[ "$output" != *"value-rest"* ]]
  [[ "$output" == *"suppressed"* ]]
}

@test "redact_secrets suppresses the dump when a password is set in the environment" {
  export POSTGRES_PASSWORD=env-override-value

  run redact_secrets <<< "env-override-value"
  [ "$status" -eq 0 ]
  [[ "$output" != *"env-override-value"* ]]
  [[ "$output" == *"suppressed"* ]]
}

@test "redact_secrets still redacts a plain file with matching single quotes" {
  sed -i '/^TEMPRO_APP_DB_PASSWORD=/d' "$TEMPRO_ENV_FILE"
  echo "TEMPRO_APP_DB_PASSWORD='server-secret-value'" >> "$TEMPRO_ENV_FILE"

  run redact_secrets <<< "x server-secret-value"
  [ "$output" = "    x [redacted]" ]
}

@test "redact_secrets suppresses the dump on a later YAML-style duplicate" {
  assert_conflicting_line_suppresses 'TEMPRO_APP_DB_PASSWORD: other-secret-value'
}

@test "redact_secrets suppresses the dump on a duplicated owner password" {
  assert_conflicting_line_suppresses 'export POSTGRES_PASSWORD=other-secret-value'
}

@test "redact_secrets suppresses the dump on an unopened trailing quote" {
  sed -i '/^TEMPRO_APP_DB_PASSWORD=/d' "$TEMPRO_ENV_FILE"
  echo 'TEMPRO_APP_DB_PASSWORD=server-secret-value"' >> "$TEMPRO_ENV_FILE"

  run redact_secrets <<< "server-secret-value"
  [[ "$output" != *"server-secret-value"* ]]
  [[ "$output" == *"suppressed"* ]]
}

@test "redact_secrets replaces the Turnstile secret when there is one" {
  echo 'TEMPRO_TURNSTILE__SECRET_KEY=0x4AAA-turnstile_secret' >> "$TEMPRO_ENV_FILE"

  run redact_secrets <<< "a 0x4AAA-turnstile_secret b owner-secret-value c server-secret-value"
  [ "$output" = "    a [redacted] b [redacted] c [redacted]" ]
}

@test "redact_secrets works without a Turnstile secret, absent or empty" {
  for line in '# TEMPRO_TURNSTILE__SECRET_KEY=' 'TEMPRO_TURNSTILE__SECRET_KEY=' 'TEMPRO_TURNSTILE__SECRET_KEY=""'; do
    sed -i '/TURNSTILE/d' "$TEMPRO_ENV_FILE"
    echo "$line" >> "$TEMPRO_ENV_FILE"
    run redact_secrets <<< "x owner-secret-value"
    [ "$output" = "    x [redacted]" ]
  done
}

@test "redact_secrets leaves no fragment when a password is inside the Turnstile secret" {
  echo 'TEMPRO_TURNSTILE__SECRET_KEY=0x-server-secret-value-9' >> "$TEMPRO_ENV_FILE"

  run redact_secrets <<< "x 0x-server-secret-value-9 y server-secret-value"
  [ "$output" = "    x [redacted] y [redacted]" ]
}

@test "redact_secrets suppresses the dump when the Turnstile secret is misread" {
  for line in \
    'export TEMPRO_TURNSTILE__SECRET_KEY=turnstile-value' \
    'TEMPRO_TURNSTILE__SECRET_KEY=turnstile-value # new' \
    'TEMPRO_TURNSTILE__SECRET_KEY: turnstile-value' \
    $'TEMPRO_TURNSTILE__SECRET_KEY=turnstile-value\nTEMPRO_TURNSTILE__SECRET_KEY='; do
    sed -i '/TURNSTILE/d' "$TEMPRO_ENV_FILE"
    printf '%s\n' "$line" >> "$TEMPRO_ENV_FILE"
    run redact_secrets <<< "x turnstile-value"
    [[ "$output" != *"turnstile-value"* ]]
    [[ "$output" == *"suppressed"* ]]
  done
}

@test "redact_secrets suppresses the dump when a byte order mark hides a secret on the first line" {
  cp "$TEMPRO_ENV_FILE" "$BATS_TEST_TMPDIR/plain.env"
  for line in \
    'TEMPRO_TURNSTILE__SECRET_KEY=hidden-value' \
    'export TEMPRO_TURNSTILE__SECRET_KEY=hidden-value' \
    'POSTGRES_PASSWORD=hidden-value'; do
    { printf '\xEF\xBB\xBF%s\n' "$line"; cat "$BATS_TEST_TMPDIR/plain.env"; } > "$TEMPRO_ENV_FILE"
    run redact_secrets <<< "x hidden-value"
    [[ "$output" != *"hidden-value"* ]]
    [[ "$output" == *"suppressed"* ]]
  done
}

@test "redact_secrets still redacts when a byte order mark precedes something else" {
  printf '\xEF\xBB\xBF# settings\n' | cat - "$TEMPRO_ENV_FILE" > "$BATS_TEST_TMPDIR/bom.env"
  mv "$BATS_TEST_TMPDIR/bom.env" "$TEMPRO_ENV_FILE"
  run redact_secrets <<< "x owner-secret-value"
  [ "$output" = "    x [redacted]" ]
}

@test "redact_secrets suppresses the dump when the Turnstile secret is in the environment" {
  export TEMPRO_TURNSTILE__SECRET_KEY=turnstile-value
  run redact_secrets <<< "x turnstile-value"
  [[ "$output" != *"turnstile-value"* ]]
  [[ "$output" == *"suppressed"* ]]
}
