#!/usr/bin/env bash
# Writes through the pooler, kills the primary, then checks the recovery.
# Fails if no standby takes over, a confirmed write is missing, or the cluster does not heal.
set -euo pipefail
NS=postgres-ha
IMAGE=$(kubectl get cluster pg -n $NS -o jsonpath='{.spec.imageName}')
PASSWORD=$(kubectl get secret pg-app -n $NS -o jsonpath='{.data.password}' | base64 -d)
primary() { kubectl get cluster pg -n $NS -o jsonpath='{.status.currentPrimary}'; }
sql() { kubectl exec -n $NS "$(primary)" -c postgres -- psql -d app -qAtc "$1"; }
confirmed() { kubectl logs -n app writer | awk '$2 == "ok"' ; }

OLD=$(primary)
sql "CREATE TABLE probe (id bigint PRIMARY KEY); ALTER TABLE probe OWNER TO app;"
kubectl create secret generic db -n app --from-literal=PGPASSWORD="$PASSWORD"

kubectl apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: writer
  namespace: app
spec:
  restartPolicy: Never
  containers:
    - name: writer
      image: $IMAGE
      env:
        - {name: PGHOST, value: pg-pooler-rw.$NS}
        - {name: PGUSER, value: app}
        - {name: PGDATABASE, value: app}
        - {name: PGCONNECT_TIMEOUT, value: "2"}
      envFrom:
        - secretRef: {name: db}
      command:
        - bash
        - -c
        - |
          i=0
          while true; do
            i=\$((i+1))
            if timeout 3 psql -qAtc "INSERT INTO probe VALUES (\$i)" >/dev/null 2>&1; then s=ok; else s=fail; fi
            echo "\$(date +%s%3N) \$s \$i"
            sleep 0.1
          done
YAML
kubectl wait -n app --for=condition=Ready pod/writer --timeout=120s
sleep 15
[ "$(confirmed | wc -l)" -ge 20 ] || { echo "Writes are not working before the test"; kubectl logs -n app writer | tail; exit 1; }

echo "Killing the primary, $OLD"
KILLED=$(date +%s%3N)
kubectl delete pod "$OLD" -n $NS --grace-period=0 --force

for _ in $(seq 120); do NEW=$(primary); [ "$NEW" != "$OLD" ] && break; sleep 1; done
[ "$NEW" != "$OLD" ] || { echo "No standby was promoted within 2 minutes"; exit 1; }
echo "New primary: $NEW"

for _ in $(seq 60); do
  LAST=$(confirmed | tail -1 | cut -d' ' -f1)
  [ "$LAST" -gt $((KILLED + 1000)) ] && [ "$(confirmed | awk -v k="$KILLED" '$1 > k + 1000' | wc -l)" -ge 50 ] && break
  sleep 2
done
kubectl wait -n $NS --for=condition=Ready cluster/pg --timeout=300s
READY=$(kubectl get cluster pg -n $NS -o jsonpath='{.status.readyInstances}')

confirmed | cut -d' ' -f3 | sort > /tmp/confirmed
sql "SELECT id FROM probe" | sort > /tmp/stored
LOST=$(comm -23 /tmp/confirmed /tmp/stored | wc -l)
TOTAL=$(wc -l < /tmp/confirmed)
# Longest time between two confirmed writes: what an application would notice.
GAP=$(confirmed | awk 'NR > 1 && $1 - p > g { g = $1 - p } { p = $1 } END { printf "%.1f", g / 1000 }')
AFTER=$(confirmed | awk -v k="$KILLED" '$1 > k + 1000' | wc -l)

cat <<MD | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
## PostgreSQL failover test

| Check | Result |
|---|---|
| Primary killed | $OLD |
| Promoted | $NEW |
| Longest gap between confirmed writes | $GAP seconds |
| Confirmed writes | $TOTAL |
| Confirmed writes lost | $LOST |
| Instances ready at the end | $READY of 3 |
MD
[ "$LOST" -eq 0 ] && [ "$READY" -eq 3 ] && [ "$AFTER" -ge 50 ]
