# Role: k3s

Installs [k3s](https://k3s.io) on the nodes. Servers run the control plane
with embedded etcd (3 servers tolerate the loss of one); agents only run
workloads. The first host in `k3s_servers` initializes the cluster.

The installer is downloaded from the `k3s_version` tag and verified against
`k3s_install_script_sha256`; the token never appears in logs or diffs.
Re-running the playbook with a new `k3s_version` upgrades the nodes in place
(servers one at a time).

Only what lives *below* Kubernetes is managed here. Workloads (tempro,
CloudNativePG, Caddy, observability) are deployed by Flux from Git.

| Variable | Default | Description |
|---|---|---|
| `k3s_role` | `server` | `server` or `agent` (set by the playbook) |
| `k3s_version` | `v1.33.4+k3s1` | Exact k3s release. Changing it upgrades the nodes on the next run |
| `k3s_install_script_url` | `install.sh` of the `k3s_version` tag | Installer URL |
| `k3s_install_script_sha256` | checksum of the default version's `install.sh` | **Update together with `k3s_version`** |
| `k3s_node_ip` | `ansible_host` | Private node address (inside `base_cluster_cidr`), used for `node-ip` and to join |
| `k3s_cluster_cidr` | `base_k3s_pod_cidr` (`10.42.0.0/16`) | Pod network (`cluster-cidr`). Change `base_k3s_pod_cidr` in group_vars instead, so ufw allows the same range (servers fail an assert if they differ) |
| `k3s_service_cidr` | `base_k3s_service_cidr` (`10.43.0.0/16`) | Service network (`service-cidr`). Change `base_k3s_service_cidr` in group_vars instead (servers fail an assert if they differ) |
| `k3s_flannel_iface` | `""` | Network interface for flannel; empty = auto |
| `k3s_api_port` | `6443` | Kubernetes API port of the servers |
| `k3s_token` | `""` | **Required**, >= 32 chars, from the encrypted private inventory |
| `k3s_first_server` | first of `k3s_servers` | Host that runs `cluster-init` |
| `k3s_disable` | `[traefik, servicelb]` | Bundled components replaced by Flux-managed add-ons |
| `k3s_extra_server_args` | `[]` | Extra `key: value` lines for server config |
