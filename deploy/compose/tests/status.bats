#!/usr/bin/env bats
# Read-only status report: status.sh

load test_helper

setup() {
  setup_env
}

@test "reports the active and previous slots with their images" {
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"

  run bash "$BIN_DIR/status.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"active: green $(image_ref 2)"* ]]
  [[ "$output" == *"previous: blue $(image_ref 1)"* ]]
}

@test "reports a host without deployments" {
  run bash "$BIN_DIR/status.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"active: none"* ]]
}

@test "exits non-zero when the active slot is not ready" {
  seed_active green "$(image_ref 2)"
  export STUB_UNREADY_SLOTS="green"

  run bash "$BIN_DIR/status.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"green"*"not ready"* ]]
}
