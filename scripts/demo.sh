#!/bin/bash
# Interactive HA demo menu.
# Run in one terminal; run ./watch-cluster.sh in another to see live state.

PGPASSWORD=postgres
export PGPASSWORD

# ── helpers ──────────────────────────────────────────────────────────────────

find_primary() {
  for node in patroni1 patroni2 patroni3; do
    port=$(case $node in patroni1) echo 8008;; patroni2) echo 8009;; patroni3) echo 8010;; esac)
    role=$(curl -s --max-time 1 "http://localhost:$port/patroni" \
      | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('role',''))" 2>/dev/null)
    if [ "$role" = "master" ] || [ "$role" = "primary" ]; then
      echo "$node"; return
    fi
  done
}

wait_for_primary() {
  echo "  Waiting for a new primary to be elected..."
  for i in $(seq 1 40); do
    sleep 3
    local p; p=$(find_primary)
    if [ -n "$p" ]; then
      echo "  New primary: $p (after ~$((i*3))s)"
      return 0
    fi
    echo "  ... $((i*3))s elapsed"
  done
  echo "  ERROR: no primary elected within 120s"
  return 1
}

header() {
  echo ""
  echo "════════════════════════════════════════════════════════"
  echo "  $1"
  echo "════════════════════════════════════════════════════════"
}

pause() {
  echo ""
  read -rp "  Press Enter to return to menu..."
}

# ── scenarios ────────────────────────────────────────────────────────────────

do_status() {
  header "Cluster Status"
  for node in patroni1 patroni2 patroni3; do
    port=$(case $node in patroni1) echo 8008;; patroni2) echo 8009;; patroni3) echo 8010;; esac)
    echo ""
    echo "  ── $node (:$port) ──"
    curl -s --max-time 2 "http://localhost:$port/patroni" \
      | python3 -m json.tool 2>/dev/null || echo "  [unreachable]"
  done
  pause
}

do_write() {
  header "Write Test — inserts via HAProxy :5000 (primary)"
  echo "  Inserting 3 rows..."
  for i in 1 2 3; do
    psql -h localhost -p 5000 -U postgres -tA \
      -c "INSERT INTO ha_test (node) SELECT inet_server_addr()::text RETURNING id, node, written_at;" \
      2>/dev/null || psql -h localhost -p 5000 -U postgres \
      -c "CREATE TABLE IF NOT EXISTS ha_test (id SERIAL PRIMARY KEY, node TEXT, written_at TIMESTAMPTZ DEFAULT now());
          INSERT INTO ha_test (node) SELECT inet_server_addr()::text RETURNING *;" 2>/dev/null
    sleep 0.5
  done
  echo ""
  echo "  Last 5 rows in ha_test:"
  psql -h localhost -p 5000 -U postgres \
    -c "SELECT * FROM ha_test ORDER BY id DESC LIMIT 5;"
  pause
}

do_reads() {
  header "Read Scaling — 6 queries via HAProxy :5001 (replicas, round-robin)"
  echo "  Each line is a separate query — notice alternating IPs:"
  echo ""
  for i in $(seq 1 6); do
    result=$(psql -h localhost -p 5001 -U postgres -tAc "SELECT inet_server_addr();" 2>&1)
    printf "  Query %d answered by: %s\n" "$i" "$result"
    sleep 0.3
  done
  pause
}

do_failover() {
  header "Automatic Failover"
  local primary; primary=$(find_primary)
  if [ -z "$primary" ]; then
    echo "  No primary found — is the cluster running?"
    pause; return
  fi

  echo "  Current primary: $primary"
  echo ""
  echo "  Step 1 — Stopping $primary (simulates crash)..."
  docker compose stop "$primary"
  echo "  $primary stopped."

  echo ""
  echo "  Step 2 — Patroni detects failure and runs election (~30s)..."
  if wait_for_primary; then
    echo ""
    echo "  Step 3 — Writing through HAProxy to confirm new primary serves writes:"
    psql -h localhost -p 5000 -U postgres \
      -c "INSERT INTO ha_test (node) SELECT inet_server_addr()::text RETURNING *;" 2>/dev/null
  fi

  echo ""
  echo "  To rejoin $primary as a replica:"
  echo "    docker compose start $primary"
  pause
}

do_continuous_write() {
  header "Continuous Write Loop (Ctrl+C to stop)"
  echo "  Writing 1 row/sec — trigger a failover in another terminal to see recovery."
  echo "  Watch the gap in IDs when the primary switches."
  echo ""

  psql -h localhost -p 5000 -U postgres -q \
    -c "CREATE TABLE IF NOT EXISTS ha_test (id SERIAL PRIMARY KEY, node TEXT, written_at TIMESTAMPTZ DEFAULT now());" \
    2>/dev/null

  local count=0
  while true; do
    result=$(psql -h localhost -p 5000 -U postgres -tA \
      -c "INSERT INTO ha_test (node) SELECT inet_server_addr()::text RETURNING id, node, written_at;" \
      2>&1)
    if echo "$result" | grep -q "^[0-9]"; then
      count=$((count+1))
      echo "  [$(date '+%H:%M:%S')]  $result"
    else
      echo "  [$(date '+%H:%M:%S')]  WRITE FAILED — waiting for new primary..."
    fi
    sleep 1
  done
}

do_rejoin() {
  header "Rejoin a stopped node"
  echo "  Stopped nodes:"
  docker compose ps --filter status=exited 2>/dev/null | grep patroni || echo "  (none stopped)"
  echo ""
  echo "  Which node to start? (patroni1 / patroni2 / patroni3)"
  read -rp "  > " node
  if [[ "$node" =~ ^patroni[123]$ ]]; then
    docker compose start "$node"
    echo "  $node started — it will clone the primary and begin streaming replication."
  else
    echo "  Invalid node name."
  fi
  pause
}

# ── main menu loop ────────────────────────────────────────────────────────────

while true; do
  clear
  echo ""
  echo "  ╔════════════════════════════════════════╗"
  echo "  ║   PostgreSQL High Availability Demo    ║"
  echo "  ╠════════════════════════════════════════╣"
  echo "  ║                                        ║"
  echo "  ║  1) Cluster status                     ║"
  echo "  ║  2) Write test          (:5000)         ║"
  echo "  ║  3) Read scaling        (:5001)         ║"
  echo "  ║  4) Automatic failover                 ║"
  echo "  ║  5) Continuous write loop              ║"
  echo "  ║  6) Rejoin a stopped node              ║"
  echo "  ║                                        ║"
  echo "  ║  Tip: run watch-cluster.sh in a        ║"
  echo "  ║  second terminal for live state        ║"
  echo "  ║                                        ║"
  echo "  ║  q) Quit                               ║"
  echo "  ╚════════════════════════════════════════╝"
  echo ""
  read -rp "  Choose [1-6 / q]: " choice

  case $choice in
    1) do_status ;;
    2) do_write ;;
    3) do_reads ;;
    4) do_failover ;;
    5) do_continuous_write ;;
    6) do_rejoin ;;
    q|Q) echo ""; echo "  Bye!"; echo ""; exit 0 ;;
    *) echo "  Invalid choice." ; sleep 1 ;;
  esac
done
