# Highly available PostgreSQL on GKE

PostgreSQL on Kubernetes with automatic failover, synchronous replication, connection pooling and point-in-time recovery, using the [CloudNativePG](https://cloudnative-pg.io) operator.

[![Failover test](https://github.com/zuzu-18/HA-Postgres/actions/workflows/failover-test.yml/badge.svg?branch=main)](https://github.com/zuzu-18/HA-Postgres/actions/workflows/failover-test.yml)

## Tested by killing the primary

GitHub Actions starts a four-node Kubernetes cluster, installs these manifests, writes to the database without stopping, and then kills the primary. Result on 23 December 2026:

| Check | Result |
|---|---|
| Longest gap between confirmed writes | 5.1 seconds |
| Confirmed writes lost | 0 of 158 |
| Instances ready at the end | 3 of 3 |

The test runs every week and after each change. The latest numbers are in the summary of the [latest run](https://github.com/zuzu-18/HA-Postgres/actions/workflows/failover-test.yml).

**Not covered by the test:** Cloud Storage backups, point-in-time restore, and GKE itself. The test uses smaller resources and local disks. Do a [restore](#restore-to-a-point-in-time) on your own cluster before relying on it.

## What's here

| Path | What it is |
|---|---|
| [`cloudnativepg/`](cloudnativepg/) | The recommended setup, described below |
| [`test/`](test/) | The failover test |
| `01-` to `05-*.yaml` | An earlier version built by hand with StatefulSets and Pgpool. Kept for reference; see [its limits](#the-earlier-manual-version) |

## How it works

```
 application
      |
      v
 PgBouncer (pg-pooler-rw, 2 pods)
      |
      v
  primary  ----- synchronous replication ----->  standby 1, standby 2
      |
      v
 Cloud Storage: WAL archive + daily base backup, kept 7 days
```

| If this happens | What the setup does |
|---|---|
| The primary fails | The operator promotes a standby, and the pooler follows the new primary |
| A node is lost | At most one instance is affected, because no two share a node |
| The primary fails right after a commit | At least one standby already has that commit. A standby is promoted only if it is known to hold every confirmed commit |
| No standby is available | Writes pause rather than risk losing data. Set `dataDurability: preferred` in `02-cluster.yaml` to choose the opposite |
| Someone deletes data by mistake | Restore into a new cluster, to any moment covered by the backups |

## Requirements

| Component | Version |
|---|---|
| CloudNativePG operator | 1.31.0 |
| Barman Cloud plugin (backups) | 0.16.0 |
| cert-manager (needed by the plugin) | 1.22.0 |
| PostgreSQL | 16 |

You also need a GKE cluster with Workload Identity and at least three nodes, and a Cloud Storage bucket. The disks use GKE's `premium-rwo` storage class. For the network policies to take effect, the cluster must enforce them, for example with Dataplane V2.

## Install

**1. Install the operator, cert-manager and the backup plugin**

```bash
kubectl apply --server-side -f https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.31.0/cnpg-1.31.0.yaml
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.22.0/cert-manager.yaml
kubectl rollout status -n cnpg-system deploy/cnpg-controller-manager
kubectl rollout status -n cert-manager deploy/cert-manager-webhook

kubectl apply -f https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v0.16.0/manifest.yaml
kubectl rollout status -n cnpg-system deploy/barman-cloud
```

**2. Let the database write to the bucket, without a key file**

```bash
export PROJECT_ID=your-project-id
export BUCKET=your-bucket
export GSA=pg-backups@$PROJECT_ID.iam.gserviceaccount.com

gcloud iam service-accounts create pg-backups --project "$PROJECT_ID"

for role in roles/storage.objectAdmin roles/storage.legacyBucketReader; do
  gcloud storage buckets add-iam-policy-binding "gs://$BUCKET" \
    --member "serviceAccount:$GSA" --role "$role"
done

# "pg" is the live cluster, "pg-restore" is used for restores
for ksa in pg pg-restore; do
  gcloud iam service-accounts add-iam-policy-binding "$GSA" --project "$PROJECT_ID" \
    --role roles/iam.workloadIdentityUser \
    --member "serviceAccount:$PROJECT_ID.svc.id.goog[postgres-ha/$ksa]"
done
```

**3. Fill in the placeholders**

| Placeholder | Files |
|---|---|
| `YOUR_BUCKET` | `01-object-store.yaml` |
| `YOUR_PROJECT_ID` | `02-cluster.yaml`, `restore/pitr-cluster.yaml` |
| `YOUR_APP_NAMESPACE` | `05-network-policy.yaml` |

**4. Create the cluster**

```bash
kubectl apply -f cloudnativepg/
kubectl wait -n postgres-ha --for=condition=Ready cluster/pg --timeout=15m
kubectl get cluster,pods,backups -n postgres-ha
```

`kubectl apply -f` does not go into subfolders, so this does not start a restore.

## Connect

The operator creates a user, a password and a connection string in the `pg-app` secret:

```bash
kubectl get secret pg-app -n postgres-ha -o jsonpath='{.data.password}' | base64 -d
```

| Host | Use |
|---|---|
| `pg-pooler-rw.postgres-ha:5432` | Applications |
| `pg-rw.postgres-ha:5432` | Direct to the primary |
| `pg-ro.postgres-ha:5432` | Direct to the standbys, read-only |

The network policy lets applications reach only the pooler. The connection string in the secret points to `pg-rw`, so change the host to `pg-pooler-rw`.

## Test the failover

Watch the cluster in one terminal:

```bash
kubectl get cluster pg -n postgres-ha -w
```

Delete the primary in another:

```bash
PRIMARY=$(kubectl get cluster pg -n postgres-ha -o jsonpath='{.status.currentPrimary}')
echo "Deleting $PRIMARY"
kubectl delete pod "$PRIMARY" -n postgres-ha --grace-period=1
```

A different instance should become the primary, and the deleted one should rejoin as a standby. To measure the interruption, run a small write every second through the pooler while you do this.

## Restore to a point in time

Set `targetTime` in `cloudnativepg/restore/pitr-cluster.yaml`, then:

```bash
kubectl apply -f cloudnativepg/restore/pitr-cluster.yaml
kubectl wait -n postgres-ha --for=condition=Ready cluster/pg-restore --timeout=30m
```

This creates a separate cluster named `pg-restore` and leaves the original running. Check the data there before moving anything to it.

## Move an existing database in

Stop writes to the old database first, so nothing is missed.

```bash
pg_dump -Fc --no-owner --no-acl -h OLD_HOST -U OLD_USER -d OLD_DB -f app.dump

kubectl port-forward -n postgres-ha svc/pg-rw 5433:5432 &
pg_restore --no-owner --no-acl -h localhost -p 5433 -U app -d app app.dump
```

Compare row counts on both sides before you switch the application. Keep the old database until you are sure.

## The earlier manual version

The numbered files in the root folder run one primary, one read replica and Pgpool-II, which shares reads between them. They are not a full high-availability setup:

- **No automatic failover.** Pgpool's `failover_command` is empty, so nothing promotes the replica.
- **Synchronous replication is not set up.** Nothing in these files turns it on, so the latest commits could be lost if the primary fails.
- **It will not start as it is.** The files expect a `postgres-ha-config` ConfigMap, credentials, TLS certificates and a service account that are not in this repository.
- **Backups need a custom image.** The backup job calls WAL-G, which the stock PostgreSQL image does not include.

These gaps are the reason for the CloudNativePG version.
