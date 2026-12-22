#!/usr/bin/env bats
# Opt-in revert of the newer migrations: rollback.sh --revert-schema

load test_helper

setup() {
  setup_env
  # green (image 2, schema 5) serves; blue (image 1, schema 3) is previous.
  seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
  export STUB_SCHEMA_1=3 STUB_SCHEMA_2=5 STUB_DB_VERSION=5
}

rollback() {
  run bash "$BIN_DIR/rollback.sh" "$@"
}

# Line number of the first call containing $1.
call_line() {
  grep -nF -- "$1" "$STUB_LOG" | head -n1 | cut -d: -f1
}

assert_order() {
  local last=0 line pattern
  for pattern in "$@"; do
    line="$(call_line "$pattern")"
    [ -n "$line" ] && [ "$line" -gt "$last" ] || {
      echo "out of order or missing: $pattern (line ${line:-none}, after $last)" >&2
      cat "$STUB_LOG" >&2
      return 1
    }
    last="$line"
  done
}

dumps() {
  find "$TEMPRO_BACKUP_DIR" -name 'tempro-*-pre-revert.dump' | wc -l
}

history_has() {
  grep -q "$1" "$TEMPRO_STATE_DIR/history.log"
}

# Refused by the preflight: nothing started, switched, dumped or reverted.
assert_refused_untouched() {
  [ "$status" -eq 30 ]
  [[ "$output" == *"without --revert-schema"* ]]
  refute_called " up -d"
  refute_called "caddy reload"
  refute_called "pg_dump"
  refute_called "--down-to"
  refute_called " stop "
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "blue" ]
  [ ! -e "$TEMPRO_STATE_DIR/schema-revert" ]
}

# Traffic moved to blue, healthy, but the schema was not (fully) reverted.
assert_switched_but_not_reverted() {
  [ "$status" -eq 31 ]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [[ "$(upstream)" == *"reverse_proxy tempro-blue:8080"* ]]
  [ ! -e "$TEMPRO_STATE_DIR/pending" ]
  [ -s "$TEMPRO_STATE_DIR/schema-revert" ]
  [[ "$output" == *"slot blue serves traffic"* ]]
  [[ "$output" == *"/bin/rollback.sh --revert-schema"* ]]
}

# ---- Default ------------------------------------------------------------------

@test "a rollback without the flag never looks at or touches the schema" {
  rollback
  [ "$status" -eq 0 ]
  refute_called "schema-version"
  refute_called "--down-to"
  refute_called "migrate"
  refute_called "pg_dump"
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "green" ]
  [ ! -e "$TEMPRO_STATE_DIR/schema-revert" ]
  [[ "$(cat "$TEMPRO_STATE_DIR/history.log")" != *"revert-schema"* ]]
}

@test "any other argument is a usage error that touches nothing" {
  for args in "--revert" "--revert-schema --force" "blue" "--revert-schema --revert-schema"; do
    # shellcheck disable=SC2086 # split on purpose
    rollback $args
    [ "$status" -eq 2 ]
    [[ "$output" == *"usage: rollback.sh [--revert-schema]"* ]]
  done
  rollback ""
  [ "$status" -eq 2 ]
  [ ! -s "$STUB_LOG" ]
}

# ---- Happy path ---------------------------------------------------------------

@test "reverts with the newer image, down to the version of the older one" {
  rollback --revert-schema
  [ "$status" -eq 0 ]
  assert_called "migrate schema-version [slot=blue image=$(image_ref 1)]"
  assert_called "migrate schema-version [slot=green image=$(image_ref 2)]"
  assert_called "migrate migrate --down-to 3 [slot=green image=$(image_ref 2)]"
  [ "$(grep -c -- '--down-to' "$STUB_LOG")" -eq 1 ]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ ! -e "$TEMPRO_STATE_DIR/schema-revert" ]
  [ "$(dumps)" -eq 1 ]
  [[ "$output" == *"schema-revert=done"* ]]
  [[ "$output" != *"schema is NOT rolled back"* ]]
}

@test "order: preflight, start, switch, stop, dump, revert" {
  rollback --revert-schema
  [ "$status" -eq 0 ]
  assert_order "schema-version [slot=blue" "schema-version [slot=green" " psql " \
    "up -d --no-deps app [slot=blue" "caddy reload" "https://tempro.example.test/readyz" \
    "stop app [slot=green" "ps -q --filter name=^tempro-green$" "pg_dump" "--down-to 3"
}

@test "the previous slot is already forgotten when the first down runs" {
  rollback --revert-schema
  [ "$status" -eq 0 ]
  assert_called "at revert: previous=none"
  [ ! -e "$TEMPRO_STATE_DIR/previous" ]
}

@test "history records the switch and the revert in the usual columns" {
  rollback --revert-schema
  history_has "	rollback	blue	$(image_ref 1)	green	$(image_ref 2)	ok$"
  history_has "	revert-schema	blue	$(image_ref 1)	green	$(image_ref 2)	ok$"
  [ "$(awk -F'\t' 'NF != 7' "$TEMPRO_STATE_DIR/history.log" | wc -l)" -eq 0 ]
}

@test "the dump before the revert is private and shares the retention" {
  export TEMPRO_BACKUP_KEEP=2
  for stamp in 20260101T000000Z 20260102T000000Z; do
    echo old > "$TEMPRO_BACKUP_DIR/tempro-$stamp-pre-deploy.dump"
  done

  rollback --revert-schema
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$TEMPRO_BACKUP_DIR"/tempro-*-pre-revert.dump)" = "600" ]
  [ ! -e "$TEMPRO_BACKUP_DIR/tempro-20260101T000000Z-pre-deploy.dump" ]
  [ -e "$TEMPRO_BACKUP_DIR/tempro-20260102T000000Z-pre-deploy.dump" ]
}

@test "equal schema versions: a normal rollback, and it says so" {
  export STUB_SCHEMA_1=5

  rollback --revert-schema
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to revert"* ]]
  [[ "$output" == *"schema-revert=not-needed"* ]]
  refute_called "--down-to"
  refute_called "pg_dump"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "green" ]
}

@test "a failed switch reverts nothing" {
  export STUB_CURL_FAIL_SLOT=blue

  rollback --revert-schema
  [ "$status" -eq 30 ]
  refute_called "--down-to"
  refute_called "pg_dump"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "blue" ]
}

# ---- Preflight ----------------------------------------------------------------

@test "a previous image without schema-version is refused" {
  unset STUB_SCHEMA_1
  rollback --revert-schema
  assert_refused_untouched
}

@test "an active image without schema-version is refused" {
  unset STUB_SCHEMA_2
  rollback --revert-schema
  assert_refused_untouched
}

@test "anything but one plain positive integer is refused" {
  for value in "" "0" "-1" "03" "3 4" "3x" "v3" $'3\n4' $'3\r' "99999999999999999999" 'a[$(id)]'; do
    export STUB_SCHEMA_1="$value"
    rollback --revert-schema
    assert_refused_untouched
  done
}

@test "a previous version newer than the active one is refused" {
  export STUB_SCHEMA_1=6
  rollback --revert-schema
  assert_refused_untouched
  [[ "$output" == *"6"*"5"* ]]
}

@test "a database ahead of the active image is refused, equal images included" {
  # A later deploy migrated to 6 and failed: the active image has no down for it.
  export STUB_DB_VERSION=6
  for previous_version in 3 5; do
    export STUB_SCHEMA_1="$previous_version"
    rollback --revert-schema
    assert_refused_untouched
    [[ "$output" == *"database is at schema version 6"* ]]
    [[ "$output" != *"not-needed"* ]]
  done
}

@test "a database with a failed migration is refused" {
  export STUB_DB_VERSION=failed
  rollback --revert-schema
  assert_refused_untouched
  [[ "$output" == *"failed migration"* ]]
}

@test "an unreadable database version is refused" {
  export STUB_PSQL_RC=1
  rollback --revert-schema
  assert_refused_untouched
  export STUB_PSQL_RC=0
  for value in "" "0" "5x" $'5\n6'; do
    export STUB_DB_VERSION="$value"
    rollback --revert-schema
    assert_refused_untouched
  done
}

@test "a database already at or below the target: a normal rollback" {
  for version in 3 2; do
    seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
    seed_loaded green
    export STUB_DB_VERSION="$version"
    rollback --revert-schema
    [ "$status" -eq 0 ]
    [[ "$output" == *"schema-revert=not-needed"* ]]
    refute_called "--down-to"
    refute_called "pg_dump"
    [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  done
}

@test "a resumed revert never prunes the first, complete dump" {
  export TEMPRO_BACKUP_KEEP=1 STUB_REVERT_RC=1
  rollback --revert-schema
  first="$(cut -f6 "$TEMPRO_STATE_DIR/schema-revert")"
  mv "$first" "$TEMPRO_BACKUP_DIR/tempro-20260101T000000Z-pre-revert.dump"
  first="$TEMPRO_BACKUP_DIR/tempro-20260101T000000Z-pre-revert.dump"
  sed -i "s|[^\t]*$|$first|" "$TEMPRO_STATE_DIR/schema-revert"

  rollback --revert-schema
  [ "$status" -eq 31 ]
  [ -e "$first" ]
  [[ "$output" == *"$first"* ]]
}

@test "too little space for the dump is refused before the switch" {
  export TEMPRO_BACKUP_MIN_FREE_MB=999999999
  rollback --revert-schema
  assert_refused_untouched
  [[ "$output" == *"free space"* ]]
}

# ---- Failures after the switch --------------------------------------------------

@test "no downs when stopping the newer slot fails" {
  export STUB_STOP_RC=1

  rollback --revert-schema
  assert_switched_but_not_reverted
  refute_called "--down-to"
  refute_called "pg_dump"
  [[ "$output" == *"schema was not touched"* ]]
  history_has "	revert-schema	blue	.*	failed$"
}

@test "no downs when the newer slot still runs after the stop" {
  export STUB_STOP_IGNORED=1

  rollback --revert-schema
  assert_switched_but_not_reverted
  refute_called "--down-to"
}

@test "no downs when the dump fails" {
  export STUB_PGDUMP_RC=1

  rollback --revert-schema
  assert_switched_but_not_reverted
  refute_called "--down-to"
  [[ "$output" == *"schema was not touched"* ]]
  [ -z "$(ls "$TEMPRO_BACKUP_DIR")" ]
  # The schema still fits the newer image, so going back to it stays possible.
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "green" ]
  unset STUB_PGDUMP_RC
  rollback
  [ "$status" -eq 0 ]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
  [ ! -e "$TEMPRO_STATE_DIR/schema-revert" ]
}

@test "a failed revert keeps traffic on the older slot and says how to go on" {
  export STUB_REVERT_RC=1

  rollback --revert-schema
  assert_switched_but_not_reverted
  [[ "$output" == *"$TEMPRO_BACKUP_DIR/tempro-"*"-pre-revert.dump"* ]]
  [[ "$output" == *"partly reverted"* ]]
  [[ "$output" != *"schema-revert=done"* ]]
  [ ! -e "$TEMPRO_STATE_DIR/previous" ]
  history_has "	revert-schema	blue	$(image_ref 1)	green	$(image_ref 2)	failed$"
}

@test "running it again resumes a failed revert without another switch" {
  export STUB_REVERT_RC=1
  rollback --revert-schema
  [ "$status" -eq 31 ]
  unset STUB_REVERT_RC
  : > "$STUB_LOG"

  rollback --revert-schema
  [ "$status" -eq 0 ]
  assert_order "stop app [slot=green" "pg_dump" "--down-to 3 [slot=green image=$(image_ref 2)]"
  refute_called "caddy reload"
  refute_called " up -d"
  [[ "$output" == *"schema-revert=done"* ]]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ ! -e "$TEMPRO_STATE_DIR/previous" ]
  [ ! -e "$TEMPRO_STATE_DIR/schema-revert" ]
}

@test "status.sh reports a revert that did not finish" {
  run bash "$BIN_DIR/status.sh"
  [ "$status" -eq 0 ]
  [[ "$output" != *"schema revert"* ]]
  export STUB_REVERT_RC=1
  rollback --revert-schema

  run bash "$BIN_DIR/status.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"previous: none"* ]]
  [[ "$output" == *"schema revert: NOT finished (to version 3)"* ]]
}

@test "secrets in the output of the revert are redacted" {
  export STUB_REVERT_RC=1 STUB_REVERT_TEXT="cannot connect with owner-secret-value or server-secret-value"

  rollback --revert-schema
  [ "$status" -eq 31 ]
  [[ "$output" == *"cannot connect with [redacted]"* ]]
  [[ "$output" != *"owner-secret-value"* ]]
  [[ "$output" != *"server-secret-value"* ]]
}

# ---- Afterwards -----------------------------------------------------------------

@test "a second rollback after a revert is refused, with or without the flag" {
  rollback --revert-schema
  [ "$status" -eq 0 ]
  : > "$STUB_LOG"

  for args in "" "--revert-schema"; do
    # shellcheck disable=SC2086 # split on purpose
    rollback $args
    [ "$status" -eq 4 ]
    [[ "$output" == *"deploy forward"* ]]
  done
  refute_called " up -d"
  refute_called "caddy reload"
}

@test "a second rollback after a failed revert is refused" {
  export STUB_REVERT_RC=1
  rollback --revert-schema
  : > "$STUB_LOG"

  rollback
  [ "$status" -eq 4 ]
  refute_called "caddy reload"
}

@test "finalize.sh has nothing to stop after a revert" {
  rollback --revert-schema
  : > "$STUB_LOG"

  run bash "$BIN_DIR/finalize.sh"
  [ "$status" -eq 0 ]
  refute_called " stop "
}

@test "a deploy after a revert migrates up and switches as usual" {
  rollback --revert-schema
  : > "$STUB_LOG"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 2)"
  [ "$status" -eq 0 ]
  assert_order "pg_dump" "run --rm migrate [slot=green image=$(image_ref 2)]" \
    "up -d --force-recreate --no-deps app [slot=green" "caddy reload"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "blue" ]
}

@test "a deploy after a failed revert drops it: it can never be resumed later" {
  export STUB_REVERT_RC=1
  rollback --revert-schema
  unset STUB_REVERT_RC
  : > "$STUB_LOG"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 3)"
  [ "$status" -eq 0 ]
  assert_order "rm -f tempro-schema-revert" "run --rm migrate [slot=green image=$(image_ref 3)]"
  [ ! -e "$TEMPRO_STATE_DIR/schema-revert" ]
}

@test "a deploy refuses to migrate while a revert container cannot be removed" {
  export STUB_REVERT_RC=1
  rollback --revert-schema
  export STUB_REVERT_STUCK=1
  : > "$STUB_LOG"

  run bash "$BIN_DIR/deploy.sh" "$(image_ref 3)"
  [ "$status" -eq 10 ]
  refute_called "migrate"
}

@test "a revert left over from another active image is never resumed" {
  export STUB_REVERT_RC=1
  rollback --revert-schema
  printf '%s\n' "$(image_ref 9)" > "$TEMPRO_STATE_DIR/images/blue"
  : > "$STUB_LOG"

  rollback --revert-schema
  [ "$status" -eq 4 ]
  refute_called "--down-to"
}

# ---- Interruptions ----------------------------------------------------------------

@test "a signal during the preflight leaves everything untouched" {
  export STUB_KILL_ON="TERM schema-version"
  rollback --revert-schema
  [ "$status" -eq 30 ]
  refute_called "caddy reload"
  refute_called "--down-to"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
}

@test "a signal after the switch and before the commit undoes the switch" {
  export STUB_CURL_KILL_SLOT=blue
  rollback --revert-schema
  [ "$status" -eq 30 ]
  refute_called "--down-to"
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "green" ]
  [ "$(cat "$TEMPRO_STATE_DIR/previous")" = "blue" ]
  [[ "$(upstream)" == *"reverse_proxy tempro-green:8080"* ]]
}

@test "a signal while the newer slot stops or is dumped: no downs, resumable" {
  for call in "stop app" "pg_dump"; do
    seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
    seed_loaded green
    rm -f "$TEMPRO_STATE_DIR/schema-revert"
    : > "$STUB_LOG"
    export STUB_KILL_ON="TERM $call"
    rollback --revert-schema
    assert_switched_but_not_reverted
    refute_called "--down-to"
    [[ "$output" == *"schema was not touched"* ]]
    [[ "$output" != *"before the switch"* ]]
    history_has "	revert-schema	blue	.*	interrupted$"

    unset STUB_KILL_ON
    rollback --revert-schema
    [ "$status" -eq 0 ]
    assert_called "--down-to 3 [slot=green image=$(image_ref 2)]"
  done
}

@test "a signal during the revert: exit 31, container removed, resumable" {
  for signal in INT TERM HUP; do
    seed_active green "$(image_ref 2)" blue "$(image_ref 1)"
    seed_loaded green
    : > "$STUB_LOG"
    export STUB_KILL_ON="$signal --down-to"
    rollback --revert-schema
    assert_switched_but_not_reverted
    [ ! -e "$TEMPRO_STATE_DIR/previous" ]
    [[ "$output" == *"partly reverted"* ]]
    # A dropped client can leave the container running on its own.
    [ "$(tail -n 2 "$STUB_LOG" | head -n 1)" = "docker rm -f tempro-schema-revert" ]

    unset STUB_KILL_ON
    rollback
    [ "$status" -eq 4 ]
    rollback --revert-schema
    [ "$status" -eq 0 ]
  done
}

@test "SIGKILL during the revert: no way back to the newer slot, resumable" {
  export STUB_KILL_ON="KILL --down-to"
  rollback --revert-schema
  [ "$status" -eq 137 ]
  [ "$(cat "$TEMPRO_STATE_DIR/active")" = "blue" ]
  [ ! -e "$TEMPRO_STATE_DIR/previous" ]
  unset STUB_KILL_ON

  rollback
  [ "$status" -eq 4 ]
  rollback --revert-schema
  [ "$status" -eq 0 ]
  assert_called "rm -f tempro-schema-revert"
  [ ! -e "$TEMPRO_STATE_DIR/schema-revert" ]
}

@test "SIGKILL right after the switch was committed: resumable" {
  export STUB_KILL_ON="KILL stop app"
  rollback --revert-schema
  [ "$status" -eq 137 ]
  refute_called "--down-to"
  # As if killed before the pending record was removed.
  printf 'rollback\tblue\t%s\tgreen\t%s\n' "$(image_ref 1)" "$(image_ref 2)" > "$TEMPRO_STATE_DIR/pending"
  unset STUB_KILL_ON

  rollback --revert-schema
  [ "$status" -eq 0 ]
  assert_called "--down-to 3 [slot=green image=$(image_ref 2)]"
  [ ! -e "$TEMPRO_STATE_DIR/previous" ]
}
