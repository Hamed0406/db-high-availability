#!/bin/bash
# Shows which node is primary, which are replicas, and replication lag.

echo "════════════════════════════════════════"
echo "  Patroni Cluster Status"
echo "════════════════════════════════════════"

for node in patroni1 patroni2 patroni3; do
  port=$(docker compose ps $node 2>/dev/null | grep -oP '0\.0\.0\.0:\K\d+(?=->8008)')
  if [ -z "$port" ]; then
    # Fallback: map node name to REST API port
    case $node in
      patroni1) port=8008 ;;
      patroni2) port=8009 ;;
      patroni3) port=8010 ;;
    esac
  fi

  echo ""
  echo "── $node (REST API :$port) ──"
  curl -s "http://localhost:$port/patroni" | python3 -m json.tool 2>/dev/null || echo "  [unreachable]"
done

echo ""
echo "════════════════════════════════════════"
echo "  HAProxy Backend Status"
echo "  Open http://localhost:7000 in browser"
echo "════════════════════════════════════════"
