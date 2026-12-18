# Role: base

Baseline hardening for every cluster node (Ubuntu 24.04):

- automatic security updates (`unattended-upgrades`), `fail2ban`, `chrony`;
- SSH: no root login, keys only; reachable only from `base_admin_ssh_allowed_cidrs`
  (required: the role fails before enabling the firewall if it is empty);
- `ufw` firewall: deny incoming by default, allow 80/443, the node network and
  the k3s pod and service networks.

Remember the cloud provider firewall too (for example Oracle security lists).
On Oracle Cloud Ubuntu images also set `base_oracle_cloud_iptables_cleanup: true`:
their preinstalled iptables rules end with a `REJECT` that overrides ufw.

| Variable | Default | Description |
|---|---|---|
| `base_timezone` | `Etc/UTC` | Node time zone |
| `base_admin_ssh_allowed_cidrs` | `[]` | **Required.** Networks allowed to reach SSH (VPN / bastion) |
| `base_cluster_cidr` | `10.0.0.0/16` | Private network of the nodes |
| `base_k3s_pod_cidr` | `10.42.0.0/16` | k3s pod network, allowed through ufw; also the k3s `cluster-cidr`. Set it in group_vars |
| `base_k3s_service_cidr` | `10.43.0.0/16` | k3s service network, allowed through ufw; also the k3s `service-cidr`. Set it in group_vars |
| `base_public_tcp_ports` | `[80, 443]` | Ports open to everyone |
| `base_oracle_cloud_iptables_cleanup` | `false` | Remove the catch-all `REJECT` rules of Oracle Cloud images |
| `base_packages` | see defaults | Packages installed on every node |
