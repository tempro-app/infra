#!/usr/bin/env bats
# Manual or automatic rollback to the previous slot: rollback.sh

load test_helper

setup() {
  setup_env
}

@test "nothing to roll back without a previous slot" {
  seed_active blue "$(image_ref 1)"

  run bash "$BIN_DIR/rollback.sh"
  [ "$status" -eq 4 ]
  refute_called "caddy reload"
}

@test "switches back to the previous slot with its recorded image" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"

  run bash "$BIN_DIR/rollback.sh"
  [ "$status" -eq 0 ]
  assert_called "up -d --no-deps app [slot=blue image=$(image_ref 1)]"
  [[ "$(upstream)" == *"reverse_proxy tempro-blue:8080"* ]]
  assert_called "stop app [slot=green"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "green" ]
  grep -q "rollback	blue	$(image_ref 1)	green	$(image_ref 2)	ok" "$TEMPRO_STATE_DIR/history.log"
}

@test "warns that the database schema is not rolled back" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"

  run bash "$BIN_DIR/rollback.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"schema is NOT rolled back"* ]]
}

@test "never runs migrations" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"

  run bash "$BIN_DIR/rollback.sh"
  refute_called "migrate"
}

@test "keeps the current slot when the previous one is not ready" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
  export STUB_UNREADY_SLOTS="blue"

  run bash "$BIN_DIR/rollback.sh"
  [ "$status" -eq 30 ]
  refute_called "caddy reload"
  [[ "$(upstream)" == *"tempro-green:8080"* ]]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
}

@test "restores the current slot when verification after the switch fails" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
  export STUB_CURL_FAIL_SLOT=blue

  run bash "$BIN_DIR/rollback.sh"
  [ "$status" -eq 30 ]
  [[ "$(upstream)" == *"reverse_proxy tempro-green:8080"* ]]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
  refute_called "stop app [slot=green"
}

@test "an interrupted deploy is undone before rolling back" {
  seed_active blue "$(image_ref 1)"
  seed_interrupted deploy green "$(image_ref 2)" blue "$(image_ref 1)" green

  run bash "$BIN_DIR/rollback.sh"
  # Undoing the interrupted deploy leaves blue with nothing older to go to.
  [ "$status" -eq 4 ]
  [[ "$(upstream)" == *"reverse_proxy tempro-blue:8080"* ]]
  assert_called "stop app [slot=green"
  [ ! -e "$TEMPRO_STATE_DIR/pending" ]
}

@test "an interrupted rollback is undone by the next run, which then retries it" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
  seed_interrupted rollback blue "$(image_ref 1)" green "$(image_ref 2)" blue

  run bash "$BIN_DIR/rollback.sh"
  [ "$status" -eq 0 ]
  grep -q "rollback	blue	$(image_ref 1)	green	$(image_ref 2)	interrupted-rolled-back" "$TEMPRO_STATE_DIR/history.log"
  [[ "$(upstream)" == *"reverse_proxy tempro-blue:8080"* ]]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "green" ]
}

@test "refuses to run when /data is not mounted" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
  export STUB_NOT_MOUNTED=1

  run bash "$BIN_DIR/rollback.sh"
  [ "$status" -eq 2 ]
  refute_called "caddy reload"
}

@test "a slot started by a rollback trusts the network it shares with Caddy" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
  run bash "$BIN_DIR/rollback.sh"
  [ "$status" -eq 0 ]
  grep -qx "trusted proxies: 172.30.0.0/16" "$STUB_LOG"
}

@test "a rollback that cannot find out the network leaves traffic where it is" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
  export STUB_NETWORK_RC=1
  run bash "$BIN_DIR/rollback.sh"
  [ "$status" -eq 30 ]
  refute_called " up -d"
  refute_called "caddy reload"
}
