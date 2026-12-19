# tempro infra

Infrastructure as code for [tempro](https://github.com/tempro-app), an
open-source (AGPL-3.0) booking platform for hair salons and barbershops.

> **Status: early development.** Nothing here has been applied yet.

Production starts on **one Oracle Cloud Always Free VM running Docker
Compose** with blue-green deploys (`terraform/` and `deploy/compose/`). The
Kubernetes pieces (`ansible/`, `charts/`, `clusters/`) are the **later
phase**, for when one host is no longer enough.

This public repository contains reusable building blocks. It is useful for the
official cloud and for anyone who wants to run tempro on their own
infrastructure. **It contains no secrets and no real inventory**: those live in
a private repository.

## Contents

| Path | Purpose |
|---|---|
| `terraform/modules/oci-compose-host/` | Terraform module: one Always Free A1 VM on OCI with network, NSG, persistent `/data` block volume, reserved IP and hardened cloud-init (Docker + Compose); `terraform test` suite with a mocked provider |
| `deploy/compose/` | Production Compose bundle for that host: PostgreSQL + Caddy core stack, one project per app slot, and the blue-green `deploy`/`rollback`/`finalize`/`status` scripts with bats tests |
| `ansible/` *(later phase)* | Node preparation below Kubernetes: roles `base` (hardening), `k3s` (cluster install) and `backups` (etcd snapshots); playbook `playbooks/site.yml`; example inventory with documentation-only IPs |
| `charts/tempro/` *(later phase)* | Helm chart: one Deployment per role (`api`, `realtime`, `worker`, `hub`) from the same image, migration Job hook, PDBs, anti-affinity, probes, optional NetworkPolicy |
| `clusters/` *(later phase)* | Description of the Flux (GitOps) layout used by the private repository |

Self-hosting a single instance does not need any of this: use the Docker
Compose file from the [server](https://github.com/tempro-app/server)
repository (native installers are planned).

## Using the Ansible roles

Ansible runs from Linux, macOS or WSL (not natively on Windows).

```sh
cd ansible
pip install -r requirements.txt      # pinned ansible-core, ansible-lint, yamllint
ansible-galaxy collection install -r requirements.yml
cp -r inventories/example ../../infra-private/inventories/prod   # outside this repo
ansible-playbook -i ../../infra-private/inventories/prod/hosts.yml playbooks/site.yml
```

`k3s_token` and any other secret must come from an encrypted source
(Ansible Vault or SOPS), never from this repository.

## Running checks

```sh
# OCI module (mocked provider, no credentials)
(cd terraform/modules/oci-compose-host && terraform init -backend=false && terraform test)
# Compose bundle
(cd deploy/compose && docker run --rm -v "$PWD:/code" -w /code bats/bats:1.14.0 tests)
(cd deploy/compose && docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:v0.12.0 -x -P bin bin/*.sh)

yamllint .
(cd ansible && ansible-lint)
helm lint --strict charts/tempro
helm template tempro charts/tempro > /dev/null
```

The same checks run in CI.

## License

[GNU Affero General Public License v3.0](LICENSE).
