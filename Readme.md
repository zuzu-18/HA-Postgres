# Healthcare-Grade HA PostgreSQL on GKE

Complete deployment package for migrating from `postgres-prod` to high-availability `postgres-ha-prod` cluster.

## 📦 Package Contents

```
├── PostgreSQL-HA-Deployment-Guide.docx   # Comprehensive deployment guide
├── deploy-postgres-ha.sh                 # Automated deployment script
├── 01-primary-statefulset.yaml           # Primary PostgreSQL deployment
├── 02-replica-statefulset.yaml           # Replica PostgreSQL deployment
├── 03-pgpool-deployment.yaml             # Pgpool-II connection pooler
├── 04-security-resources.yaml            # NetworkPolicy and PDBs
├── 05-backup-cronjob.yaml                # Backup CronJob with WAL-G
└── README.md                             # This file
```

## 🎯 Architecture Overview

```
                         ┌──────────────────────────┐
                         │        GKE Cluster       │
                         │   (Private Nodes Only)   │
                         └─────────────┬────────────┘
                                       │
                                       ▼
                          ┌──────────────────────┐
                          │      Pgpool-II       │
                          │  (Load Balancing)    │
                          └─────────┬────────────┘
                                    │
                    ┌───────────────┴────────────────┐
                    ▼                                ▼
        ┌────────────────────┐           ┌────────────────────┐
        │  Primary Postgres  │◄──────────│  Replica Postgres  │
        │  (Read/Write)      │  Sync Rep │  (Read-Only)       │
        └─────────┬──────────┘           └────────────────────┘
                  │
                  ▼
        Regional PD (CMEK) → GCS Backups (CMEK)
```

## 🔒 Security Features

- ✅ **CMEK Encryption**: Customer-managed keys for all data
- ✅ **TLS/SSL**: Encrypted connections only
- ✅ **NetworkPolicy**: Restricted pod-to-pod communication
- ✅ **Workload Identity**: No service account keys
- ✅ **PodDisruptionBudgets**: High availability during maintenance
- ✅ **RBAC**: Least-privilege access control

## ⚡ High Availability Features

- ✅ **Synchronous Replication**: Zero data loss
- ✅ **Automatic Failover**: Via Pgpool-II health checks
- ✅ **Connection Pooling**: Efficient resource usage
- ✅ **Load Balancing**: Read queries distributed to replica
- ✅ **Regional Persistent Disks**: Zone-redundant storage
- ✅ **Continuous WAL Archiving**: Point-in-time recovery

## 📋 Prerequisites

### Required Tools
```bash
kubectl >= 1.25
gcloud CLI >= 400.0.0
openssl
psql (PostgreSQL client)
```

### GCP Resources
- GKE cluster with Workload Identity enabled
- Cloud KMS key ring and key
- GCS bucket (can be created by script)

### Required Permissions
- Kubernetes cluster admin
- GCP project editor or equivalent
- KMS admin
- Storage admin

## 🚀 Quick Start

### 1. Configuration

Update the configuration variables at the top of `deploy-postgres-ha.sh`:

```bash
export GCP_PROJECT_ID="your-project-id"
export GKE_CLUSTER="your-cluster-name"
export GKE_ZONE="us-central1-a"
export APP_NAMESPACE="your-app-namespace"
export GCS_BUCKET="your-project-postgres-ha-backups"
```

### 2. Deploy Everything

```bash
# Run all phases
./deploy-postgres-ha.sh all
```

This executes all phases:
1. ✅ Environment setup (KMS, GCS, Workload Identity, secrets)
2. ✅ Core PostgreSQL deployment (primary + replica)
3. ✅ Pgpool-II deployment
4. ✅ Security hardening (NetworkPolicy, PDBs)
5. ✅ Backup system setup
6. ✅ Validation tests

**Estimated Time**: 20-30 minutes

### 3. Manual Deployment (Step-by-Step)

For more control, run phases individually:

```bash
# Phase 1: Setup
./deploy-postgres-ha.sh setup

# Phase 2: Core databases
./deploy-postgres-ha.sh core

# Phase 3: Connection pooling
./deploy-postgres-ha.sh pgpool

# Phase 4: Security
./deploy-postgres-ha.sh security

# Phase 5: Backups
./deploy-postgres-ha.sh backup

# Phase 6: Validation
./deploy-postgres-ha.sh test
```

## 📊 Verification

### Check Cluster Status

```bash
# All pods should be Running
kubectl get pods -n postgres-ha-prod

# Expected output:
# NAME                      READY   STATUS    RESTARTS   AGE
# postgres-ha-primary-0     1/1     Running   0          5m
# postgres-ha-replica-0     1/1     Running   0          4m
# pgpool-xxxxxxxxx-xxxxx    1/1     Running   0          3m
# pgpool-xxxxxxxxx-xxxxx    1/1     Running   0          3m
```

### Verify Replication

```bash
# Should show 1 row with state=streaming
kubectl exec -n postgres-ha-prod postgres-ha-primary-0 -- \
  psql -U postgres -c "SELECT * FROM pg_stat_replication;"
```

### Test Connectivity

```bash
# Via Pgpool
kubectl run psql-test --rm -it --restart=Never \
  --image=postgres:16.1-alpine -n postgres-ha-prod -- \
  psql -h pgpool.postgres-ha-prod -U postgres -d healthcaredb
```

## 🔄 Data Migration

### From Existing postgres-prod Cluster

#### Step 1: Backup Current Database

```bash
# Create full dump
kubectl exec -n postgres-prod postgres-0 -- \
  pg_dumpall -U postgres --clean > migration_backup.sql

# Verify size
ls -lh migration_backup.sql

# Upload to GCS for safety
gsutil cp migration_backup.sql \
  gs://YOUR_BUCKET/migration/
```

#### Step 2: Restore to HA Cluster

```bash
# Copy dump to new primary
kubectl cp migration_backup.sql \
  postgres-ha-prod/postgres-ha-primary-0:/tmp/restore.sql

# Restore (may take time depending on size)
kubectl exec -n postgres-ha-prod postgres-ha-primary-0 -- \
  psql -U postgres -f /tmp/restore.sql

# Verify data
kubectl exec -n postgres-ha-prod postgres-ha-primary-0 -- \
  psql -U postgres -c "\l+"
```

#### Step 3: Update Application

Old connection string:
```
postgresql://postgres:PASSWORD@postgres-0.postgres-prod.svc.cluster.local:5432/db
```

New connection string (via Pgpool):
```
postgresql://postgres:PASSWORD@pgpool.postgres-ha-prod.svc.cluster.local:5432/db
```

Update ConfigMap or Secret:
```bash
kubectl edit configmap app-config -n your-app-namespace
```

#### Step 4: Gradual Migration

1. Deploy new app version with new connection string
2. Route 10% traffic to new version
3. Monitor for errors and performance
4. Gradually increase: 25% → 50% → 100%
5. Keep old cluster for 48 hours as fallback

## 🔧 Operational Tasks

### Daily Checks

```bash
# Pod health
kubectl get pods -n postgres-ha-prod

# Replication lag
kubectl exec -n postgres-ha-prod postgres-ha-primary-0 -- \
  psql -U postgres -c "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) as lag_bytes FROM pg_stat_replication;"

# Connection count
kubectl exec -n postgres-ha-prod postgres-ha-primary-0 -- \
  psql -U postgres -c "SELECT count(*) FROM pg_stat_activity;"
```

### Backup Verification

```bash
# List recent backups
gsutil ls -lh gs://YOUR_BUCKET/basebackups/ | tail -5

# Trigger manual backup
kubectl create job --from=cronjob/postgres-backup \
  manual-backup-$(date +%s) -n postgres-ha-prod
```

### Scaling Operations

```bash
# Scale Pgpool replicas
kubectl scale deployment pgpool \
  -n postgres-ha-prod --replicas=3

# Increase PVC size (requires StatefulSet recreation)
kubectl patch pvc data-postgres-ha-primary-0 \
  -n postgres-ha-prod \
  -p '{"spec":{"resources":{"requests":{"storage":"200Gi"}}}}'
```

## 🚨 Troubleshooting

### Replica Not Replicating

```bash
# Check replica logs
kubectl logs -n postgres-ha-prod postgres-ha-replica-0 --tail=100

# Verify replication user exists
kubectl exec -n postgres-ha-prod postgres-ha-primary-0 -- \
  psql -U postgres -c "SELECT usename FROM pg_user WHERE usename='replicator';"

# Check pg_hba.conf allows replication
kubectl exec -n postgres-ha-prod postgres-ha-primary-0 -- \
  cat /etc/postgresql/pg_hba.conf | grep replication
```

### High Replication Lag

```bash
# Check lag in bytes
kubectl exec -n postgres-ha-prod postgres-ha-primary-0 -- \
  psql -U postgres -c \
  "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)/1024/1024 as lag_mb FROM pg_stat_replication;"

# Common causes:
# - Network bandwidth
# - Replica disk I/O
# - Long-running queries on replica
```

### WAL Archive Failures

```bash
# Check primary logs for archive errors
kubectl logs -n postgres-ha-prod postgres-ha-primary-0 | grep -i archive

# Verify GCS access
kubectl exec -n postgres-ha-prod postgres-ha-primary-0 -- \
  gsutil ls gs://YOUR_BUCKET/
```

### Connection Exhaustion

```bash
# Current connections vs max
kubectl exec -n postgres-ha-prod postgres-ha-primary-0 -- \
  psql -U postgres -c \
  "SELECT count(*), (SELECT setting FROM pg_settings WHERE name='max_connections') as max FROM pg_stat_activity;"

# If near limit, check Pgpool is pooling properly
kubectl logs -n postgres-ha-prod -l app=pgpool
```

## 📈 Monitoring Metrics

| Metric | Critical Threshold | Action |
|--------|-------------------|--------|
| Replication Lag | > 10 seconds | Check network/disk I/O |
| Connection Count | > 180 (90% of max) | Review pooling config |
| Disk Usage | > 80% | Increase PVC size |
| CPU Usage | > 80% | Increase resource limits |
| WAL Archive Delay | > 5 minutes | Check GCS connectivity |
| Backup Success | < 100% | Review CronJob logs |

## 🔙 Rollback Procedure

### Immediate Rollback (Within First Hour)

```bash
# 1. Revert application connection string
kubectl patch configmap app-config -n your-app-namespace \
  -p '{"data":{"POSTGRES_HOST":"postgres-0.postgres-prod.svc.cluster.local"}}'

# 2. Rolling restart
kubectl rollout restart deployment your-app -n your-app-namespace

# 3. Verify connections
kubectl logs -n your-app-namespace deployment/your-app | grep postgres
```

### Full Rollback with Data

If data corruption detected:
1. Stop writes to new cluster: `kubectl scale deployment pgpool -n postgres-ha-prod --replicas=0`
2. Restore old cluster from last good backup
3. Resume operations on postgres-prod
4. Investigate root cause

## 📚 Additional Resources

- **Deployment Guide**: Complete 50+ page guide in `PostgreSQL-HA-Deployment-Guide.docx`
- **Appendices**: Troubleshooting, security checklist, timeline
- **YAML Manifests**: All 5 deployment files ready to use

## ⚠️ Important Notes

### WAL-G Custom Image

The provided deployment uses standard PostgreSQL Alpine image. For full backup functionality with WAL-G:

1. Build custom image:
```dockerfile
FROM postgres:16.1-alpine
RUN apk add --no-cache curl tar && \
    curl -L https://github.com/wal-g/wal-g/releases/download/v3.0.0/wal-g-pg-ubuntu-20.04-amd64.tar.gz \
    | tar -xz -C /usr/local/bin && \
    chmod +x /usr/local/bin/wal-g
```

2. Build and push:
```bash
docker build -t gcr.io/YOUR_PROJECT/postgres-walg:16.1 .
docker push gcr.io/YOUR_PROJECT/postgres-walg:16.1
```

3. Update image references in YAML files

### Network Policy

Update `APP_NAMESPACE` in `04-security-resources.yaml` with your actual application namespace before deploying.

### Storage Class

Manifests use `regional-ssd` StorageClass. If using different storage:
- Update `storageClassName` in both StatefulSet manifests
- Ensure CMEK encryption is enabled on your StorageClass

## 🤝 Support

For issues during deployment:
1. Check pod logs: `kubectl logs -n postgres-ha-prod <pod-name>`
2. Review events: `kubectl get events -n postgres-ha-prod --sort-by='.lastTimestamp'`
3. Consult deployment guide troubleshooting section
4. Contact your DevOps team

## 📝 License

Deployment manifests and scripts are provided as-is for your organization's use.

---

**Current State of postgres-prod:**
```
NAME                                 READY   STATUS      RESTARTS   AGE
postgres-0                           1/1     Running     0          34d
postgres-backup-all-29514540-hrxx5   0/1     Completed   0          152m
postgres-backup-all-29514600-fs9wz   0/1     Completed   0          92m
postgres-backup-all-29514660-4wm7d   0/1     Completed   0          32m
```

**Target: postgres-ha-prod with Primary + Replica + Pgpool for zero-downtime operations**

Good luck with your migration! 🚀