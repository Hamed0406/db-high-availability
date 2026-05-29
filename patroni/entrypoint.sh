#!/bin/bash
set -e

chown -R postgres:postgres /data/patroni
chmod 700 /data/patroni

exec gosu postgres patroni /etc/patroni.yml
