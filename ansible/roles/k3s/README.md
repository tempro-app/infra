# Role: k3s

Installs [k3s](https://k3s.io) on the nodes. Servers run the control plane
with embedded etcd (3 servers tolerate the loss of one); agents only run
workloads. The first host in `k3s_servers` initializes the cluster.

Only what lives *below* Kubernetes is managed here. Workloads (tempro,
CloudNativePG, Caddy, observability) are deployed by Flux from Git.

| Variable | Default | Description |
|---|---|---|
| `k3s_role` | `server` | `server` or `agent` (set by the playbook) |
| `k3s_version` | `v1.33.4+k3s1` | Exact k3s release |
| `k3s_token` | `""` | **Required**, >= 32 chars, from the encrypted private inventory |
| `k3s_first_server` | first of `k3s_servers` | Host that runs `cluster-init` |
| `k3s_disable` | `[traefik, servicelb]` | Bundled components replaced by Flux-managed add-ons |
| `k3s_extra_server_args` | `[]` | Extra `key: value` lines for server config |
