#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NS="observability"

echo "==> Prerequisites"
kubectl config current-context
kubectl -n "${NS}" get deploy/prometheus deploy/grafana

echo "==> Object store + Kafka"
kubectl apply -f "${SCRIPT_DIR}/object-store-and-kafka.yaml"
kubectl -n "${NS}" rollout status deploy/mimir-objstore --timeout=300s
kubectl -n "${NS}" rollout status deploy/mimir-kafka --timeout=300s
kubectl -n "${NS}" wait --for=condition=complete job/create-mimir-bucket --timeout=180s

echo "==> Mimir components"
kubectl apply -f "${SCRIPT_DIR}/mimir-stack.yaml"
for w in deploy/mimir-distributor statefulset/mimir-ingester-zone-a statefulset/mimir-ingester-zone-b \
  deploy/mimir-query-scheduler deploy/mimir-query-frontend deploy/mimir-querier \
  statefulset/mimir-store-gateway statefulset/mimir-compactor deploy/mimir-ruler; do
  kubectl -n "${NS}" rollout status "${w}" --timeout=300s
done
kubectl apply -f "${SCRIPT_DIR}/ingress.yaml"

echo "==> Prometheus remote_write + Grafana datasource (step 4 file)"
kubectl apply -f "${SCRIPT_DIR}/../4_observability-grafana-stack/lgtm-observability-stack.yaml"
kubectl -n "${NS}" rollout restart deploy/prometheus deploy/grafana
kubectl -n "${NS}" rollout status deploy/prometheus --timeout=180s
kubectl -n "${NS}" rollout status deploy/grafana --timeout=180s

echo "==> Validate: query tenant 'homelab'"
for _ in $(seq 1 30); do
  out="$(curl -s -H 'X-Scope-OrgID: homelab' -H 'Host: mimir.localhost' \
    'http://127.0.0.1/prometheus/api/v1/query?query=up' || true)"
  case "${out}" in *'"__name__":"up"'*) echo "OK: http://mimir.localhost/prometheus"; exit 0 ;; esac
  sleep 5
done
echo "No data from Mimir yet. Check: kubectl -n ${NS} logs deploy/mimir-distributor"
exit 1
