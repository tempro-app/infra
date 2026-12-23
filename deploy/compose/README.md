# Production Compose bundle (single host, blue-green)

Runs tempro on one host (the `oci-compose-host` Terraform module) with Docker
Compose and zero-downtime blue-green deploys. The private repository's GitHub
Actions upload this directory to a fresh `/opt/tempro/releases/<stamp>`,
point the `/opt/tempro/bundle` symlink at it with a rename, and drive the
scripts over SSH; nothing here is run by hand in normal operation.

```
Internet ──► Caddy (tempro-core) ──► tempro-blue  or  tempro-green ──► PostgreSQL (tempro-core)
   state/caddy/{Caddyfile,upstream.caddy}       (compose.app.yml, one project per slot)
   mounted read-only at /etc/caddy
```

| File | Purpose |
|---|---|
| `compose.core.yml` | PostgreSQL 18 (data on `/data/postgres`), password preflight, role setup (`postgres/roles.sql`, vendored from the server repo), Caddy; creates the shared `tempro` network |
| `compose.app.yml` | One app slot (`TEMPRO_SLOT=blue|green`, image pinned by digest), plus the one-shot `migrate` service |
| `caddy/Caddyfile` | TLS for `TEMPRO_DOMAIN` with Let's Encrypt, security headers, `import` of the generated upstream; installed into `state/caddy/` by `bootstrap-core.sh` |
| `bin/bootstrap-core.sh` | Idempotent start/update of the core stack |
| `bin/deploy.sh <image@sha256:…>` | Blue-green deploy with automatic rollback |
| `bin/rollback.sh [--revert-schema]` | Back to the previous slot and image; only with the flag, also revert the newer migrations (loses data) |
| `bin/finalize.sh` | After the soak period: stop (not remove) the previous slot |
| `bin/status.sh` | Active/previous slot, images, health, last events |
| `env.example` | Settings expected in `/opt/tempro/.env` (mode 0600) |

## Deploy flow

1. Only `image@sha256:<digest>` references are accepted; drain delay +
   shutdown timeout + 5 s must fit `TEMPRO_STOP_GRACE_SECS`; `/data` must be
   a mountpoint. Lock (`flock`), then reconcile an interrupted switch (below).
2. Target = the slot that is not active (`blue` on the first deploy); never
   the slot Caddy actually serves.
3. `docker pull`; `pg_dump -Fc` to `/data/backups`, mode 0600 (not on the
   first deploy; refused below `TEMPRO_BACKUP_MIN_FREE_MB`, default 2048, of
   free space; newest `TEMPRO_BACKUP_KEEP`, default 14, are kept, counting `pre-revert` dumps; never prunes the one just taken).
4. Migrations in a one-shot container as the schema owner. Failure → abort,
   traffic untouched.
5. Start the target slot (`TEMPRO_MIGRATE_ON_START=false`), wait for `/readyz`
   and smoke-test `/healthz` and `/readyz` from inside the Docker network.
6. Write `state/pending`, rewrite `upstream.caddy` atomically and `caddy reload` (Caddy validates and
   keeps the old config on error). Caddy's active health check on `/readyz`
   and `lb_try_duration` hold requests during the switch.
7. Verify through Caddy with TLS on the real domain and that the loaded
   config points at the target. Failure → route back to the previous slot
   (or the maintenance page on a first deploy), stop the target, exit 20.
8. Record the state (`active` is the commit point, then `previous`,
   `history.log`; `pending` is removed). The previous slot keeps running
   until `finalize.sh`, so a rollback during the soak period is instant. One
   exception: when this bundle changes `compose.app.yml`, the first manual
   rollback to a slot created by the older bundle recreates its container, so
   it takes a start and a readiness wait. Traffic stays on the current slot
   meanwhile.

### Interrupted runs

`deploy.sh` and `rollback.sh` trap INT, TERM, HUP and PIPE. Without a tty a
dropped SSH session (CI job cancelled, runner lost) reaches the script as
SIGPIPE on its next log line; any of these after the switch routes traffic
back (deploy: exit 20, rollback: exit 30). A run killed outright (SIGKILL,
reboot) leaves `state/pending`; the next `deploy.sh`, `rollback.sh` or
`bootstrap-core.sh` compares it with the config Caddy actually serves (admin
API; the upstream file while Caddy is stopped): before the commit point the
switch is undone, after it the commit is completed. Without `pending`, the
state and Caddy must agree, or the scripts stop with exit 21 instead of
guessing. This is why the workflow runs the scripts over plain `ssh`
(no `nohup`/`setsid`).

Exit codes are listed at the top of `bin/lib.sh` (10: failed before the
switch, traffic untouched; 20: rolled back automatically; 21: rollback failed
too, manual action needed; 30: rollback failed, traffic stays where it was;
31: rolled back, but the requested schema revert did not finish).

### Public address and QR codes

The slots get `TEMPRO_PUBLIC_URL`, the address in the QR codes of the booking
pages: `https://` and `TEMPRO_DOMAIN` unless the env file sets another one. A
new domain applies from the next deploy, but a printed code keeps the address
it was made with: **do not print any before the final domain is in place**.
An address the server cannot use keeps the new slot from starting, so the
deploy fails before traffic is switched.

### Client addresses, rate limit and Turnstile

The server limits the public booking API per client address, so it must know
who is behind Caddy. Caddy trusts nobody in front of it: it discards an
`X-Forwarded-For` sent by the client and writes the address that connected.
The app believes that header only from the subnets of the `tempro` network,
which `deploy.sh` and `rollback.sh` read from Docker each time they start a
slot (no subnet → the slot is not started, traffic untouched). The slots
publish no port, so from outside the host nobody can reach them there without
Caddy: **never add `ports:` to `compose.app.yml`**. `TEMPRO_TRUSTED_PROXIES` in
the env file replaces the detected value.

- The counters live in the memory of a slot: every deploy or rollback starts
  them again.
- `TEMPRO_TURNSTILE__SECRET_KEY` and `TEMPRO_TURNSTILE__SITE_KEY` are
  optional. Without them deploys work and bookings are not verified. Set both
  or neither: with only one the new slot does not start, so the deploy fails
  before traffic is switched. With them, the host must reach
  `challenges.cloudflare.com`, or bookings are refused with `503`. Logs shown
  by the scripts have the secret key redacted; the site key is public.
- If a CDN or another proxy is ever put in front of Caddy, configure
  `trusted_proxies` in the Caddyfile first: otherwise every visitor becomes
  the CDN.

**Release order: this bundle first, then the server.** Older server images
ignore the new variables. The other way round, a new server started by an old
bundle trusts nobody and puts every visitor in one shared limit.

### Rollback and the database schema

**By default a rollback never touches the database schema.** Migrations must
follow the expand/contract rule: a release may only add what the previous
release can ignore, and removes things one release later. The pre-deploy dump
is the disaster-restore point.

`rollback.sh --revert-schema` is an explicit opt-in that also reverts the
migrations newer than the previous image. **It loses the data written to what
they added.** It does not relax expand/contract: the older code serves on the
newer schema until the revert has run.

1. Preflight, before anything changes: both images print their version with
   `tempro schema-version`, the applied version is read from the database, and
   there is room for a dump. An image without that command, a previous version
   greater than the active one, a failed migration, or a database ahead of the
   active image (a later deploy migrated it and failed) → exit 30, and a
   normal rollback is still available. Database already at the previous
   version or below → nothing to revert, normal rollback.
2. The normal rollback, up to and including the recorded state.
3. Stop the newer slot and confirm that it is stopped.
4. Dump to `/data/backups/tempro-<UTC>-pre-revert.dump` (same free-space and
   retention rules as the pre-deploy dump). Taken this late, it includes
   everything the newer slot wrote.
5. Remove `state/previous`, flush to disk, then run
   `migrate --down-to <version>` with the **newer** image, the only one that
   has the downs.

A failure or signal in steps 3 to 5 exits 31 with traffic on the older,
healthy slot. `state/schema-revert` keeps the unfinished revert, also after a
SIGKILL or reboot: `rollback.sh --revert-schema` resumes it without another
switch, `status.sh` reports it, and the next `deploy.sh` discards it. Once
the downs may have run, `rollback.sh` refuses to go back to the newer slot
(exit 4): deploy forward, which applies the migrations again.

## Host layout

```
/opt/tempro/bundle -> releases/<stamp>/  this directory (swapped on every deploy)
/opt/tempro/.env      settings and secrets (0600, written by CI)
/opt/tempro/state ->  /data/tempro/state (survives instance replacement)
/data/postgres        PostgreSQL data
/data/backups         pre-deploy and pre-revert dumps
/data/caddy/          certificates and Caddy state
/data/app             the app's /data (shared by both slots)
```

## Tests

```sh
docker run --rm -v "$PWD:/code" -w /code bats/bats:1.14.0 tests
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:v0.12.0 -x -P bin bin/*.sh tests/stubs/* tests/test_helper.bash
```

The bats tests run the real scripts with `docker`, `curl` and `sleep` replaced
by stubs (`tests/stubs`): slot selection, digest validation, the first-deploy
path, no switch when migrations or readiness fail, automatic rollback after a
failed post-switch check, interrupted switches (signals and crashes),
`/data` mount and stop-grace preconditions, file modes Caddy can read, state
and history updates, backup retention and free space, the opt-in schema
revert (preflight refusals, order of the steps, failures, interruptions and
resuming, `tests/rollback_schema.bats`), locking and secret-free output.
