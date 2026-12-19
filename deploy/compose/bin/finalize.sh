#!/usr/bin/env bash
# Ends the soak period of a deploy: stops (never removes) the previous slot.
#
#   finalize.sh
#
# The stopped container and its image stay on the host, so rollback.sh can
# still start it later (slower than during the soak, but no pull needed).
# Refuses (exit 5) while the active slot is not ready, keeping the previous
# slot running for an immediate rollback. Like deploy/rollback it first
# reconciles an interrupted switch, and refuses (exit 21) unless Caddy serves
# the recorded active slot: it never stops the slot that serves traffic.

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

main() {
  local active previous
  [ $# -eq 0 ] || die "$EXIT_USAGE" "usage: finalize.sh"

  acquire_lock
  reconcile_state
  [ ! -e "$(pending_file)" ] ||
    die "$EXIT_ROLLBACK_FAILED" "a switch is still pending: manual action required (see status.sh)"
  active="$(active_slot)"
  previous="$(previous_slot)"
  if [ "$active" = none ] || [ -z "$previous" ]; then
    log "no previous slot to stop"
    return 0
  fi

  probe_internal "$active" /readyz ||
    die "$EXIT_ACTIVE_UNHEALTHY" "active slot $active is not ready: keeping slot $previous running for a rollback"

  [ "$(live_slot)" = "$active" ] && [ "$previous" != "$active" ] ||
    die "$EXIT_ROLLBACK_FAILED" "Caddy does not serve slot $active: refusing to stop slot $previous"
  stop_slot "$previous"
  record_history finalize "$active" "$(slot_image "$active")" "$previous" "$(slot_image "$previous")" ok
  log "finalized: slot $active serves traffic, slot $previous is stopped"
}

main "$@"
