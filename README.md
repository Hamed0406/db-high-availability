# PostgreSQL High Availability — POC Tutorial

A proof of concept for PostgreSQL HA using **Patroni**, **etcd**, and **HAProxy** — with a full browser-based dashboard. Everything runs in Docker Compose.

---

## Architecture

```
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
                            │
                    ┌───────▼───────┐
                    │  Web Dashboard │  :3000
                    └───────────────┘
```

| Component | Role |
|-----------|------|
| **etcd** | Distributed store; holds the leader lease — if the primary stops renewing it, a replica takes over |
| **Patroni** | HA agent on every node; manages promotion, demotion, and streaming replication |
| **HAProxy** | Polls Patroni REST API (`GET /master`) every 1s; routes writes to the current primary, reads round-robin to replicas |
| **Web UI** | Node.js dashboard on `:3000`; all demo scenarios run from the browser |

---

## Prerequisites

- Docker Engine ≥ 24
- Docker Compose plugin (`docker compose version`)

No `psql` needed — all interactions go through the web dashboard.

---

## Quick start

```bash
docker compose up --build -d
```

First run builds the Patroni and UI images (~2–3 min). Then open:

**http://localhost:3000** — main dashboard

Wait ~30s for the cluster to elect a primary. The health pill in the top-right will change from "Connecting…" to **"Healthy · Primary: patroni1"**.

---

## Dashboard walkthrough

### Node cards (left panel)

Three cards update every 3 seconds showing the current role of each node:

- **★ Primary** (green border) — the node currently accepting writes
- **Replica** (default) — streaming from the primary
- **Down** (red border) + `↺ Restart` button — container is stopped

### Actions

| Button | What it demonstrates |
|--------|----------------------|
| **Write Test** | Inserts 3 rows via HAProxy `:5000` — always lands on the current primary |
| **Read Scaling** | 6 queries via HAProxy `:5001` — IPs alternate between replicas, proving round-robin |
| **⚡ Trigger Failover** | Stops the current primary; Patroni elects a new one in ~5–10s; HAProxy re-routes automatically |
| **▶ Continuous Writes** | 1 write/sec with live ok/failed counter; trigger a failover mid-stream to see the gap and `✦ RECOVERED` message |
| **↺ Restart All Stopped Nodes** | Appears when any node is down; one click rejoins them as replicas |

### Activity log (right panel)

Timestamped, colour-coded stream of every write, read, failover event, and recovery.

### Recent Writes table

Last 10 rows of `ha_test` — auto-refreshes every 4s. During continuous writes you can watch IDs increment and node IPs change after a failover.

---

## Scenario guide

### Scenario 1 — Write always goes to primary

1. Click **Write Test**
2. All rows show the same IP — the current primary
3. Trigger a failover, then write again — same pattern, different IP

### Scenario 2 — Read scaling

1. Make sure all 3 nodes are up (check node cards)
2. Click **Read Scaling**
3. 6 queries alternate across the 2 replicas

> If all 6 go to the same IP, one replica isn't healthy yet. Wait 10s and retry.

### Scenario 3 — Automatic failover (the main demo)

1. Click **▶ Continuous Writes** to start the 1/sec write loop
2. Click **⚡ Trigger Failover** — confirm the dialog
3. Watch in the log:
   - Writes fail for ~3–5 seconds (HAProxy detects the dead primary in ≤2s, new primary rises in 1s)
   - `✦ RECOVERED after Xs gap` appears when the new primary starts serving writes
4. Node cards flip: the killed node goes red, a different node gets ★ Primary
5. After the 60s cooldown, click **↺ Restart All Stopped Nodes** to rejoin the old primary as a replica

### Scenario 4 — Node rejoin

After a failover the stopped node shows `↺ Restart`. Click it — Patroni runs `pg_basebackup` from the new primary, the node rejoins as a replica, and the node card turns back to blue within ~30s.

---

## Recovery — if the cluster shows "Cluster down"

This happens when multiple failovers were triggered back-to-back, leaving 2+ nodes stopped.

```bash
# Start any stopped containers
docker compose up -d

# Or full clean restart (loses in-memory state, not volume data)
docker compose restart
```

After ~30s the dashboard will show a healthy primary again.

---

## Ports

| Port | What |
|------|------|
| `3000` | **Web dashboard** — start here |
| `5000` | HAProxy write endpoint → primary |
| `5001` | HAProxy read endpoint → replicas |
| `5432 / 5433 / 5434` | Direct PostgreSQL access to patroni1/2/3 |
| `8008 / 8009 / 8010` | Patroni REST API (`/master`, `/replica`, `/patroni`) |
| `7000` | HAProxy stats UI |

---

## Key concepts

### Why etcd?
Patroni needs a strongly consistent "brain" to prevent split-brain. etcd holds a TTL-based leader lease. If the primary dies without releasing it, the lease expires and a replica safely takes over. Without etcd, two nodes could both think they are primary and accept conflicting writes.

### Why HAProxy in front?
Applications connect to a single address. HAProxy polls `GET /master` on Patroni's REST API every 1 second. As soon as a new primary responds with `200`, HAProxy re-routes — no DNS change, no application reconnect required.

### HAProxy health check settings
```
inter 1s   — check every 1 second
fall 2     — 2 failures to mark a server DOWN  (~2s to detect dead primary)
rise 1     — 1 success to mark a server UP     (~1s to accept new primary)
```
Total failover window visible to the application: **~3–5 seconds**.

### What is `pg_rewind`?
When a failed primary restarts, its WAL has diverged from the new timeline. `pg_rewind` rewinds it efficiently to match the new primary without a full `pg_basebackup`. Enabled in `patroni.yml` via `use_pg_rewind: true`.

### pg Pool behaviour during failover
The Node.js UI uses a `pg.Pool` connected through HAProxy. When the primary dies, HAProxy closes those TCP connections (`on-marked-down shutdown-sessions`). The pool recovers automatically once HAProxy routes to the new primary — this is the gap visible in the continuous write log.

---

## File structure

```
.
├── docker-compose.yml
├── patroni/
│   ├── Dockerfile          # postgres:15-bullseye + patroni[etcd3]
│   ├── patroni.yml         # Patroni config (env vars injected per node by compose)
│   └── entrypoint.sh       # Fixes /data/patroni permissions, runs as postgres user
├── haproxy/
│   └── haproxy.cfg         # Write :5000, read :5001, stats :7000; 1s health checks
├── ui/
│   ├── Dockerfile          # node:20-alpine
│   ├── package.json
│   ├── server.js           # Express API + Docker socket proxy + SSE stream
│   └── public/
│       └── index.html      # Single-page dashboard
└── scripts/                # Optional CLI scripts (demo.sh, watch-cluster.sh, etc.)
```

---

## Tear down

```bash
docker compose down -v   # -v wipes all PostgreSQL data volumes
```
