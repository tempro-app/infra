#!/usr/bin/env bash
# Prints the deploy state and the health of each slot. Read-only.
#
#   status.sh
#
# Exit codes: 0 when the active slot (if any) is ready, 1 otherwise.

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

slot_health() {
  local slot="$1" running
  running="$(docker inspect -f '{{.State.Running}}' "tempro-$slot" 2> /dev/null || echo absent)"
  if [ "$running" != true ]; then
    echo "stopped"
  elif probe_internal "$slot" /readyz; then
    echo "ready"
  else
    echo "not ready"
  fi
}

main() {
  local active previous slot health rc=0
  active="$(active_slot)"
  previous="$(previous_slot)"

  if [ "$active" = none ]; then
    echo "active: none (no successful deploy yet)"
  else
    echo "active: $active $(slot_image "$active")"
  fi
  if [ -n "$previous" ]; then
    echo "previous: $previous $(slot_image "$previous")"
  else
    echo "previous: none"
  fi
  if read_schema_revert; then
    echo "schema revert: NOT finished (to version $REVERT_VERSION); resume with rollback.sh --revert-schema or deploy forward"
  fi

  for slot in blue green; do
    health="$(slot_health "$slot")"
    echo "slot $slot: $health"
    if [ "$slot" = "$active" ] && [ "$health" != ready ]; then
      rc=1
    fi
  done

  if [ -f "$TEMPRO_STATE_DIR/history.log" ]; then
    echo "last events:"
    tail -n 5 "$TEMPRO_STATE_DIR/history.log" | sed 's/^/  /'
  fi
  return "$rc"
}

main "$@"
