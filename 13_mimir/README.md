# Step 13: Grafana Mimir

Grafana Mimir 3.2.6 as a long-term, multi-tenant `remote_write` target for step 4's Prometheus. Runs in ingest storage mode (Kafka between writes and reads) with one pod per component. Background on how it works: [../docs/mimir-notes.md](../docs/mimir-notes.md).

```
Prometheus --remote_write--> distributor --> Kafka --> ingester zone a + b --> blocks --> SeaweedFS (S3)
Grafana --> query-frontend --> query-scheduler <-- querier --> ingesters (recent) + store-gateway (old)
                                                               compactor, ruler run in the background
```

## What is deployed

All in namespace `observability`. Mimir components share one image (`grafana/mimir:3.2.6`) and one config; only `-target` differs.

| Pod | Kind | Role | Storage |
| :--- | :--- | :--- | :--- |
| `mimir-distributor` | Deployment | Validates writes, applies tenant limits, writes to a Kafka partition | none |
| `mimir-ingester-zone-a`, `-zone-b` | StatefulSet (1 each) | Read partition 0 from Kafka, serve recent data, upload blocks | 1Gi PVC each |
| `mimir-query-frontend` | Deployment | Splits, shards and caches queries | none |
| `mimir-query-scheduler` | Deployment | Query queue | none |
| `mimir-querier` | Deployment | Runs PromQL over ingesters and store-gateway | none |
| `mimir-store-gateway` | StatefulSet | Serves old blocks from the bucket | emptyDir |
| `mimir-compactor` | StatefulSet | Merges and deduplicates blocks, applies retention | emptyDir |
| `mimir-ruler` | Deployment | Evaluates recording and alerting rules | none |
| `mimir-kafka` | Deployment | Single-node KRaft Kafka (`apache/kafka:3.8.0`), topic `mimir-ingest` | emptyDir |
| `mimir-objstore` | Deployment | SeaweedFS S3 (`chrislusf/seaweedfs:4.48`), bucket `mimir-blocks` | 2Gi PVC |

Not deployed: memcached, Alertmanager, HA tracker, block-builder.

## Config used

Set in [mimir-stack.yaml](mimir-stack.yaml) (ConfigMap `mimir-config`).

| Setting | Value | Why |
| :--- | :--- | :--- |
| `ingest_storage.enabled` | `true`, topic `mimir-ingest`, 1 partition | Kafka-based architecture, preferred since Mimir 3.0 |
| `multitenancy_enabled` | `true` | Every request needs `X-Scope-OrgID`. Prometheus writes as tenant `homelab` |
| Ingester zones | `zone-a` and `zone-b`, both consume partition 0 | Either can answer queries, so one can restart |
| `blocks_storage.tsdb.block_ranges_period` | `10m` (default 2h) | Blocks reach the bucket in minutes |
| `blocks_storage.tsdb.ship_interval` | `1m` | Upload new blocks quickly |
| `blocks_storage.bucket_store.sync_interval` | `1m` (default 15m) | Store-gateway sees new blocks quickly |
| `querier.query_store_after` | `15m` (default 12h) | Older data comes from the bucket |
| `limits.query_ingesters_within` | `30m` (default 13h) | Matches the short ingester retention |
| `limits.compactor_blocks_retention_period` | `7d` | Per-tenant retention in the bucket |
| `store_gateway` / ingester ring replication | `1` | Single replica lab |
| `ruler_storage` | `local`, rules from ConfigMap `mimir-rules` | One recording and one alerting rule for tenant `homelab` |
| `query_scheduler.service_discovery_mode` | `ring` | No scheduler address to configure |
| Ring membership | memberlist via headless Service `mimir-memberlist` | No etcd or Consul |

Kafka runs with `message.max.bytes=16000000` because Mimir records can reach about 15 MB.

## Changes to step 4

Applied by `deploy-mimir.sh` to [../4_observability-grafana-stack/lgtm-observability-stack.yaml](../4_observability-grafana-stack/lgtm-observability-stack.yaml):

- a second `remote_write` entry to `mimir-distributor:8080/api/v1/push` with header `X-Scope-OrgID: homelab`
- a Grafana datasource `Mimir` (type `prometheus`) pointing at `mimir-query-frontend:8080/prometheus` with the same header

Prometheus is restarted, so its local data is lost.

## Prerequisites

- Steps 1, 3 (ingress-nginx) and 4 (observability stack)
- About 3 GiB free cluster memory

## Run

```bash
./deploy-mimir.sh
```

## Validate

```bash
kubectl -n observability get pods | grep mimir
curl -s -H 'X-Scope-OrgID: homelab' 'http://mimir.localhost/prometheus/api/v1/query?query=count(up)'
curl -s 'http://mimir.localhost/prometheus/api/v1/query?query=up'
curl -s -H 'X-Scope-OrgID: homelab' http://mimir.localhost/prometheus/api/v1/rules
```

- First query returns a value (7 in this lab)
- Second returns `no org id` (HTTP 401); a different tenant name returns an empty result
- Third lists group `homelab` with both rules
- Partition ring: http://mimir.localhost/ingester/partition-ring (both ingesters own partition 0)
- Grafana: http://grafana.localhost/ , Explore, datasource **Mimir**

Blocks in the bucket (the first appears after about 15 minutes, with the shortened timings):

```bash
kubectl -n observability exec deploy/mimir-objstore -- sh -c 'echo "fs.ls /buckets/mimir-blocks/homelab/" | weed shell'
```

Restart an ingester and keep querying. Results should stay correct:

```bash
kubectl -n observability delete pod mimir-ingester-zone-a-0
```

## What we observed

- **Ingesters need persistent disks.** On `emptyDir`, a restarted ingester resumed Kafka from its committed offset but had lost earlier data. The same query returned full or partial results depending on which zone answered, always HTTP 200. With PVCs, 25 of 25 queries were correct during a restart and counts matched Prometheus.
- **SeaweedFS slots.** With `-volume.max=20` the bucket stopped accepting uploads after about 6 days (`Not enough data nodes found`). Now 200 slots of 64 MB (100 also filled after about 8 days), with a 1280Mi memory limit (768Mi was OOMKilled).
- **Mac sleep.** Ring heartbeats go stale and queries may hang or return 500 for a few minutes after wake. Restart the Mimir pods if they do not recover.
- **Prometheus disk.** Step 4's Prometheus uses a 2Gi memory-backed volume that eventually fills, after which nothing is scraped. Restart Prometheus to clear it.

## Limitations

- No authentication. Mimir trusts the tenant header, so any client can use any tenant.
- Static S3 credentials in manifests, plaintext Kafka.
- Single Kafka broker on `emptyDir`; unread samples are lost if it restarts.
- One replica of distributor, querier, store-gateway and compactor.
- No Alertmanager: the alert rule evaluates but notifies nobody.
- Hand-written manifests for visibility. Use the `mimir-distributed` Helm chart for real clusters.

## Cleanup

```bash
./uninstall-mimir.sh
```

Deletes all Mimir data. Step 4's file keeps the `remote_write` entry and datasource; remove both and re-apply for a full revert.
