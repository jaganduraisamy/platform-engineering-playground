# Mimir: what it actually solves and how

Notes behind [../13_mimir/](../13_mimir/). Sources (read at tag `mimir-3.2.6`): [architecture](https://grafana.com/docs/mimir/latest/get-started/about-grafana-mimir-architecture/), [ingest storage](https://grafana.com/docs/mimir/latest/get-started/about-grafana-mimir-architecture/about-ingest-storage-architecture/), [components](https://grafana.com/docs/mimir/latest/references/architecture/components/), [Kafka backend](https://grafana.com/docs/mimir/latest/configure/configure-kafka-backend/).

Grafana Mimir is an AGPLv3, horizontally scalable, multi-tenant metrics backend. Prometheus sends samples with `remote_write`, Grafana reads them with PromQL. It grew out of Cortex.

## The three Prometheus limits, and Mimir's answer

| Problem | Mimir's fix |
| :--- | :--- |
| Retention bounded by local disk | Samples end up as TSDB blocks in object storage; retention is set per tenant |
| No cross-cluster view | Every Prometheus writes to one Mimir tenant; one query sees all of them |
| HA means duplicate data | Distributor HA tracker keeps one Prometheus replica (`cluster` and `__replica__` labels), off by default |

## Core idea

Split every job into its own component, keep durable data outside them (Kafka for the newest samples, object storage for blocks), and put a tenant ID on every request. All components are one binary; `-target` picks the role.

## Write path

```
Prometheus --remote_write--> distributor --> Kafka partition --> ingester --> TSDB block --> object storage
```

1. **Distributor** validates samples, applies the tenant's limits and hashes each series to one Kafka partition.
2. **Kafka** persists the write (and replicates it, with more than one broker). Only then does Prometheus get its success reply.
3. **Ingester** owns one partition and consumes it. It keeps recent data in memory plus a write-ahead log (WAL), makes it queryable, and every 2 hours by default writes a TSDB block and uploads it.

The write path ends at Kafka. A slow query or a restarting ingester does not block ingestion.

## Read path

```
Grafana --> query-frontend --> query-scheduler <-- querier --> ingester (recent)
                                                          \--> store-gateway --> object storage (old)
```

- **Query-frontend** splits long queries by time, shards them, and caches results.
- **Query-scheduler** holds the queue that queriers pull from.
- **Querier** runs the PromQL and merges recent data with historical data.
- **Store-gateway** finds blocks through the bucket index, keeps small index-headers on local disk and fetches chunks from the bucket as needed.

## Background

- **Compactor** merges blocks for the same time range, removes duplicate samples, writes the per-tenant bucket index and deletes blocks past retention. Large tenants use split-and-merge to get past TSDB index size limits.
- **Ruler** evaluates recording and alerting rules per tenant.
- **Alertmanager**, **overrides-exporter** and memcached caches are optional and not in this lab.

## Rings

Components find each other through hash rings shared over memberlist gossip, so there is no etcd or Consul to run. Ingest storage adds a **partition ring**: ingester `...-0` owns partition 0, `...-1` owns partition 1. Ingesters in different zones with the same number consume the same partition, and a querier needs only one of them.

## Classic vs ingest storage

Before 3.0, distributors wrote each series to 3 ingesters and needed 2 to answer. That classic design is still supported but is set to be deprecated. Ingest storage replaces that replication with Kafka and is the preferred design. The cost is running Kafka.

## How it differs from Thanos and VictoriaMetrics

| | Thanos | VictoriaMetrics | Mimir |
| :--- | :--- | :--- | :--- |
| Shape | Adds components around Prometheus | Separate database | Central multi-tenant platform |
| Long-term storage | Object storage, Prometheus blocks | Local disk, own format | Object storage, TSDB blocks |
| Newest data | In Prometheus | In vmstorage | In Kafka and ingesters |
| Multi-tenancy | Label based | Tenant in URL (cluster) | Tenant header, per-tenant limits |
| Downsampling | Yes | Enterprise | No |
| License | Apache 2.0 | Apache 2.0 | AGPLv3 |
| Extra systems | Object storage | None | Object storage, Kafka |

## Found in the lab, worth knowing

Ingesters first ran on `emptyDir`. Each ingester commits its Kafka read position, so after a restart it resumed from that position while its local data was gone. Both zones stayed eligible to answer, so the same query returned a full or a partial result depending on which one replied: HTTP 200, no warning. With a persistent volume the ingester replays its WAL, then resumes, and results matched Prometheus exactly. Give ingesters persistent disks.
