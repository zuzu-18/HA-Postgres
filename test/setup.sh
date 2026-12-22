#!/usr/bin/env bash
# Installs the operator and the manifests from cloudnativepg/ on a test cluster.
# Changed for the test: smaller resources, default disks, and no Cloud Storage backups.
set -euo pipefail
cd "$(dirname "$0")/.."

kubectl apply --server-side -f https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.31.0/cnpg-1.31.0.yaml > /dev/null
kubectl rollout status -n cnpg-system deploy/cnpg-controller-manager --timeout=180s

kubectl apply -f cloudnativepg/00-namespace.yaml
kubectl create namespace app

yq '
  del(.spec.plugins) | del(.spec.serviceAccountTemplate) |
  del(.spec.storage.storageClass) | del(.spec.walStorage.storageClass) |
  .spec.storage.size = "2Gi" | .spec.walStorage.size = "2Gi" |
  .spec.resources = {"requests": {"cpu": "250m", "memory": "768Mi"}, "limits": {"memory": "768Mi"}} |
  .spec.postgresql.parameters.shared_buffers = "192MB"
' cloudnativepg/02-cluster.yaml > /tmp/cluster.yaml
# The operator's webhook can need a few seconds after the rollout.
for _ in $(seq 12); do kubectl apply -f /tmp/cluster.yaml && break; sleep 5; done
kubectl wait -n postgres-ha --for=condition=Ready cluster/pg --timeout=600s

kubectl apply -f cloudnativepg/04-pooler.yaml
sed 's/YOUR_APP_NAMESPACE/app/' cloudnativepg/05-network-policy.yaml | kubectl apply -f -
kubectl wait -n postgres-ha --for=create deploy/pg-pooler-rw --timeout=60s
kubectl rollout status -n postgres-ha deploy/pg-pooler-rw --timeout=180s
kubectl get pods -n postgres-ha -o wide
