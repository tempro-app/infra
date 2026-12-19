# Shared setup for the deploy script tests.
#
# Every external command with side effects (docker, curl, sleep) is replaced
# by a stub in tests/stubs that logs its arguments to $STUB_LOG and fails on
# demand through STUB_* variables, so the tests exercise the real scripts
# without Docker, a network or a host.

BIN_DIR="$(cd "$BATS_TEST_DIRNAME/../bin" && pwd)"

setup_env() {
  export TEMPRO_HOME="$BATS_TEST_TMPDIR/home"
  export TEMPRO_STATE_DIR="$BATS_TEST_TMPDIR/state"
  export TEMPRO_BACKUP_DIR="$BATS_TEST_TMPDIR/backups"
  export TEMPRO_ENV_FILE="$TEMPRO_HOME/.env"
  export STUB_LOG="$BATS_TEST_TMPDIR/calls.log"
  export STUB_CADDY_LOADED="$BATS_TEST_TMPDIR/caddy-loaded"
  export TEMPRO_READY_ATTEMPTS=3
  export TEMPRO_VERIFY_ATTEMPTS=3
  export TEMPRO_POLL_INTERVAL=0
  # Copied so they are executable whatever mode git checked them out with.
  mkdir -p "$BATS_TEST_TMPDIR/stubs"
  cp "$BATS_TEST_DIRNAME"/stubs/* "$BATS_TEST_TMPDIR/stubs/"
  chmod +x "$BATS_TEST_TMPDIR"/stubs/*
  export PATH="$BATS_TEST_TMPDIR/stubs:$PATH"

  mkdir -p "$TEMPRO_HOME" "$TEMPRO_BACKUP_DIR"
  : > "$STUB_LOG"
  cat > "$TEMPRO_ENV_FILE" <<'ENV'
TEMPRO_DOMAIN=tempro.example.test
TEMPRO_ACME_EMAIL=ops@example.test
POSTGRES_PASSWORD=owner-secret-value
TEMPRO_APP_DB_PASSWORD=server-secret-value
ENV
}

# A valid digest reference for tests.
image_ref() {
  local hex
  hex="$(printf '%064d' "${1:-1}")"
  printf 'ghcr.io/tempro-app/tempro@sha256:%s' "$hex"
}

# Seeds the state of a host where `slot` serves `image` (and optionally a
# previous slot/image), with the matching Caddy upstream.
seed_active() {
  local slot="$1" image="$2" prev_slot="${3:-}" prev_image="${4:-}"
  mkdir -p "$TEMPRO_STATE_DIR/images" "$TEMPRO_STATE_DIR/caddy"
  printf '%s\n' "$slot" > "$TEMPRO_STATE_DIR/active"
  printf '%s\n' "$image" > "$TEMPRO_STATE_DIR/images/$slot"
  if [ -n "$prev_slot" ]; then
    printf '%s\n' "$prev_slot" > "$TEMPRO_STATE_DIR/previous"
    printf '%s\n' "$prev_image" > "$TEMPRO_STATE_DIR/images/$prev_slot"
  fi
  # shellcheck source=/dev/null
  ( source "$BIN_DIR/lib.sh" && render_upstream "$slot" > "$TEMPRO_STATE_DIR/caddy/upstream.caddy" )
}

# Models the config Caddy holds in memory, independent of the file on disk.
seed_loaded() {
  # shellcheck source=/dev/null
  ( source "$BIN_DIR/lib.sh" && render_upstream "$1" > "$STUB_CADDY_LOADED" )
}

# Leaves the state an interrupted switch leaves behind: the pending record
# plus the upstream file (and, unless told otherwise, Caddy) on `live`.
seed_interrupted() {
  local op="$1" target="$2" image="$3" from="$4" from_image="$5" live="$6"
  printf '%s\t%s\t%s\t%s\t%s\n' "$op" "$target" "$image" "$from" "$from_image" \
    > "$TEMPRO_STATE_DIR/pending"
  printf '%s\n' "$image" > "$TEMPRO_STATE_DIR/images/$target"
  # shellcheck source=/dev/null
  ( source "$BIN_DIR/lib.sh" && render_upstream "$live" > "$TEMPRO_STATE_DIR/caddy/upstream.caddy" )
  seed_loaded "$live"
}

upstream() {
  cat "$TEMPRO_STATE_DIR/caddy/upstream.caddy"
}

calls() {
  cat "$STUB_LOG"
}

assert_called() {
  grep -qF -- "$1" "$STUB_LOG" || {
    echo "expected a call containing: $1" >&2
    echo "--- calls ---" >&2
    cat "$STUB_LOG" >&2
    return 1
  }
}

refute_called() {
  if grep -qF -- "$1" "$STUB_LOG"; then
    echo "unexpected call containing: $1" >&2
    echo "--- calls ---" >&2
    cat "$STUB_LOG" >&2
    return 1
  fi
}
