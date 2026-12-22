#!/usr/bin/env bats
# Blue-green deploy: deploy.sh <image@sha256:digest>

load test_helper

setup() {
  setup_env
}

@test "refuses to run without an image" {
  run bash "$BIN_DIR/deploy.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage"* ]]
}

@test "refuses a tag instead of a digest and touches nothing" {
  run bash "$BIN_DIR/deploy.sh" "ghcr.io/tempro-app/tempro:edge"
  [ "$status" -eq 2 ]
  [[ "$output" == *"digest"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "first deploy goes to blue without a backup and records the state" {
  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 0 ]

  assert_called "docker pull $(image_ref 1)"
  refute_called "pg_dump"
  assert_called "run --rm migrate [slot=blue image=$(image_ref 1)]"
  assert_called "up -d --force-recreate --no-deps app [slot=blue image=$(image_ref 1)]"
  assert_called "caddy reload"

  [[ "$(upstream)" == *"reverse_proxy tempro-blue:8080"* ]]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ "$(cat "$TEMPRO_STATE_DIR/images/blue")" = "$(image_ref 1)" ]
  [ ! -e "$TEMPRO_STATE_DIR/previous" ]
  grep -q "deploy	blue	$(image_ref 1)	none	-	ok" "$TEMPRO_STATE_DIR/history.log"
}

@test "next deploy goes to the other slot after a pre-deploy dump" {
  seed_active blue "$(image_ref 1)"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 0 ]

  assert_called "exec tempro-postgres pg_dump"
  ls "$TEMPRO_BACKUP_DIR"/tempro-*-pre-deploy.dump
  assert_called "run --rm migrate [slot=green image=$(image_ref 2)]"
  [[ "$(upstream)" == *"reverse_proxy tempro-green:8080"* ]]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "blue" ]
  [ "$(cat "$TEMPRO_STATE_DIR/images/green")" = "$(image_ref 2)" ]
  [ "$(cat "$TEMPRO_STATE_DIR/images/blue")" = "$(image_ref 1)" ]
  # The previous slot keeps running until finalize.sh, for a fast rollback.
  refute_called "stop [slot=blue"
}

@test "migrations run before the new slot starts" {
  seed_active blue "$(image_ref 1)"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 0 ]
  migrate_line="$(grep -n 'migrate' "$STUB_LOG" | head -n1 | cut -d: -f1)"
  up_line="$(grep -n ' up -d' "$STUB_LOG" | head -n1 | cut -d: -f1)"
  [ "$migrate_line" -lt "$up_line" ]
}

@test "a failed migration aborts with traffic untouched" {
  seed_active blue "$(image_ref 1)"
  export STUB_MIGRATE_RC=1

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 10 ]
  [[ "$output" == *"traffic untouched"* ]]
  refute_called " up -d"
  refute_called "caddy reload"
  [[ "$(upstream)" == *"tempro-blue:8080"* ]]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
}

@test "a failed pre-deploy dump aborts before migrating" {
  seed_active blue "$(image_ref 1)"
  export STUB_PGDUMP_RC=1

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 10 ]
  refute_called "migrate"
  [ -z "$(ls "$TEMPRO_BACKUP_DIR")" ]
}

@test "a failed pull aborts before anything else" {
  export STUB_PULL_RC=1

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 10 ]
  refute_called "migrate"
  refute_called "caddy reload"
}

@test "a slot that never gets ready is stopped and traffic stays put" {
  seed_active blue "$(image_ref 1)"
  export STUB_UNREADY_SLOTS="green"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 10 ]
  refute_called "caddy reload"
  assert_called "stop app [slot=green"
  [[ "$(upstream)" == *"tempro-blue:8080"* ]]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
}

@test "a rejected Caddy reload restores the upstream file" {
  seed_active blue "$(image_ref 1)"
  export STUB_RELOAD_RC=1

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 10 ]
  [[ "$(upstream)" == *"tempro-blue:8080"* ]]
  assert_called "stop app [slot=green"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ ! -e "$TEMPRO_STATE_DIR/pending" ]
}

@test "a failed check after the switch rolls traffic back automatically" {
  seed_active blue "$(image_ref 1)"
  export STUB_CURL_FAIL_SLOT=green

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 20 ]
  [[ "$output" == *"rolled back"* ]]
  [[ "$(upstream)" == *"reverse_proxy tempro-blue:8080"* ]]
  assert_called "stop app [slot=green"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ ! -e "$TEMPRO_STATE_DIR/previous" ]
  grep -q "deploy	green	$(image_ref 2)	blue	$(image_ref 1)	rolled-back" "$TEMPRO_STATE_DIR/history.log"
}

@test "a failed check after the first switch returns to the maintenance page" {
  export STUB_CURL_RC=22

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 20 ]
  [[ "$(upstream)" == *"respond"*"503"* ]]
  [ ! -e "$TEMPRO_STATE_DIR/active" ]
}

@test "a failed rollback after the switch is reported as critical" {
  seed_active blue "$(image_ref 1)"
  export STUB_CURL_RC=22

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 21 ]
  [[ "$output" == *"manual action required"* ]]
  grep -q "rollback-failed" "$TEMPRO_STATE_DIR/history.log"
}

@test "post-switch verification goes through Caddy with TLS on the real domain" {
  seed_active blue "$(image_ref 1)"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 0 ]
  assert_called "--resolve tempro.example.test:443:127.0.0.1 https://tempro.example.test/readyz"
}

@test "old dumps beyond the retention are pruned" {
  seed_active blue "$(image_ref 1)"
  export TEMPRO_BACKUP_KEEP=2
  for stamp in 20260101T000000Z 20260102T000000Z 20260103T000000Z; do
    echo old > "$TEMPRO_BACKUP_DIR/tempro-$stamp-pre-deploy.dump"
  done

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 0 ]
  [ "$(ls "$TEMPRO_BACKUP_DIR" | wc -l)" -eq 2 ]
  [ ! -e "$TEMPRO_BACKUP_DIR/tempro-20260101T000000Z-pre-deploy.dump" ]
  [ ! -e "$TEMPRO_BACKUP_DIR/tempro-20260102T000000Z-pre-deploy.dump" ]
}

@test "a concurrent deploy is refused while the lock is held" {
  mkdir -p "$TEMPRO_STATE_DIR"
  exec 8> "$TEMPRO_STATE_DIR/deploy.lock"
  flock -n 8

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 3 ]
  [ ! -s "$STUB_LOG" ]
  exec 8>&-
}

@test "secrets from the env file never reach the output" {
  seed_active blue "$(image_ref 1)"
  export STUB_CURL_RC=22

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [[ "$output" != *"owner-secret-value"* ]]
  [[ "$output" != *"server-secret-value"* ]]
}

@test "every log line is timestamped" {
  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 0 ]
  while IFS= read -r line; do
    [[ "$line" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\  ]]
  done <<< "$output"
}

# ---- Interrupted switches (crash, kill, dropped SSH session) -----------------

@test "crash after the switch: the next deploy routes back, then never targets the live slot" {
  seed_active blue "$(image_ref 1)"
  # deploy of image 2 to green was killed after Caddy switched to green.
  seed_interrupted deploy green "$(image_ref 2)" blue "$(image_ref 1)" green

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 3)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"interrupted"* ]]
  grep -q "deploy	green	$(image_ref 2)	blue	$(image_ref 1)	interrupted-rolled-back" "$TEMPRO_STATE_DIR/history.log"
  # Traffic went back to blue before anything else, so green was the target.
  refute_called "[slot=blue image=$(image_ref 3)]"
  assert_called "up -d --force-recreate --no-deps app [slot=green image=$(image_ref 3)]"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "blue" ]
  [ ! -e "$TEMPRO_STATE_DIR/pending" ]
}

@test "crash after the commit point: the next deploy completes the commit" {
  seed_active blue "$(image_ref 1)"
  seed_interrupted deploy green "$(image_ref 2)" blue "$(image_ref 1)" green
  printf 'green\n' > "$TEMPRO_STATE_DIR/active"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 3)"
  [ "$status" -eq 0 ]
  grep -q "deploy	green	$(image_ref 2)	blue	$(image_ref 1)	ok-reconciled" "$TEMPRO_STATE_DIR/history.log"
  refute_called "[slot=green image=$(image_ref 3)]"
  assert_called "up -d --force-recreate --no-deps app [slot=blue image=$(image_ref 3)]"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "green" ]
}

@test "crash between writing the upstream and the reload: the file follows Caddy" {
  seed_active blue "$(image_ref 1)"
  seed_interrupted deploy green "$(image_ref 2)" blue "$(image_ref 1)" green
  seed_loaded blue

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 3)"
  [ "$status" -eq 0 ]
  refute_called "[slot=blue image=$(image_ref 3)]"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
}

@test "Caddy routing to a slot the state does not know refuses to deploy" {
  seed_active blue "$(image_ref 1)"
  seed_loaded green

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 21 ]
  [[ "$output" == *"manual action required"* ]]
  refute_called " up -d"
  refute_called "caddy reload"
}

@test "SIGTERM after the switch routes traffic back before exiting" {
  seed_active blue "$(image_ref 1)"
  export STUB_CURL_KILL_SLOT=green

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 20 ]
  [[ "$output" == *"interrupted"* ]]
  [[ "$(upstream)" == *"reverse_proxy tempro-blue:8080"* ]]
  [[ "$(cat "$STUB_CADDY_LOADED")" == *"reverse_proxy tempro-blue:8080"* ]]
  assert_called "stop app [slot=green"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ ! -e "$TEMPRO_STATE_DIR/pending" ]
  grep -q "interrupted-rolled-back" "$TEMPRO_STATE_DIR/history.log"
}

@test "SIGTERM after the first switch returns to the maintenance page" {
  export STUB_CURL_KILL_SLOT=blue

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 20 ]
  [[ "$(upstream)" == *"respond"*"503"* ]]
  [ ! -e "$TEMPRO_STATE_DIR/active" ]
  [ ! -e "$TEMPRO_STATE_DIR/pending" ]
}

# ---- Host preconditions ------------------------------------------------------

@test "refuses to run when /data is not mounted" {
  export STUB_NOT_MOUNTED=1

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not mounted"* ]]
  [ ! -s "$STUB_LOG" ]
  [ ! -e "$TEMPRO_STATE_DIR" ]
}

@test "refuses a drain delay plus timeout that does not fit the stop grace period" {
  echo "TEMPRO_SHUTDOWN__TIMEOUT_SECS=60" >> "$TEMPRO_ENV_FILE"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 2 ]
  [[ "$output" == *"TEMPRO_STOP_GRACE_SECS"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "accepts a longer timeout with a matching stop grace period" {
  printf 'TEMPRO_SHUTDOWN__TIMEOUT_SECS=60\nTEMPRO_STOP_GRACE_SECS=90\n' >> "$TEMPRO_ENV_FILE"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 0 ]
}

# ---- Pre-deploy dump ---------------------------------------------------------

@test "the pre-deploy dump is private to the deploy user" {
  seed_active blue "$(image_ref 1)"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 0 ]
  dump="$(ls "$TEMPRO_BACKUP_DIR"/tempro-*-pre-deploy.dump)"
  [ "$(stat -c %a "$dump")" = "600" ]
}

@test "too little free space for the dump aborts before migrating" {
  seed_active blue "$(image_ref 1)"
  export TEMPRO_BACKUP_MIN_FREE_MB=999999999

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 10 ]
  [[ "$output" == *"free space"* ]]
  refute_called "pg_dump"
  refute_called "migrate"
  [ -z "$(ls "$TEMPRO_BACKUP_DIR")" ]
}

@test "retention orders both kinds of dump by date and ignores other files" {
  seed_active blue "$(image_ref 1)"
  export TEMPRO_BACKUP_KEEP=3
  for name in 20260101T000000Z-pre-revert 20260102T000000Z-pre-deploy \
    20260103T000000Z-pre-revert 20260104T000000Z-pre-deploy; do
    echo old > "$TEMPRO_BACKUP_DIR/tempro-$name.dump"
  done
  echo mine > "$TEMPRO_BACKUP_DIR/tempro-20250101-pre-deploy.dump"
  echo mine > "$TEMPRO_BACKUP_DIR/tempro-20250101T000000Z-pre-other.dump"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 0 ]
  [ ! -e "$TEMPRO_BACKUP_DIR/tempro-20260101T000000Z-pre-revert.dump" ]
  [ ! -e "$TEMPRO_BACKUP_DIR/tempro-20260102T000000Z-pre-deploy.dump" ]
  [ -e "$TEMPRO_BACKUP_DIR/tempro-20260103T000000Z-pre-revert.dump" ]
  [ -e "$TEMPRO_BACKUP_DIR/tempro-20260104T000000Z-pre-deploy.dump" ]
  [ -e "$TEMPRO_BACKUP_DIR/tempro-20250101-pre-deploy.dump" ]
  [ -e "$TEMPRO_BACKUP_DIR/tempro-20250101T000000Z-pre-other.dump" ]
  [ "$(ls "$TEMPRO_BACKUP_DIR" | wc -l)" -eq 5 ]
}

@test "the dump just taken survives KEEP=1 and dumps with a later date" {
  seed_active blue "$(image_ref 1)"
  export TEMPRO_BACKUP_KEEP=1
  echo old > "$TEMPRO_BACKUP_DIR/tempro-20260101T000000Z-pre-revert.dump"
  echo skewed > "$TEMPRO_BACKUP_DIR/tempro-29990101T000000Z-pre-revert.dump"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEMPRO_BACKUP_DIR"/*)" = "PGDMP-stub" ]
}

@test "a new slot trusts the network it shares with Caddy, and nothing else" {
  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 0 ]
  assert_called "network inspect"
  grep -qx "trusted proxies: 172.30.0.0/16" "$STUB_LOG"
}

@test "every subnet of the network is trusted, IPv6 included" {
  export STUB_SUBNETS="172.30.0.0/16,fd00:1::/64,"
  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 0 ]
  grep -qx "trusted proxies: 172.30.0.0/16,fd00:1::/64" "$STUB_LOG"
}

@test "TEMPRO_TRUSTED_PROXIES in the env file replaces the detected network" {
  echo 'TEMPRO_TRUSTED_PROXIES=10.1.2.3' >> "$TEMPRO_ENV_FILE"
  run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
  [ "$status" -eq 0 ]
  grep -qx "trusted proxies: 10.1.2.3" "$STUB_LOG"
}

@test "a blank TEMPRO_TRUSTED_PROXIES is the same as none" {
  cp "$TEMPRO_ENV_FILE" "$BATS_TEST_TMPDIR/plain.env"
  for blank in '' ' ' $'\t ' '"  "' $'\r'; do
    : > "$STUB_LOG"
    { cat "$BATS_TEST_TMPDIR/plain.env"; printf 'TEMPRO_TRUSTED_PROXIES=%s\n' "$blank"; } > "$TEMPRO_ENV_FILE"
    run bash "$BIN_DIR/deploy.sh" "$(image_ref 1)"
    [ "$status" -eq 0 ]
    grep -qx "trusted proxies: 172.30.0.0/16" "$STUB_LOG"
  done
}

# Without it every visitor would share the rate limit of Caddy.
@test "an unknown network aborts the deploy with traffic untouched" {
  seed_active blue "$(image_ref 1)"
  for broken in "STUB_NETWORK_RC=1" "STUB_SUBNETS=" "STUB_SUBNETS=<no value>,"; do
    : > "$STUB_LOG"
    run env "$broken" bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
    [ "$status" -eq 10 ]
    [[ "$output" == *"traffic untouched"* ]]
    refute_called " up -d"
    refute_called "caddy reload"
  done
}
