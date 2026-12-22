# Helm chart: tempro

Deploys tempro on Kubernetes as **one image, one Deployment per role**
(`api`, `realtime`, `worker`, `hub`), each started with `serve --role <role>`,
plus a **migration Job** that runs `tempro migrate` as a `pre-install` /
`pre-upgrade` hook.

Included per role: Deployment (rolling update with `maxUnavailable: 0`),
Service (roles that receive traffic), PodDisruptionBudget (only for roles with
more than one replica), soft pod anti-affinity across nodes (optionally hard),
`/healthz` liveness and `/readyz` readiness probes, resources, optional
HorizontalPodAutoscaler and optional NetworkPolicy. Pods run as non-root with
a read-only root filesystem and all capabilities dropped. Resource names are
truncated to stay within 63 characters.

On termination tempro turns `/readyz` unavailable, keeps serving for
`TEMPRO_SHUTDOWN__DRAIN_DELAY_SECS` (5 s by default in this chart) so the pod
leaves the Service endpoints, then drains in-flight requests for at most
`TEMPRO_SHUTDOWN__TIMEOUT_SECS` (20 s).

## Prerequisites

A Secret with the database URL (the chart never creates secrets):

```sh
kubectl create secret generic tempro-database \
  --from-literal=database-url='postgres://USER:PASSWORD@HOST:5432/tempro'
```

In the official cluster this Secret is managed with SOPS + Flux.

## Client addresses behind an ingress

The server limits the public booking API per client address and believes
`X-Forwarded-For` only from `TEMPRO_TRUSTED_PROXIES` (in `env`). Set it to what
the ingress controller connects from; without it all visitors share one limit.
Any pod in a trusted range could forge its address, so combine it with
`networkPolicy.enabled`. Each `api` replica counts on its own.

## Install

```sh
helm install tempro ./charts/tempro --namespace tempro --create-namespace
```

Single-node setups (beta, staging) can lower replicas and disable
autoscaling. PodDisruptionBudgets are skipped automatically for roles with one
replica, and the default soft anti-affinity schedules everything on one node:

```sh
helm install tempro ./charts/tempro \
  --set roles.api.autoscaling.enabled=false \
  --set roles.api.replicas=1 --set roles.realtime.replicas=1 \
  --set roles.worker.replicas=1 --set roles.hub.replicas=1
```

To run every role in a single process (`serve --role all`), disable the four
roles and add one named `all` in a values file:

```yaml
roles:
  api: { enabled: false }
  realtime: { enabled: false }
  worker: { enabled: false }
  hub: { enabled: false }
  all:
    enabled: true
    replicas: 1
    service: true
    resources:
      requests: { cpu: 100m, memory: 128Mi }
      limits: { memory: 512Mi }
```

`antiAffinity: hard` places at most one replica of a role per node. It needs
at least as many schedulable nodes as replicas, and rollouts then replace pods
one at a time (`maxUnavailable: 1`, `maxSurge: 0`).

See [values.yaml](values.yaml) for every option.
