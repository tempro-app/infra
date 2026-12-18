# Role: backups

Node-level backups of the cloud cluster: scheduled **etcd snapshots** of the
k3s control plane. Apply it to `k3s_servers` with `serial: 1`: a change
restarts k3s, and restarting every server at once would lose the etcd quorum.

Application data is backed up elsewhere:

- **PostgreSQL** (cloud): CloudNativePG base backups + WAL archiving to object
  storage, with point-in-time recovery, configured through Flux.
- **Self-hosted installs**: local backups to a folder chosen by the owner,
  planned as a `tempro backup` command of the server (not part of this role).

Copying snapshots off the nodes (object storage) is a TODO for this role.

| Variable | Default | Description |
|---|---|---|
| `backups_etcd_snapshot_cron` | `0 */6 * * *` | Snapshot schedule (UTC) |
| `backups_etcd_snapshot_retention` | `28` | Snapshots kept per node |
| `backups_etcd_snapshot_dir` | `/var/lib/rancher/k3s/server/db/snapshots` | Snapshot folder |
