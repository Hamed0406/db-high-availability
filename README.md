# PostgreSQL High Availability — POC Tutorial

A step-by-step proof of concept for PostgreSQL HA using **Patroni**, **etcd**, and **HAProxy** — all running locally in Docker Compose.

---

## Architecture

```
                    ┌─────────────────────────────────────────┐
                    │             HAProxy :7000 (stats)        │
                    └─────────────────────────────────────────┘

  Application writes          Application reads
        │                            │
        ▼                            ▼
  HAProxy :5000              HAProxy :5001
  (write endpoint)           (read endpoint — round-robin)
        │                        │       │
        │           ┌────────────┘       └────────────┐
        ▼           ▼                                 ▼
  ┌──────────┐  ┌──────────┐                  ┌──────────┐
  │ patroni1 │  │ patroni2 │                  │ patroni3 │
  │ PRIMARY  │  │ replica  │                  │ replica  │
  └────┬─────┘  └────┬─────┘                  └────┬─────┘
       │              │  streaming replication       │
       └──────────────┴──────────────────────────────┘
                            │
                       ┌────▼────┐
                       │  etcd   │  ← leader election & cluster state
                       └─────────┘
```

**Components:**

| Component | Role |
|-----------|------|
| **etcd** | Distributed store for cluster state and leader election |
| **Patroni** | HA agent running alongside each PostgreSQL node; manages promotion/demotion |
| **HAProxy** | Routes writes to the current primary, reads to replicas |

**Ports exposed to host:**

| Port | What |
|------|------|
| `5000` | Write endpoint → always the current primary |
| `5001` | Read endpoint → round-robins across replicas |
| `5432` | Direct access to patroni1 |
| `5433` | Direct access to patroni2 |
| `5434` | Direct access to patroni3 |
| `8008/8009/8010` | Patroni REST API for each node |
| `7000` | HAProxy stats dashboard |

---

## Prerequisites

- Docker Engine ≥ 24
- Docker Compose plugin (`docker compose version`)
- `psql` client (`apt install postgresql-client` or `brew install libpq`)

---

## Step 1 — Start the cluster

```bash
docker compose up --build -d
```

First run downloads images and builds the Patroni image (~2–3 min).

Watch the cluster come up:

```bash
docker compose logs -f patroni1 patroni2 patroni3
```

Look for `patroni1` logging `promoted self to leader` and the others logging `following a leader`.

---

## Step 2 — Verify the cluster

```bash
./scripts/cluster-status.sh
```

You'll see each node's role (`master` / `replica`) and replication state. Also open the HAProxy stats dashboard at `http://localhost:7000` — the **primary** backend will show one green server, the **replicas** backend will show two.

Alternatively, query Patroni REST API directly:

```bash
# Which node is primary?
curl -s http://localhost:8008/master   # 200 = yes
curl -s http://localhost:8009/master   # 503 = no
curl -s http://localhost:8009/replica  # 200 = yes
```

---

## Step 3 — Test writes (always go to primary)

```bash
./scripts/test-write.sh
```

This connects to `localhost:5000` (the HAProxy write endpoint) and inserts a row. Run it several times — notice the same node always answers because HAProxy uses the Patroni REST API (`GET /master`) to pin writes to the current primary.

---

## Step 4 — Test read scaling (round-robin across replicas)

```bash
./scripts/test-reads.sh
```

This fires 6 queries to `localhost:5001` (the HAProxy read endpoint). You'll see alternating node IPs — each query lands on a different replica.

> **Why separate read/write ports?**  
> This is the standard pattern for read scaling: application writes always go to `:5000`, reporting/analytics queries go to `:5001` and are spread across replicas without touching the primary.

---

## Step 5 — Test automatic failover

This is the core HA demo. The script kills the current primary and waits for Patroni to elect a new one.

```bash
./scripts/test-failover.sh
```

What happens internally:

1. Patroni on the surviving nodes notices the primary is gone (TTL expires, ~30s).
2. etcd arbitrates: the node with the most up-to-date WAL wins the leader lock.
3. Winner promotes itself (`pg_promote()`).
4. Other replicas repoint their streaming replication to the new primary.
5. HAProxy's health checks (`GET /master`) detect the change on the next poll — new primary gets green, old one goes grey.

After the script completes, restart the killed node to rejoin as a replica:

```bash
docker compose start patroni1   # (or whichever was killed)
```

Patroni will automatically clone the new primary using `pg_basebackup` and start streaming.

---

## Step 6 — Observe with HAProxy stats

Open `http://localhost:7000` while running the failover script. You'll see:

- `backend primary`: exactly **one** server goes green — the current leader.
- `backend replicas`: the killed node goes red; surviving replicas stay green.
- After restart: the rejoined node goes green in the replicas backend.

---

## Tear down

```bash
docker compose down -v   # -v removes volumes (wipes all data)
```

---

## Key concepts explained

### Why etcd?

Patroni needs a distributed "brain" to answer: *"who is the current leader?"* without a split-brain. etcd provides a strongly consistent key-value store with a TTL-based lease. If the primary stops renewing its lease, the lease expires and a replica can safely take over.

### Why HAProxy?

PostgreSQL itself doesn't know your application's address. HAProxy polls Patroni's REST API every 3s. When a node becomes primary it returns `200` on `GET /master`; replicas return `200` on `GET /replica`. HAProxy automatically re-routes traffic with no application changes required.

### What is `pg_rewind`?

When a failed primary comes back up, its WAL timeline has diverged. `pg_rewind` efficiently rewinds it to the new timeline without a full `pg_basebackup`. Enabled in `patroni.yml` via `use_pg_rewind: true`.

---

## File structure

```
.
├── docker-compose.yml        # Orchestrates all services
├── patroni/
│   ├── Dockerfile            # postgres:15 + patroni[etcd3]
│   ├── patroni.yml           # Patroni config template (env vars substituted at runtime)
│   └── entrypoint.sh         # Fixes /data/patroni permissions, starts patroni as postgres user
├── haproxy/
│   └── haproxy.cfg           # Write backend (:5000), read backend (:5001), stats (:7000)
└── scripts/
    ├── cluster-status.sh     # Show role of each node
    ├── test-write.sh         # Insert via write endpoint
    ├── test-reads.sh         # Read from read endpoint (shows round-robin)
    └── test-failover.sh      # Kill primary, watch election, verify writes resume
```
