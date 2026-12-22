#!/usr/bin/env bash
# Puts traffic back on the previous slot with the image it ran before.
#
#   rollback.sh [--revert-schema]
#
# Starts the previous slot (instant if it is still running during the soak
# period, unless an older bundle created its container: compose then recreates
# it, once), waits for /readyz, switches Caddy, verifies through Caddy and stops
# the slot it rolled back from.
#
# By default the DATABASE SCHEMA IS NOT ROLLED BACK and no migration command
# runs. Migrations must be expand/contract (backwards compatible with the
# previous release) for this to be safe. The pre-deploy dump in /data/backups
# is the disaster-restore point (RUNBOOK).
#
# --revert-schema also reverts the migrations newer than the previous image.
# It LOSES THE DATA written to whatever they added. Before anything starts,
# both images must report their schema version (`tempro schema-version`), and
# the database must not be ahead of the active image, which has no downs for
# what a later, failed deploy migrated. The revert runs last: traffic is
# switched, the newer slot is confirmed stopped, the database is dumped, and
# only then does the newer image, the only one that has the downs, run
# `migrate --down-to <version of the previous image>`. The old code serves on
# the newer schema meanwhile, as in any rollback. Afterwards there is no way
# back to the newer slot: deploy forward.
# state/schema-revert records an unfinished revert; running this script with
# --revert-schema again resumes it, and the next deploy discards it.
# With the flag, and only then, a successful run prints one line on stdout:
# schema-revert=done or schema-revert=not-needed (the database is already at
# the version of the previous image, or below it).
#
# Exit codes: 0 ok, 2 usage error or /data not mounted, 3 locked, 4 nothing to
# roll back, 21 state and Caddy disagree, 30 rollback failed (traffic stays
# where it was, schema untouched), 31 rolled back but the schema revert did
# not finish. Interruptions are handled as in deploy.sh (`pending`, traps);
# after the commit point one ends an unfinished revert with 31.

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly USE_NORMAL="nothing was changed; a normal rollback (rollback.sh without --revert-schema) is still available"

# Schema version to go back to; empty when no revert was asked for or needed.
TARGET_VERSION=""

main() {
  local active previous active_image previous_image revert=""
  case "$#:${1-}" in
    0:) ;;
    1:--revert-schema) revert=yes ;;
    *) die "$EXIT_USAGE" "usage: rollback.sh [--revert-schema]" ;;
  esac

  domain > /dev/null
  acquire_lock
  [ -z "$revert" ] || AFTER_INTERRUPT=interrupted_revert
  trap_interrupts "$EXIT_MANUAL_ROLLBACK_FAILED" "$EXIT_MANUAL_ROLLBACK_FAILED"
  reconcile_state

  if [ -n "$revert" ] && read_schema_revert; then
    log "slot $REVERT_SLOT already serves traffic: resuming the unfinished schema revert"
    revert_schema
    return 0
  fi

  active="$(active_slot)"
  previous="$(previous_slot)"
  [ "$active" != none ] && [ -n "$previous" ] ||
    die "$EXIT_NOTHING_TO_ROLL_BACK" "no previous slot recorded: nothing to roll back (after a schema revert, deploy forward instead)"
  previous_image="$(slot_image "$previous")"
  active_image="$(slot_image "$active")"
  is_digest_ref "$previous_image" ||
    die "$EXIT_NOTHING_TO_ROLL_BACK" "no valid image recorded for slot $previous"

  [ -z "$revert" ] || preflight_revert "$active" "$active_image" "$previous" "$previous_image"
  if [ -n "$TARGET_VERSION" ]; then
    log "WARNING: the database schema will be reverted to version $TARGET_VERSION after the switch: data written to what the newer migrations added is LOST"
  else
    log "WARNING: the database schema is NOT rolled back (expand/contract migrations required)"
  fi
  log "rolling back from $active ($active_image) to $previous ($previous_image)"

  start_slot "$previous" "$previous_image" --no-deps ||
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "could not start slot $previous; traffic stays on $active"

  if ! wait_ready "$previous" || ! smoke_test "$previous"; then
    dump_slot_logs "$previous"
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "slot $previous is not healthy; traffic stays on $active"
  fi

  # Recorded before the switch, so that a run killed at any point after the
  # commit can be resumed. It means nothing until `previous` is active.
  if [ -n "$TARGET_VERSION" ]; then
    write_schema_revert "$previous" "$previous_image" "$active" "$active_image" "$TARGET_VERSION" - ||
      die "$EXIT_MANUAL_ROLLBACK_FAILED" "cannot record the schema revert; traffic stays on $active"
  else
    rm -f "$(schema_revert_file)"
  fi

  write_pending rollback "$previous" "$previous_image" "$active" "${active_image:--}" ||
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "cannot record the pending switch; traffic stays on $active"
  switch_upstream "$previous" || {
    clear_pending
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "caddy rejected the switch; traffic stays on $active"
  }

  if ! verify_via_caddy "$previous"; then
    log "verification after the rollback switch failed: routing back to $active"
    if switch_upstream "$active"; then
      clear_pending
    else
      log "WARN: routing back to $active failed as well: check status.sh (the next run retries)"
    fi
    record_history rollback "$previous" "$previous_image" "$active" "$active_image" failed
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "rollback to $previous failed after the switch"
  fi

  printf '%s\n' "$previous" | write_atomic "$TEMPRO_STATE_DIR/active"
  printf '%s\n' "$active" | write_atomic "$TEMPRO_STATE_DIR/previous"
  record_history rollback "$previous" "$previous_image" "$active" "$active_image" ok
  clear_pending

  if [ -n "$TARGET_VERSION" ]; then
    log "slot $previous serves $previous_image; reverting the schema next"
    read_schema_revert || die "$EXIT_SCHEMA_REVERT_FAILED" "slot $previous serves traffic, but $(schema_revert_file) cannot be read back: the schema was not touched"
    revert_schema
    return 0
  fi

  stop_slot "$active"
  log "rollback finished: slot $previous serves $previous_image"
  if [ -n "$revert" ]; then
    log "the schema was not changed: there was nothing to revert"
    echo "schema-revert=not-needed"
  else
    log "reminder: the database schema is NOT rolled back; see RUNBOOK 'Rollback' before deploying again"
  fi
}

# Prints the schema version of an image, from a one-shot container that opens
# no database. Its stdout is the result; its stderr goes to the log, redacted.
image_schema_version() {
  local slot="$1" image="$2" version
  version="$(
    {
      compose_app "$slot" "$image" run --rm -T migrate schema-version 2>&1 >&3 3>&- < /dev/null |
        redact_secrets >&2
    } 3>&1
  )" || {
    log "$image cannot report its schema version (images built before that command existed cannot)"
    return 1
  }
  is_schema_version "$version" || {
    log "$image reported an invalid schema version"
    return 1
  }
  printf '%s' "$version"
}

# Everything that can rule out a revert while nothing has changed yet. Sets
# TARGET_VERSION, or leaves it empty when there is nothing to revert.
preflight_revert() {
  local active="$1" active_image="$2" previous="$3" previous_image="$4" from to current
  is_digest_ref "$active_image" ||
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "no valid image recorded for slot $active, so its migrations cannot be reverted: $USE_NORMAL"
  to="$(image_schema_version "$previous" "$previous_image")" ||
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "unknown schema version of slot $previous: $USE_NORMAL"
  from="$(image_schema_version "$active" "$active_image")" ||
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "unknown schema version of slot $active: $USE_NORMAL"
  if ((to > from)); then
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "slot $previous has schema version $to, newer than $from of slot $active, which cannot revert to it: $USE_NORMAL"
  fi
  # The images say what each one knows; only the database says what is applied.
  current="$(database_schema_version)" ||
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "cannot read the schema version of the database: $USE_NORMAL"
  [ "$current" != failed ] ||
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "the database has a failed migration, or none recorded: $USE_NORMAL"
  is_schema_version "$current" ||
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "the database reported an invalid schema version: $USE_NORMAL"
  if ((current > from)); then
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "the database is at schema version $current (probably a later deploy that migrated it and failed), and slot $active only knows versions up to $from, so it cannot revert it: $USE_NORMAL"
  fi
  if ((current <= to)); then
    log "the database is at schema version $current and slot $previous has $to: nothing to revert, continuing as a normal rollback"
    return 0
  fi
  check_backup_space pre-revert ||
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "no room for the dump that a revert needs: $USE_NORMAL"
  log "schema version $current (slot $active) will be reverted to $to (slot $previous)"
  TARGET_VERSION="$to"
}

write_schema_revert() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$@" | write_atomic "$(schema_revert_file)"
}

# Reverts the schema as recorded in REVERT_* (read_schema_revert). Traffic is
# already on REVERT_SLOT and stays there whatever happens here.
revert_schema() {
  remove_revert_container || fail_revert failed "the container $REVERT_CONTAINER of an earlier run cannot be removed"

  # The newer code must not run, not even in the background, on a schema
  # without what it needs.
  stop_slot "$REVERT_FROM"
  slot_is_stopped "$REVERT_FROM" || fail_revert failed "slot $REVERT_FROM could not be confirmed stopped"

  # The dump is taken here, not before the switch: with the newer slot
  # stopped, nothing writes to what the downs are about to drop any more, so
  # the dump holds every row they lose. An earlier one would miss what the
  # newer slot wrote until it stopped. The price is that a failing dump is
  # found after the switch, which is a finished normal rollback; the common
  # cause, a full disk, is checked in the preflight.
  backup_database pre-revert || fail_revert failed "the dump before the revert failed"

  # From here on the newer image may not fit the schema. Forget it as a
  # rollback target and flush that, with the dump, to disk before the first
  # down commits, so that not even a power cut brings it back.
  # A resumed run keeps naming the first dump: it is the complete one.
  [ "$REVERT_DUMP" != - ] || REVERT_DUMP="$LAST_DUMP"
  if ! write_schema_revert "$REVERT_SLOT" "$REVERT_IMAGE" "$REVERT_FROM" "$REVERT_FROM_IMAGE" "$REVERT_VERSION" "$REVERT_DUMP" ||
    ! rm -f "$TEMPRO_STATE_DIR/previous" ||
    ! sync "$LAST_DUMP" "$TEMPRO_BACKUP_DIR" "$(schema_revert_file)" "$TEMPRO_STATE_DIR"; then
    fail_revert failed "the state could not be saved before the revert"
  fi

  log "reverting the schema to version $REVERT_VERSION with $REVERT_FROM_IMAGE"
  if ! compose_app "$REVERT_FROM" "$REVERT_FROM_IMAGE" run --rm -T --name "$REVERT_CONTAINER" \
    migrate migrate --down-to "$REVERT_VERSION" 2>&1 < /dev/null | redact_secrets >&2; then
    remove_revert_container || log "WARN: the container $REVERT_CONTAINER may still be running"
    fail_revert failed "the revert to version $REVERT_VERSION failed"
  fi

  # Done: an interruption can only cut the bookkeeping short.
  trap '' INT TERM HUP PIPE
  rm -f "$(schema_revert_file)"
  record_revert ok
  log "rollback finished: slot $REVERT_SLOT serves $REVERT_IMAGE on schema version $REVERT_VERSION"
  log "reminder: data written to what the reverted migrations added is only in $REVERT_DUMP"
  log "reminder: slot $REVERT_FROM no longer fits the schema, so it cannot be rolled back to; deploy forward (the deploy migrates up again)"
  echo "schema-revert=done"
}

record_revert() {
  record_history revert-schema "$REVERT_SLOT" "$REVERT_IMAGE" "$REVERT_FROM" "$REVERT_FROM_IMAGE" "$1" ||
    log "WARN: could not write history.log"
}

# Ends a run whose switch is done but whose revert is not.
fail_revert() {
  local result="$1" reason="$2" schema
  record_revert "$result"
  if [ "$REVERT_DUMP" = - ]; then
    schema="the schema was not touched"
  else
    schema="the schema may be partly reverted (each version is all or nothing); the dump from before the first down is $REVERT_DUMP"
  fi
  log "ERROR: $reason"
  log "state: slot $REVERT_SLOT serves traffic with $REVERT_IMAGE, which works on the newer schema too; $schema"
  die "$EXIT_SCHEMA_REVERT_FAILED" "schema revert to version $REVERT_VERSION not finished. Resume it with: bash $BUNDLE_DIR/bin/rollback.sh --revert-schema (or deploy forward, which discards it)"
}

# Called by on_interrupt (lib.sh) after it reconciled the switch. Returns
# when the switch did not commit: that is an ordinary failed rollback.
interrupted_revert() {
  read_schema_revert || return 0
  remove_revert_container || log "WARN: the container $REVERT_CONTAINER may still be running"
  fail_revert interrupted "interrupted after the rollback, before the schema revert finished"
}

main "$@"
