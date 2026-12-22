#!/usr/bin/env bash
# Blue-green deploy of one tempro image on this host.
#
#   deploy.sh <registry/repo@sha256:digest>
#
# Steps: lock -> pull -> pre-deploy dump -> migrations (one-shot container)
# -> start the idle slot -> wait for /readyz -> smoke tests -> switch Caddy
# -> verify through Caddy -> record state. Any failure before the switch
# leaves traffic untouched (exit 10). A failure after the switch puts traffic
# back on the previous slot automatically (exit 20; 21 if that fails too).
# The previous slot keeps running for a fast rollback until finalize.sh.
#
# Interruptions: a `pending` record is written before the switch. INT, TERM,
# HUP or PIPE (the CI job's SSH session dropping) after it routes traffic back
# (exit 20); a run killed outright is reconciled by the next deploy, rollback
# or bootstrap, which never deploys to the slot Caddy actually serves. The
# workflow therefore needs no nohup/setsid: a dropped session undoes the
# switch, and the workflow reports the deploy as failed.
# See lib.sh for the state layout and every exit code.

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

main() {
  local image="${1:-}" active target previous_image
  [ $# -eq 1 ] || die "$EXIT_USAGE" "usage: deploy.sh <image@sha256:digest>"
  is_digest_ref "$image" || die "$EXIT_USAGE" "refusing '$image': deploy an immutable reference (image@sha256:<digest>), not a tag"

  domain > /dev/null
  check_stop_grace

  acquire_lock
  trap_interrupts "$EXIT_ROLLED_BACK" "$EXIT_PRE_SWITCH"
  reconcile_state

  active="$(active_slot)"
  target="$(other_slot "$active")"
  [ "$target" != "$(live_slot)" ] ||
    die "$EXIT_ROLLBACK_FAILED" "refusing to deploy to $target: Caddy routes traffic to it (manual action required)"
  previous_image=""
  [ "$active" = none ] || previous_image="$(slot_image "$active")"
  log "deploying $image to slot $target (active: $active)"

  pre_switch "$image" "$active" "$target"

  write_pending deploy "$target" "$image" "$active" "${previous_image:--}" ||
    die "$EXIT_PRE_SWITCH" "cannot record the pending switch; traffic untouched"
  switch_upstream "$target" || {
    clear_pending
    stop_slot "$target"
    die "$EXIT_PRE_SWITCH" "caddy rejected the switch to $target; traffic untouched"
  }

  if ! verify_via_caddy "$target"; then
    post_switch_rollback "$image" "$active" "$target" "$previous_image"
  fi

  commit_state "$image" "$active" "$target" "$previous_image"
  log "deploy finished: slot $target serves $image; slot $active stays up until finalize.sh"
}

# The app gets SIGTERM, turns /readyz to 503 for the drain delay, then lets
# in-flight requests finish within the timeout; Docker kills it after the
# stop grace period (compose.app.yml). Keep 5 s of margin between the two.
check_stop_grace() {
  local name value drain timeout grace
  for name in TEMPRO_SHUTDOWN__DRAIN_DELAY_SECS:5 TEMPRO_SHUTDOWN__TIMEOUT_SECS:20 TEMPRO_STOP_GRACE_SECS:40; do
    value="$(env_value "${name%%:*}")"
    value="${value:-${name#*:}}"
    [[ "$value" =~ ^[0-9]{1,4}$ ]] || die "$EXIT_USAGE" "${name%%:*} must be a whole number of seconds"
    case "${name%%:*}" in
      *DRAIN*) drain="$value" ;;
      *TIMEOUT*) timeout="$value" ;;
      *) grace="$value" ;;
    esac
  done
  ((10#$drain + 10#$timeout + 5 <= 10#$grace)) ||
    die "$EXIT_USAGE" "drain delay ($drain s) + shutdown timeout ($timeout s) + 5 s must not exceed TEMPRO_STOP_GRACE_SECS ($grace s)"
}

# Everything that may fail while the active slot still serves all traffic.
pre_switch() {
  local image="$1" active="$2" target="$3"

  docker pull "$image" > /dev/null ||
    die "$EXIT_PRE_SWITCH" "pull of $image failed; traffic untouched"

  # A schema revert cut short by a dropped session may still be running.
  if [ -e "$(schema_revert_file)" ]; then
    remove_revert_container ||
      die "$EXIT_PRE_SWITCH" "cannot remove the container $REVERT_CONTAINER of an unfinished schema revert; traffic untouched"
  fi

  if [ "$active" = none ]; then
    log "first deploy: no pre-deploy dump"
  else
    backup_database || die "$EXIT_PRE_SWITCH" "pre-deploy dump failed; traffic untouched"
  fi

  # The migrations bring the schema forward again: an unfinished revert must
  # never be resumed after them.
  rm -f "$(schema_revert_file)"

  log "running migrations with $image"
  compose_app "$target" "$image" run --rm migrate ||
    die "$EXIT_PRE_SWITCH" "migrations failed; traffic untouched (the dump in $TEMPRO_BACKUP_DIR is the restore point)"

  # Recreating the idle slot discards the container a rollback would start.
  if [ "$(previous_slot)" = "$target" ]; then
    log "slot $target is reused: rollback to its old image is no longer possible"
    rm -f "$TEMPRO_STATE_DIR/previous"
  fi

  compose_app "$target" "$image" up -d --force-recreate --no-deps app || {
    stop_slot "$target"
    die "$EXIT_PRE_SWITCH" "starting slot $target failed; traffic untouched"
  }
  printf '%s\n' "$image" | write_atomic "$TEMPRO_STATE_DIR/images/$target"

  if ! wait_ready "$target" || ! smoke_test "$target"; then
    dump_slot_logs "$target"
    stop_slot "$target"
    die "$EXIT_PRE_SWITCH" "slot $target is not healthy; traffic untouched"
  fi
}

post_switch_rollback() {
  local image="$1" active="$2" target="$3" previous_image="$4" back_to="$2"
  [ "$active" = none ] && back_to=maintenance
  log "verification after the switch failed: routing back to $back_to"

  if switch_upstream "$back_to" && { [ "$back_to" = maintenance ] || verify_via_caddy "$back_to"; }; then
    stop_slot "$target"
    record_history deploy "$target" "$image" "$active" "${previous_image:--}" rolled-back
    clear_pending
    die "$EXIT_ROLLED_BACK" "deploy of $image failed after the switch and was rolled back to $back_to"
  fi
  # `pending` stays: the next run retries routing back (lib.sh reconcile_state).
  record_history deploy "$target" "$image" "$active" "${previous_image:--}" rollback-failed
  die "$EXIT_ROLLBACK_FAILED" "deploy failed after the switch AND routing back to $back_to failed: manual action required"
}

# Writing `active` is the commit point: a run killed after it is completed by
# reconcile_state, one killed before it is undone.
commit_state() {
  local image="$1" active="$2" target="$3" previous_image="$4"
  printf '%s\n' "$target" | write_atomic "$TEMPRO_STATE_DIR/active"
  if [ "$active" = none ]; then
    rm -f "$TEMPRO_STATE_DIR/previous"
  else
    printf '%s\n' "$active" | write_atomic "$TEMPRO_STATE_DIR/previous"
  fi
  record_history deploy "$target" "$image" "$active" "${previous_image:--}" ok
  clear_pending
}

main "$@"
