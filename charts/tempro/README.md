# Helm chart: tempro

Deploys tempro on Kubernetes as **one image, one Deployment per role**
(`api`, `realtime`, `worker`, `hub`), each started with `serve --role <role>`,
plus a **migration Job** that runs `tempro migrate` as a `pre-install` /
`pre-upgrade` hook.

Included per role: Deployment (rolling update with `maxUnavailable: 0`),
Service (roles that receive traffic), PodDisruptionBudget, pod anti-affinity
across nodes, `/healthz` liveness and `/readyz` readiness probes, resources,
optional HorizontalPodAutoscaler. Pods run as non-root with a read-only root
filesystem and all capabilities dropped.

## Prerequisites

A Secret with the database URL (the chart never creates secrets):

```sh
kubectl create secret generic tempro-database \
  --from-literal=database-url='postgres://USER:PASSWORD@HOST:5432/tempro'
```

In the official cluster this Secret is managed with SOPS + Flux.

## Install

```sh
helm install tempro ./charts/tempro --namespace tempro --create-namespace
```

Single-node setups (beta, staging) can lower replicas and disable autoscaling
and the PodDisruptionBudgets (with one replica they would block node drains):

```sh
helm install tempro ./charts/tempro \
  --set roles.api.autoscaling.enabled=false \
  --set roles.api.replicas=1 --set roles.realtime.replicas=1 \
  --set roles.worker.replicas=1 --set roles.hub.replicas=1 \
  --set podDisruptionBudget.enabled=false
```

See [values.yaml](values.yaml) for every option.
