#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

kubectl delete -f "${SCRIPT_DIR}/ingress.yaml" --ignore-not-found
kubectl delete -f "${SCRIPT_DIR}/mimir-stack.yaml" --ignore-not-found
kubectl -n observability delete pvc data-mimir-ingester-zone-a-0 data-mimir-ingester-zone-b-0 --ignore-not-found
kubectl delete -f "${SCRIPT_DIR}/object-store-and-kafka.yaml" --ignore-not-found

echo "Step 4's file still has the Mimir remote_write entry and Grafana datasource."
echo "Prometheus only logs failed sends. Remove both and re-apply for a full revert."
