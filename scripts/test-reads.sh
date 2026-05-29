#!/bin/bash
# Sends 6 read queries through HAProxy port 5001 (round-robins across replicas).
# Each query reports which PostgreSQL node answered — you will see them alternate.

PGPASSWORD=postgres

echo "Reading from HAProxy read endpoint (port 5001) — 6 queries..."
for i in $(seq 1 6); do
  echo -n "  Query $i answered by: "
  PGPASSWORD=$PGPASSWORD psql -h localhost -p 5001 -U postgres -tAc \
    "SELECT inet_server_addr();"
done
