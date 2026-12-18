# Role: base

Baseline hardening for every cluster node (Ubuntu 24.04):

- automatic security updates (`unattended-upgrades`), `fail2ban`, `chrony`;
- SSH: no root login, keys only; reachable only from `base_admin_ssh_allowed_cidrs`;
- `ufw` firewall: deny incoming by default, allow 80/443 and the cluster network.

Remember the cloud provider firewall too (for example Oracle security lists).

| Variable | Default | Description |
|---|---|---|
| `base_timezone` | `Etc/UTC` | Node time zone |
| `base_admin_ssh_allowed_cidrs` | `[]` | Networks allowed to reach SSH (VPN / bastion) |
| `base_cluster_cidr` | `10.0.0.0/16` | Private network of the nodes |
| `base_k3s_pod_cidr` | `10.42.0.0/16` | k3s pod network, allowed through ufw |
| `base_k3s_service_cidr` | `10.43.0.0/16` | k3s service network, allowed through ufw |
| `base_public_tcp_ports` | `[80, 443]` | Ports open to everyone |
| `base_packages` | see defaults | Packages installed on every node |
