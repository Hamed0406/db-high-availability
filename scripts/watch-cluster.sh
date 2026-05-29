#!/bin/bash
# Live cluster dashboard — run this in a dedicated terminal.
# Refreshes every 2 seconds.

PGPASSWORD=postgres

node_info() {
  local node=$1
  local api_port=$2
  local pg_port=$3

  local json
  json=$(curl -s --max-time 1 "http://localhost:$api_port/patroni" 2>/dev/null)

  if [ -z "$json" ]; then
    printf "  %-10s  %-8s  %s\n" "$node" "DOWN" "—"
    return
  fi

  local role lag
  role=$(echo "$json" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('role','?'))" 2>/dev/null)
  lag=$(echo  "$json" | python3 -c "
import sys, json
d = json.load(sys.stdin)
rep = d.get('replication', [])
if rep:
    lags = [r.get('sent_lsn','?') for r in rep]
    print('replicas: ' + str(len(rep)))
else:
    print('—')
" 2>/dev/null)

  local label
  case $role in
    master|primary) label="PRIMARY ★" ;;
    replica)        label="replica" ;;
    *)              label="$role" ;;
  esac

  printf "  %-10s  %-12s  %s\n" "$node" "$label" "$lag"
}

recent_writes() {
  PGPASSWORD=$PGPASSWORD psql -h localhost -p 5000 -U postgres -tA \
    -c "SELECT id, node, written_at FROM ha_test ORDER BY id DESC LIMIT 5;" \
    2>/dev/null | column -t -s '|' || echo "  (ha_test table not yet created — run a write test first)"
}

while true; do
  clear
  echo "╔══════════════════════════════════════════════════════╗"
  printf  "║  PostgreSQL HA — Live Dashboard    %s  ║\n" "$(date '+%H:%M:%S')"
  echo "╠══════════════════════════════════════════════════════╣"
  echo "║  NODE ROLES                                          ║"
  echo "╠══════════════════════════════════════════════════════╣"
  printf "  %-10s  %-12s  %s\n" "Node" "Role" "Info"
  echo "  ──────────────────────────────────────────────"
  node_info patroni1 8008 5432
  node_info patroni2 8009 5433
  node_info patroni3 8010 5434
  echo ""
  echo "╠══════════════════════════════════════════════════════╣"
  echo "║  HAPROXY ENDPOINTS                                   ║"
  echo "╠══════════════════════════════════════════════════════╣"
  echo "  :5000  write → primary       (stats: http://localhost:7000)"
  echo "  :5001  read  → replicas (round-robin)"
  echo ""
  echo "╠══════════════════════════════════════════════════════╣"
  echo "║  LAST 5 WRITES (via ha_test table)                   ║"
  echo "╠══════════════════════════════════════════════════════╣"
  recent_writes
  echo ""
  echo "  Refreshing every 2s — Ctrl+C to exit"
  sleep 2
done
