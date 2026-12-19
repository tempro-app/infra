#!/usr/bin/env bats
# End of the soak period: finalize.sh stops (never removes) the previous slot.

load test_helper

setup() {
  setup_env
}

@test "stops the previous slot without removing it" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"

  run bash "$BIN_DIR/finalize.sh"
  [ "$status" -eq 0 ]
  assert_called "stop app [slot=blue"
  refute_called " down"
  refute_called " rm"
  # The previous slot stays recorded: rollback.sh can still start it.
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "blue" ]
  grep -q "finalize	green	$(image_ref 2)	blue	$(image_ref 1)	ok" "$TEMPRO_STATE_DIR/history.log"
}

@test "is a no-op without a previous slot" {
  seed_active blue "$(image_ref 1)"

  run bash "$BIN_DIR/finalize.sh"
  [ "$status" -eq 0 ]
  refute_called "stop"
}

@test "keeps the previous slot running when the active one is unhealthy" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
  export STUB_UNREADY_SLOTS="green"

  run bash "$BIN_DIR/finalize.sh"
  [ "$status" -eq 5 ]
  refute_called "stop"
}

@test "refuses without stopping anything while an unresolvable switch is pending" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
  seed_interrupted deploy blue "$(image_ref 3)" green "$(image_ref 2)" maintenance

  run bash "$BIN_DIR/finalize.sh"
  [ "$status" -eq 21 ]
  refute_called "stop"
  [ -s "$TEMPRO_STATE_DIR/pending" ]
}

@test "never stops the recorded previous slot while Caddy serves it" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
  seed_loaded blue

  run bash "$BIN_DIR/finalize.sh"
  [ "$status" -eq 21 ]
  refute_called "stop"
}
