#!/bin/bash
# CarsHub BACKEND (NestJS) startup script.
# Rendered by Terraform templatefile(); template variables: PROJECT_ID, ENV, DB_PATH,
# DB_USERNAME_SECRET, DB_PASSWORD_SECRET. Credentials are fetched from Secret Manager at boot,
# so they never appear in instance metadata. No "set -x" on purpose (it would echo secrets).
set -Eeuo pipefail
trap 'echo "STARTUP FAILED at line $LINENO" >&2' ERR
exec > >(tee -a /var/log/carshub-startup.log) 2>&1

APP_USER=carshub
APP_DIR=/nodeapp
APP_PORT=3000                      # must match the port your Nest app listens on (process.env.PORT)
NODE_MAJOR=22                      # Node 20 is end-of-life; confirm your app builds on 22
REPO_URL=https://github.com/mmdcloud/carshub-gcp-managed-instance-groups
REPO_REF=main                      # pin to a tag or commit for reproducible instances
APP_SUBDIR=src/backend/api
MARKER=/var/lib/carshub/provisioned

export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
cd /

retry() { local n; for n in 1 2 3 4 5; do "$@" && return 0; echo "retry $n failed: $*" >&2; sleep 15; done; return 1; }
apt_get() { retry apt-get -o DPkg::Lock::Timeout=300 -y "$@"; }
run_as_app() { sudo -u "$APP_USER" -H env PATH=/usr/local/bin:/usr/bin:/bin bash -c "cd '$APP_DIR' && $1"; }
get_metadata() {
  curl -sf -H 'Metadata-Flavor: Google' \
    "http://metadata.google.internal/computeMetadata/v1/instance/attributes/$1" 2>/dev/null || true
}
download_gcs_artifact() {
  local uri="$1" dest="$2" expected_sha="$3"
  local bucket object encoded_object token
  bucket=$(printf '%s' "$uri" | sed -E 's#^gs://([^/]+)/.*#\1#')
  object=$(printf '%s' "$uri" | sed -E 's#^gs://[^/]+/(.*)#\1#')
  encoded_object=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$object")
  token=$(curl -sf -H 'Metadata-Flavor: Google' \
    'http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token' \
    | python3 -c 'import sys,json; print(json.load(sys.stdin)["access_token"])')
  curl -sfL -H "Authorization: Bearer $token" \
    "https://storage.googleapis.com/storage/v1/b/$bucket/o/$encoded_object?alt=media" \
    -o "$dest"
  if [ -n "$expected_sha" ]; then
    echo "$expected_sha  $dest" | sha256sum -c -
  fi
}

get_secret() {
  local token
  token=$(curl -sf -H 'Metadata-Flavor: Google' \
    'http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token' \
    | python3 -c 'import sys,json; print(json.load(sys.stdin)["access_token"])')
  curl -sf -H "Authorization: Bearer $token" \
    "https://secretmanager.googleapis.com/v1/projects/${PROJECT_ID}/secrets/$1/versions/latest:access" \
    | python3 -c 'import sys,json,base64; sys.stdout.write(base64.b64decode(json.load(sys.stdin)["payload"]["data"]).decode())'
}

# KEY='VALUE' for dotenv; refuses values that cannot be single-quoted safely
env_line() {
  case "$2" in
    *"'"*|*$'\n'*) echo "Value for $1 has unsupported characters (quote/newline)" >&2; return 1 ;;
  esac
  printf "%s='%s'\n" "$1" "$2"
}

# ---- Reboot fast-path ----
if [ -f "$MARKER" ]; then
  echo "Already provisioned; ensuring services are up"
  systemctl enable --now nginx
  systemctl start "pm2-$APP_USER" || true
  exit 0
fi

echo "== Packages =="
apt_get update
apt_get install nginx git curl ca-certificates gnupg python3
retry bash -c "curl -fsSL https://deb.nodesource.com/setup_$NODE_MAJOR.x | bash -"
apt_get install nodejs
retry npm install -g pm2
test -x /usr/bin/node
node -v && npm -v

echo "== App user and code =="
id "$APP_USER" &>/dev/null || useradd --system --create-home --shell /usr/sbin/nologin "$APP_USER"
META_REPO_REF=$(get_metadata "carshub-repo-ref")
META_ARTIFACT_URI=$(get_metadata "carshub-artifact-uri")
META_ARTIFACT_SHA256=$(get_metadata "carshub-artifact-sha256")
if [ -n "$META_REPO_REF" ]; then
  REPO_REF="$META_REPO_REF"
fi

rm -rf /tmp/repo /tmp/app-artifact.tar.gz "$APP_DIR"
mkdir -p "$APP_DIR"
if [ -n "$META_ARTIFACT_URI" ]; then
  echo "Fetching release artifact: $META_ARTIFACT_URI"
  retry download_gcs_artifact "$META_ARTIFACT_URI" /tmp/app-artifact.tar.gz "$META_ARTIFACT_SHA256"
  tar -xzf /tmp/app-artifact.tar.gz -C "$APP_DIR"
  rm -f /tmp/app-artifact.tar.gz
else
  echo "Fetching source ref: $REPO_REF"
  git init /tmp/repo
  git -C /tmp/repo remote add origin "$REPO_URL"
  retry git -C /tmp/repo fetch --depth 1 origin "$REPO_REF"
  git -C /tmp/repo checkout --detach FETCH_HEAD
  cp -a "/tmp/repo/$APP_SUBDIR/." "$APP_DIR/"
  rm -rf /tmp/repo
fi

echo "== Secrets =="
DB_USER_VALUE=$(retry get_secret "${DB_USERNAME_SECRET}")
DB_PASS_VALUE=$(retry get_secret "${DB_PASSWORD_SECRET}")
umask 077
{
  env_line ENV "${ENV}"
  env_line DB_PATH "${DB_PATH}"
  env_line UN "$DB_USER_VALUE"
  env_line CREDS "$DB_PASS_VALUE"
} > "$APP_DIR/.env"
umask 022
unset DB_USER_VALUE DB_PASS_VALUE

cat > "$APP_DIR/ecosystem.config.js" <<EOF
module.exports = {
  apps: [{
    name: "carshub-backend",
    script: "dist/main.js",
    cwd: "$APP_DIR",
    exec_mode: "fork",
    instances: 1,
    watch: false,
    autorestart: true,
    max_restarts: 20,
    min_uptime: "30s",
    exp_backoff_restart_delay: 200,
    max_memory_restart: "1G",
    kill_timeout: 10000,
    time: true,
    env: { NODE_ENV: "production", PORT: "$APP_PORT" }
  }]
};
EOF
chown -R "$APP_USER:$APP_USER" "$APP_DIR"

echo "== Build =="
if [ -f "$APP_DIR/dist/main.js" ]; then
  echo "Using pre-built NestJS artifact"
  if [ ! -d "$APP_DIR/node_modules" ]; then
    run_as_app "npm ci --omit=dev --no-audit --no-fund || npm install --omit=dev --no-audit --no-fund"
  fi
else
  run_as_app "npm ci --no-audit --no-fund || npm install --no-audit --no-fund"
  run_as_app "npm run build"
fi
test -f "$APP_DIR/dist/main.js"

echo "== Start with PM2 (as $APP_USER) =="
run_as_app "pm2 delete all || true"
run_as_app "pm2 start ecosystem.config.js --update-env"
run_as_app "pm2 install pm2-logrotate && pm2 set pm2-logrotate:max_size 20M && pm2 set pm2-logrotate:retain 7" || true
run_as_app "pm2 save"
env PATH=/usr/local/bin:/usr/bin:/bin pm2 startup systemd -u "$APP_USER" --hp "/home/$APP_USER"
systemctl enable "pm2-$APP_USER"

echo "== Waiting for app on 127.0.0.1:$APP_PORT =="
for i in $(seq 1 60); do
  curl -s -o /dev/null --max-time 3 "http://127.0.0.1:$APP_PORT/" && break
  sleep 2
done
curl -s -o /dev/null --max-time 3 "http://127.0.0.1:$APP_PORT/"   # fails the script if the app never came up

echo "== Nginx =="
cat > /etc/nginx/sites-available/carshub <<'NGINX'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      '';
}

map $http_x_forwarded_proto $proxy_x_forwarded_proto {
    default $http_x_forwarded_proto;
    ''      $scheme;
}

upstream carshub_app {
    server 127.0.0.1:__APP_PORT__;
    keepalive 32;
}

server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    server_tokens off;
    client_max_body_size 10m;

    # Real client IP behind the Google Cloud external load balancer
    set_real_ip_from 130.211.0.0/22;
    set_real_ip_from 35.191.0.0/16;
    real_ip_header X-Forwarded-For;
    real_ip_recursive on;

    # Load balancer health check: 200 only if Node answers (any non-5xx). 502/503/504 = unhealthy.
    location = /healthz {
        access_log off;
        proxy_pass http://carshub_app/__healthz_probe;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_connect_timeout 2s;
        proxy_read_timeout 5s;
        proxy_intercept_errors on;
        error_page 301 302 303 307 308 400 401 403 404 = @healthy;
    }

    location @healthy {
        access_log off;
        default_type text/plain;
        return 200 "ok";
    }

    location / {
        proxy_pass http://carshub_app;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $proxy_x_forwarded_proto;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_connect_timeout 5s;
        proxy_read_timeout 60s;
    }
}
NGINX
sed -i "s/__APP_PORT__/$APP_PORT/g" /etc/nginx/sites-available/carshub
rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/carshub /etc/nginx/sites-enabled/carshub
nginx -t
systemctl enable nginx
systemctl restart nginx

echo "== Ops Agent (logs and metrics to Cloud Logging/Monitoring; non-fatal) =="
if ! dpkg -s google-cloud-ops-agent &>/dev/null; then
  retry bash -c 'curl -sSf https://dl.google.com/cloudagents/add-google-cloud-ops-agent-repo.sh | bash -s -- --also-install' \
    || echo "Ops Agent install failed (non-fatal)"
fi
mkdir -p /etc/google-cloud-ops-agent
cat > /etc/google-cloud-ops-agent/config.yaml <<EOF
logging:
  receivers:
    carshub_app:
      type: files
      include_paths:
        - /home/$APP_USER/.pm2/logs/*.log
        - /var/log/nginx/*.log
  service:
    pipelines:
      carshub:
        receivers: [carshub_app]
EOF
systemctl restart google-cloud-ops-agent || true

echo "== Final check through nginx =="
for i in $(seq 1 30); do
  curl -sf --max-time 3 http://127.0.0.1/healthz && break
  sleep 2
done
curl -sf --max-time 3 http://127.0.0.1/healthz

mkdir -p "$(dirname "$MARKER")"
touch "$MARKER"
echo "== Provisioning complete =="