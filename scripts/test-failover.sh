#!/bin/bash
# Demonstrates automatic failover:
#   1. Identifies the current primary.
#   2. Kills it (docker stop).
#   3. Polls until Patroni elects a new primary.
#   4. Writes through HAProxy to confirm the new primary is serving writes.

PGPASSWORD=postgres

find_primary() {
  for node in patroni1 patroni2 patroni3; do
    port=$(case $node in patroni1) echo 8008;; patroni2) echo 8009;; patroni3) echo 8010;; esac)
    role=$(curl -s "http://localhost:$port/patroni" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('role',''))" 2>/dev/null)
    if [ "$role" = "master" ] || [ "$role" = "primary" ]; then
      echo "$node"
      return
    fi
  done
}

echo "══════════════════════════════════════════"
echo "  Step 1 — Current primary"
echo "══════════════════════════════════════════"
PRIMARY=$(find_primary)
if [ -z "$PRIMARY" ]; then
  echo "No primary found. Is the cluster running?"
  exit 1
fi
echo "  Primary: $PRIMARY"

echo ""
echo "══════════════════════════════════════════"
echo "  Step 2 — Killing $PRIMARY"
echo "══════════════════════════════════════════"
docker compose stop "$PRIMARY"
echo "  $PRIMARY stopped."

echo ""
echo "══════════════════════════════════════════"
echo "  Step 3 — Waiting for new primary..."
echo "══════════════════════════════════════════"
for attempt in $(seq 1 30); do
  sleep 3
  NEW_PRIMARY=$(find_primary)
  if [ -n "$NEW_PRIMARY" ]; then
    echo "  New primary elected: $NEW_PRIMARY (after ~$((attempt*3))s)"
    break
  fi
  echo "  ... waiting ($((attempt*3))s)"
done

if [ -z "$NEW_PRIMARY" ]; then
  echo "  ERROR: no new primary elected within 90s"
  exit 1
fi

echo ""
echo "══════════════════════════════════════════"
echo "  Step 4 — Write test through HAProxy"
echo "══════════════════════════════════════════"
PGPASSWORD=$PGPASSWORD psql -h localhost -p 5000 -U postgres -c "
  INSERT INTO ha_test (node) SELECT inet_server_addr()::text;
  SELECT * FROM ha_test ORDER BY id DESC LIMIT 5;
"

echo ""
echo "  Failover complete. Restart $PRIMARY to rejoin as a replica:"
echo "  docker compose start $PRIMARY"
