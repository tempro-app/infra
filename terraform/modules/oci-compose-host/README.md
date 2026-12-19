# Module `oci-compose-host`

One Oracle Cloud (OCI) VM that runs tempro with Docker Compose, sized to stay
inside the **Always Free** allowance. Used by the private production root in
`tempro-app/infra-private`; it holds no secrets, IPs or OCIDs.

## What it creates

| Resource | Notes |
|---|---|
| VCN, internet gateway, route table, public subnet | The VCN's default security list is taken over and reduced to ICMP |
| NSG + one resource per rule | 80/tcp, 443/tcp, 443/udp and ICMP 3/4 from anywhere; 22/tcp only from `admin_ssh_cidrs` (empty by default). Rules are separate resources so CI can add and remove short-lived SSH rules on the same NSG without Terraform touching them |
| `VM.Standard.A1.Flex` instance | Newest Canonical Ubuntu 24.04 aarch64 image; image and cloud-init changes are ignored after creation (replace the host on purpose) |
| Block volume for `/data` | `prevent_destroy`, paravirtualized; holds PostgreSQL, pre-deploy dumps, Caddy certificates and the deploy state, so the instance can be replaced without data loss |
| Reserved public IP | Optional (`reserve_public_ip`, default `true`); survives instance replacement |

cloud-init installs Docker Engine and the Compose plugin from Docker's apt
repository, creates the `deploy` user (key-only, no sudo, but in the docker
group, which is **root-equivalent**: whoever holds a deploy key controls the
host), makes `docker.service` require the `/data` mount, disables
password and root SSH logins, enables unattended security upgrades and
fail2ban, opens 80/443 in Oracle's Ubuntu iptables rules, caps container logs,
formats the data volume **only when `blkid -p` reports no signature** (exit
2; any other blkid error aborts without formatting), mounts it by UUID
with `nofail` and prepares `/opt/tempro` and `/data`.

## Always Free limits enforced by validation

Source: <https://docs.oracle.com/en-us/iaas/Content/FreeTier/resourceref.htm>
(checked 2026-12-19).

- A1: 1,500 OCPU hours and 9,000 GB hours a month, which the page states is
  **2 OCPUs and 12 GB** for Always Free tenancies → `ocpus <= 2`,
  `memory_in_gbs <= 12`.
- Block storage: 200 GB in total for boot and block volumes, home region only
  → `boot_volume_size_in_gbs + data_volume_size_in_gbs <= 200`, boot >= 50.
  The module cannot see other volumes in the tenancy: keep the total in mind.

Other Always Free caveats: compute and block volumes must be in the tenancy's
**home region**; idle A1 instances (95th percentile CPU, network and memory
under 20% for 7 days) may be reclaimed.

## Inputs (main ones)

| Name | Default | |
|---|---|---|
| `compartment_ocid` | — | Compartment for every resource |
| `deploy_ssh_public_keys` | — | Keys of the `deploy` user (CI) |
| `admin_ssh_public_keys` | `[]` | Keys of the `ubuntu` admin user |
| `admin_ssh_cidrs` | `[]` | Permanent SSH sources; `/0` is rejected |
| `availability_domain_index` | `0` | Change it when A1 capacity is exhausted |
| `ocpus` / `memory_in_gbs` | `2` / `12` | |
| `boot_volume_size_in_gbs` / `data_volume_size_in_gbs` | `50` / `100` | |
| `reserve_public_ip` | `true` | |
| `image_ocid` | `""` | Pin an image instead of the newest Ubuntu 24.04 |

Outputs: `public_ip`, `instance_id`, `nsg_id`, `compartment_id`, `subnet_id`,
`vcn_id`, `data_volume_id`, `availability_domain`, `image_id`.

## "Out of host capacity"

A1 capacity in a region is often exhausted. The apply then fails on the
instance; nothing else is affected. Retry later, or set another
`availability_domain_index` (the data volume follows the instance's AD, so
change the index only **before** the data volume holds data).

## Tests

```sh
terraform init -backend=false
terraform test        # mocked provider: no credentials, nothing created
```

The tests cover the Always Free validations, the network exposure (no public
SSH by default, web ports open, PMTU ICMP), the image and AD selection, the
rendered cloud-init and the outputs. `prevent_destroy` cannot be asserted by
`terraform test`; CI checks it statically.
