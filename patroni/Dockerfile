FROM postgres:15-bullseye

USER root

RUN apt-get update && apt-get install -y --no-install-recommends \
    python3-pip \
    python3-dev \
    gcc \
    libpq-dev \
    curl \
    gosu \
    && rm -rf /var/lib/apt/lists/*

RUN pip3 install --no-cache-dir patroni[etcd3] psycopg2-binary

RUN mkdir -p /data/patroni

COPY patroni.yml /etc/patroni.yml
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

EXPOSE 5432 8008

ENTRYPOINT ["/entrypoint.sh"]
