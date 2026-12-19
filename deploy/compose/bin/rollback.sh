#!/usr/bin/env bash
# Puts traffic back on the previous slot with the image it ran before.
#
#   rollback.sh
#
# Starts the previous slot (instant if it is still running during the soak
# period), waits for /readyz, switches Caddy, verifies through Caddy and stops
# the slot it rolled back from. It never runs migrations.
#
# The DATABASE SCHEMA IS NOT ROLLED BACK. Migrations must be expand/contract
# (backwards compatible with the previous release) for this to be safe. The
# pre-deploy dump in /data/backups is the disaster-restore point (RUNBOOK).
#
# Exit codes: 0 ok, 2 /data not mounted, 3 locked, 4 nothing to roll back,
# 21 state and Caddy disagree, 30 rollback failed (traffic stays where it
# was). Interruptions are handled as in deploy.sh (`pending`, traps).

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

main() {
  local active previous active_image previous_image
  [ $# -eq 0 ] || die "$EXIT_USAGE" "usage: rollback.sh"

  domain > /dev/null
  acquire_lock
  trap_interrupts "$EXIT_MANUAL_ROLLBACK_FAILED" "$EXIT_MANUAL_ROLLBACK_FAILED"
  reconcile_state

  active="$(active_slot)"
  previous="$(previous_slot)"
  [ "$active" != none ] && [ -n "$previous" ] ||
    die "$EXIT_NOTHING_TO_ROLL_BACK" "no previous slot recorded: nothing to roll back"
  previous_image="$(slot_image "$previous")"
  active_image="$(slot_image "$active")"
  is_digest_ref "$previous_image" ||
    die "$EXIT_NOTHING_TO_ROLL_BACK" "no valid image recorded for slot $previous"

  log "WARNING: the database schema is NOT rolled back (expand/contract migrations required)"
  log "rolling back from $active ($active_image) to $previous ($previous_image)"

  compose_app "$previous" "$previous_image" up -d --no-deps app ||
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "could not start slot $previous; traffic stays on $active"

  if ! wait_ready "$previous" || ! smoke_test "$previous"; then
    dump_slot_logs "$previous"
    die "$EXIT_MANUAL_ROLLBACK_FAILED" "slot $previous is not healthy; traffic stays on $active"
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
  stop_slot "$active"
  log "rollback finished: slot $previous serves $previous_image"
  log "reminder: the database schema is NOT rolled back; see RUNBOOK 'Rollback' before deploying again"
}

main "$@"
