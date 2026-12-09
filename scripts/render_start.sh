#!/bin/sh
set -e

PORT="${PORT:-10000}"
BACKEND_PORT="8000"
PG_STARTED=0
PG_BIN=""

cleanup() {
    echo "[render_start] Shutting down..."
    if [ -n "${BACKEND_PID:-}" ]; then
        kill -TERM "${BACKEND_PID}" 2>/dev/null || true
        wait "${BACKEND_PID}" 2>/dev/null || true
    fi
    if [ "${PG_STARTED}" = "1" ] && [ -n "${PG_BIN}" ]; then
        "${PG_BIN}/pg_ctl" -D /app/data/pgdata -m fast stop >/dev/null 2>&1 || true
    fi
}
trap cleanup INT TERM

if [ -z "${DATABASE_URL:-}" ]; then
    echo "[render_start] No external DATABASE_URL supplied; starting embedded PostgreSQL..."
    PG_BIN="$(echo /usr/lib/postgresql/*/bin | awk '{print $1}')"
    PG_PASS="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-32)"
    printf '%s' "${PG_PASS}" > /tmp/.pgpass_init
    chmod 600 /tmp/.pgpass_init

    rm -rf /app/data/pgdata
    mkdir -p /app/data/pgdata
    "${PG_BIN}/initdb" -D /app/data/pgdata --username=wingman --pwfile=/tmp/.pgpass_init --auth=scram-sha-256 --encoding=UTF8 --locale=C >/dev/null
    rm -f /tmp/.pgpass_init

    "${PG_BIN}/pg_ctl" -D /app/data/pgdata -l /tmp/postgres.log \
        -o "-h 127.0.0.1 -p 5432 -k /tmp -c shared_buffers=32MB -c max_connections=25 -c work_mem=2MB -c maintenance_work_mem=16MB" \
        start >/dev/null

    PG_STARTED=1
    PGPASSWORD="${PG_PASS}" "${PG_BIN}/createdb" -h 127.0.0.1 -p 5432 -U wingman wingman
    export DATABASE_URL="postgresql+asyncpg://wingman:${PG_PASS}@127.0.0.1:5432/wingman"
    echo "[render_start] Embedded PostgreSQL ready."
fi

echo "[render_start] Running database migrations..."
alembic upgrade head

echo "[render_start] Generating Nginx config on port ${PORT}..."
cat > /tmp/nginx.conf <<EOF
worker_processes 1;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;

events {
    worker_connections 1024;
}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log /dev/stdout;
    sendfile on;
    keepalive_timeout 65;

    client_body_temp_path /tmp/nginx_client_body;
    proxy_temp_path /tmp/nginx_proxy;
    fastcgi_temp_path /tmp/nginx_fastcgi;
    uwsgi_temp_path /tmp/nginx_uwsgi;
    scgi_temp_path /tmp/nginx_scgi;

    server {
        listen ${PORT};
        server_name _;

        location / {
            root /app/frontend_dist;
            index index.html index.htm;
            try_files \$uri \$uri/ /index.html;
        }

        location /api/ {
            proxy_pass http://127.0.0.1:${BACKEND_PORT};
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection "upgrade";
            proxy_set_header Host \$host;
            proxy_set_header X-Real-IP \$remote_addr;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto \$scheme;
            proxy_read_timeout 120s;
        }
    }
}
EOF

echo "[render_start] Starting FastAPI backend on 127.0.0.1:${BACKEND_PORT}..."
uvicorn backend.app.main:app --host 127.0.0.1 --port "${BACKEND_PORT}" &
BACKEND_PID=$!

echo "[render_start] Waiting for backend readiness..."
i=0
while [ "$i" -lt 45 ]; do
    if ! kill -0 "${BACKEND_PID}" 2>/dev/null; then
        echo "[render_start] ERROR: Backend process exited prematurely."
        exit 1
    fi
    if curl -fsS "http://127.0.0.1:${BACKEND_PORT}/api/health/ready" >/dev/null 2>&1; then
        echo "[render_start] Backend is ready."
        break
    fi
    i=$((i + 1))
    sleep 1
done

echo "[render_start] Starting Nginx reverse proxy on 0.0.0.0:${PORT}..."
exec nginx -e /dev/stderr -c /tmp/nginx.conf -g "daemon off;"
