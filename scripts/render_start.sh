#!/bin/sh
set -e

PORT="${PORT:-10000}"
BACKEND_PORT="8000"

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

cleanup() {
    echo "[render_start] Shutting down..."
    kill -TERM "${BACKEND_PID}" 2>/dev/null || true
    wait "${BACKEND_PID}" 2>/dev/null || true
}
trap cleanup INT TERM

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
