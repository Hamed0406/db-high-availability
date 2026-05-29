#!/bin/bash
# Sends a write through HAProxy port 5000 (always goes to the current primary).
# Run this in a loop to watch it survive a failover.

PGPASSWORD=postgres

echo "Writing to HAProxy write endpoint (port 5000)..."
PGPASSWORD=$PGPASSWORD psql -h localhost -p 5000 -U postgres -c "
  CREATE TABLE IF NOT EXISTS ha_test (
    id        SERIAL PRIMARY KEY,
    node      TEXT,
    written_at TIMESTAMPTZ DEFAULT now()
  );
  INSERT INTO ha_test (node)
    SELECT inet_server_addr()::text;
  SELECT * FROM ha_test ORDER BY id DESC LIMIT 5;
"
