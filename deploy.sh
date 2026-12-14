#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SOURCE_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
BASE_DIR="/srv/delainah"
CONFIG_DIR="/etc/delainah"
BACKUP_DIR="/var/backups/delainah"
NODE_MAJOR=22

log() { printf '[delainah-deploy] %s\n' "$*"; }
die() { printf '[delainah-deploy] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage:
  sudo scripts/deploy.sh bootstrap <staging-frontend-domain> <staging-api-domain> <production-frontend-domain> <production-api-domain> <admin-email>
  sudo scripts/deploy.sh bootstrap --local-test <staging-frontend-domain> <staging-api-domain> <production-frontend-domain> <production-api-domain>
  sudo scripts/deploy.sh deploy <staging|production>
  sudo scripts/deploy.sh status [staging|production]

Bootstrap installs and configures the Ubuntu host, PostgreSQL/PostGIS, Redis,
Nginx, separate service users/databases, systemd units, and daily local
PostgreSQL backups. Normal bootstrap requires all four public hostnames to
resolve to this VPS and inbound ports 80 and 443 to be open.

The --local-test form uses local self-signed certificates instead of Let's
Encrypt. Use it only in a disposable Ubuntu VM.
USAGE
}

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "Run as root, for example: sudo $0 $*"
}

validate_environment() {
  case "$1" in
    staging|production) ;;
    *) die "Environment must be 'staging' or 'production'." ;;
  esac
}

validate_domain() {
  local domain="$1"
  [[ "${#domain}" -le 253 && "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] \
    || die "Invalid DNS hostname: $domain"
}

domain_for() {
  local environment="$1" kind="$2"
  local file="$CONFIG_DIR/$environment-$kind.domain"
  [[ -s "$file" ]] || die "Missing $file. Run the bootstrap command first."
  cat "$file"
}

certificate_covers_host() {
  openssl x509 -in "$1" -noout -checkhost "$2" >/dev/null 2>&1
}

ensure_local_certificate() {
  local environment="$1" frontend_domain="$2" api_domain="$3"
  local certificate_dir="$CONFIG_DIR/local-certs/$environment" key_tmp cert_tmp
  if [[ -s "$certificate_dir/fullchain.pem" && -s "$certificate_dir/privkey.pem" ]] \
    && certificate_covers_host "$certificate_dir/fullchain.pem" "$frontend_domain" \
    && certificate_covers_host "$certificate_dir/fullchain.pem" "$api_domain"; then
    return
  fi

  install -d -o root -g root -m 0755 "$certificate_dir"
  key_tmp="$(mktemp "$certificate_dir/privkey.XXXXXX")"
  cert_tmp="$(mktemp "$certificate_dir/fullchain.XXXXXX")"
  if ! openssl req -x509 -nodes -days 365 -newkey rsa:3072 -sha256 \
    -keyout "$key_tmp" -out "$cert_tmp" \
    -subj "/CN=$frontend_domain" \
    -addext "subjectAltName=DNS:$frontend_domain,DNS:$api_domain"; then
    rm -f -- "$key_tmp" "$cert_tmp"
    die "Could not generate local-test TLS certificate for $environment."
  fi
  chmod 0600 "$key_tmp"
  chmod 0644 "$cert_tmp"
  mv -f -- "$key_tmp" "$certificate_dir/privkey.pem"
  mv -f -- "$cert_tmp" "$certificate_dir/fullchain.pem"
}

service_user() { printf '%s' "$1"; }
database_name() { printf 'delainah_%s' "$1"; }
frontend_port() { [[ "$1" == staging ]] && printf '3000' || printf '3001'; }
backend_port() { [[ "$1" == staging ]] && printf '8000' || printf '8001'; }
redis_broker_db() { [[ "$1" == staging ]] && printf '0' || printf '2'; }
redis_result_db() { [[ "$1" == staging ]] && printf '1' || printf '3'; }

install_node_repository() {
  local keyring="/etc/apt/keyrings/nodesource.gpg"
  install -d -m 0755 /etc/apt/keyrings
  if [[ ! -s "$keyring" ]]; then
    curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
      | gpg --dearmor --batch --yes -o "$keyring"
    chmod 0644 "$keyring"
  fi
  printf 'deb [arch=%s signed-by=%s] https://deb.nodesource.com/node_%s.x nodistro main\n' \
    "$(dpkg --print-architecture)" "$keyring" "$NODE_MAJOR" \
    > /etc/apt/sources.list.d/nodesource.list
}

install_host_packages() {
  [[ -r /etc/os-release ]] || die "Cannot identify the operating system."
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "${ID:-}" == ubuntu ]] || die "This script supports Ubuntu; detected ${ID:-unknown}."
  (( "${VERSION_ID%%.*}" >= 22 )) \
    || die "Ubuntu 22.04 or newer is required for the project's Python and Node.js versions."

  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y \
    ca-certificates curl gpg openssl rsync \
    acl \
    build-essential libpq-dev libgdal-dev gdal-bin libgeos-dev libproj-dev \
    python3 python3-dev python3-venv \
    postgresql postgresql-contrib postgresql-postgis postgresql-postgis-scripts \
    redis-server nginx certbot

  install_node_repository
  apt-get update
  apt-get install -y nodejs

  local node_version
  node_version="$(node -p 'Number(process.versions.node.split(".")[0])')"
  (( node_version >= 20 )) || die "Node.js 20+ is required; found $(node --version)."

  systemctl enable --now postgresql.service redis-server.service nginx.service
}

create_environment_user() {
  local environment="$1"
  if ! id "$environment" >/dev/null 2>&1; then
    useradd --system --create-home --home-dir "$BASE_DIR/$environment" \
      --shell /usr/sbin/nologin "$environment"
  else
    local account
    account="$(getent passwd "$environment")"
    [[ "$(cut -d: -f6 <<< "$account")" == "$BASE_DIR/$environment" ]] \
      || die "User '$environment' already exists with a different home directory."
    [[ "$(cut -d: -f7 <<< "$account")" == /usr/sbin/nologin || "$(cut -d: -f7 <<< "$account")" == /bin/false ]] \
      || die "Existing user '$environment' has a login shell; refusing to use it as a service account."
  fi
  local group
  group="$(id -gn "$environment")"
  install -d -o "$environment" -g "$group" -m 0750 \
    "$BASE_DIR/$environment" \
    "$BASE_DIR/$environment/backend" \
    "$BASE_DIR/$environment/frontend"
}

read_env_value() {
  python3 - "$1" "$2" <<'PY'
from pathlib import Path
import sys

path, wanted = Path(sys.argv[1]), sys.argv[2]
if path.exists():
    for line in path.read_text().splitlines():
        key, separator, value = line.partition("=")
        if separator and key.strip() == wanted:
            print(value.strip().strip("\"'"))
            break
PY
}

write_backend_environment() {
  local environment="$1" frontend_domain="$2" api_domain="$3" db_password="$4"
  local user="$environment" db_name secret_key kyc_key payout_key
  db_name="$(database_name "$environment")"
  secret_key="$(read_env_value "$BASE_DIR/$environment/backend/.env" DJANGO_SECRET_KEY)"
  kyc_key="$(read_env_value "$BASE_DIR/$environment/backend/.env" KYC_ENCRYPTION_KEY)"
  payout_key="$(read_env_value "$BASE_DIR/$environment/backend/.env" PAYOUT_ACCOUNT_ENCRYPTION_KEY)"

  if [[ -z "$secret_key" || "$secret_key" == replace-in-development-and-production* ]]; then
    secret_key="$(openssl rand -hex 48)"
  fi
  if [[ -z "$kyc_key" ]]; then kyc_key="$(openssl rand -base64 32 | tr -d '\n')"; fi
  if [[ -z "$payout_key" || "$payout_key" == lplqHVTid* ]]; then
    payout_key="$(openssl rand -base64 32 | tr -d '\n')"
  fi

  local env_file="$BASE_DIR/$environment/backend/.env"
  if [[ ! -e "$env_file" ]]; then
    install -o "$user" -g "$(id -gn "$user")" -m 0600 \
      "$SOURCE_ROOT/backend/.env.example" "$env_file"
  fi

  DEPLOY_FRONTEND_DOMAIN="$frontend_domain" \
  DEPLOY_API_DOMAIN="$api_domain" \
  DEPLOY_DB_NAME="$db_name" \
  DEPLOY_DB_USER="$user" \
  DEPLOY_DB_PASSWORD="$db_password" \
  DEPLOY_SECRET_KEY="$secret_key" \
  DEPLOY_KYC_KEY="$kyc_key" \
  DEPLOY_PAYOUT_KEY="$payout_key" \
  DEPLOY_BROKER_DB="$(redis_broker_db "$environment")" \
  DEPLOY_RESULT_DB="$(redis_result_db "$environment")" \
  python3 - "$env_file" <<'PY'
from pathlib import Path
import os
import sys

path = Path(sys.argv[1])
values = {
    "DJANGO_SECRET_KEY": os.environ["DEPLOY_SECRET_KEY"],
    "DEBUG": "False",
    "ALLOWED_HOSTS": f'{os.environ["DEPLOY_FRONTEND_DOMAIN"]},{os.environ["DEPLOY_API_DOMAIN"]},localhost,127.0.0.1',
    "CORS_ALLOWED_ORIGINS": f'https://{os.environ["DEPLOY_FRONTEND_DOMAIN"]}',
    "DB_ENGINE": "django.contrib.gis.db.backends.postgis",
    "DB_NAME": os.environ["DEPLOY_DB_NAME"],
    "DB_USER": os.environ["DEPLOY_DB_USER"],
    "DB_PASSWORD": os.environ["DEPLOY_DB_PASSWORD"],
    "DB_HOST": "127.0.0.1",
    "DB_PORT": "5432",
    "SECURE_SSL_REDIRECT": "True",
    "SECURE_HSTS_SECONDS": "31536000",
    "SECURE_HSTS_INCLUDE_SUBDOMAINS": "False",
    "SECURE_HSTS_PRELOAD": "False",
    "SESSION_COOKIE_SECURE": "True",
    "CSRF_COOKIE_SECURE": "True",
    "KYC_ENCRYPTION_KEY": os.environ["DEPLOY_KYC_KEY"],
    "PAYOUT_ACCOUNT_ENCRYPTION_KEY": os.environ["DEPLOY_PAYOUT_KEY"],
    "CELERY_BROKER_URL": f'redis://127.0.0.1:6379/{os.environ["DEPLOY_BROKER_DB"]}',
    "CELERY_RESULT_BACKEND": f'redis://127.0.0.1:6379/{os.environ["DEPLOY_RESULT_DB"]}',
}

lines = path.read_text().splitlines()
remaining = dict(values)
output = []
for line in lines:
    key, separator, _ = line.partition("=")
    if separator and key in remaining:
        output.append(f"{key}={remaining.pop(key)}")
    else:
        output.append(line)
output.extend(f"{key}={value}" for key, value in remaining.items())
path.write_text("\n".join(output) + "\n")
os.chmod(path, 0o600)
PY
  chown "$user:$(id -gn "$user")" "$env_file"
}

ensure_database() {
  local environment="$1"
  local user db_name env_file password role_exists db_exists
  user="$(service_user "$environment")"
  db_name="$(database_name "$environment")"
  env_file="$BASE_DIR/$environment/backend/.env"

  if [[ ! -e "$env_file" ]]; then
    install -o "$user" -g "$(id -gn "$user")" -m 0600 \
      "$SOURCE_ROOT/backend/.env.example" "$env_file"
  fi
  password="$(read_env_value "$env_file" DB_PASSWORD)"
  if [[ -z "$password" ]]; then
    password="$(openssl rand -hex 32)"
  fi
  [[ "$password" != *$'\n'* ]] || die "$env_file contains an invalid DB_PASSWORD."

  role_exists="$(runuser -u postgres -- psql -tAc \
    "SELECT 1 FROM pg_roles WHERE rolname='$user'")"
  if [[ "$role_exists" != 1 ]]; then
    printf "CREATE ROLE %s LOGIN PASSWORD :'db_password';\n" "$user" \
      | runuser -u postgres -- psql -v ON_ERROR_STOP=1 \
        --set=db_password="$password"
  fi

  db_exists="$(runuser -u postgres -- psql -tAc \
    "SELECT 1 FROM pg_database WHERE datname='$db_name'")"
  if [[ "$db_exists" != 1 ]]; then
    runuser -u postgres -- createdb --owner="$user" --encoding=UTF8 "$db_name"
  else
    runuser -u postgres -- psql -v ON_ERROR_STOP=1 \
      -c "ALTER DATABASE $db_name OWNER TO $user"
  fi

  if ! PGPASSWORD="$password" psql -h 127.0.0.1 -U "$user" -d "$db_name" \
    -tAc 'SELECT 1' >/dev/null 2>&1; then
    die "Cannot authenticate to $db_name with the password in $env_file. Check PostgreSQL credentials before retrying."
  fi
  runuser -u postgres -- psql -d "$db_name" -v ON_ERROR_STOP=1 \
    -c 'CREATE EXTENSION IF NOT EXISTS postgis'
  write_backend_environment "$environment" \
    "$(domain_for "$environment" frontend)" \
    "$(domain_for "$environment" api)" \
    "$password"
}

write_systemd_units() {
  local environment="$1" user="$1" group frontend backend beat_runtime
  local app="$BASE_DIR/$environment" env_file="$BASE_DIR/$environment/backend/.env"
  frontend="$(frontend_port "$environment")"
  backend="$(backend_port "$environment")"
  group="$(id -gn "$user")"
  beat_runtime="delainah-$environment-celery-beat"

  cat > "/etc/systemd/system/delainah-$environment-backend.service" <<UNIT
[Unit]
Description=De-Lainah $environment Django API
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
User=$user
Group=$group
WorkingDirectory=$app/backend
EnvironmentFile=$env_file
Environment=PYTHONUNBUFFERED=1
ExecStart=$app/backend/.venv/bin/gunicorn config.wsgi:application --bind 127.0.0.1:$backend --workers 2 --timeout 120 --access-logfile - --error-logfile -
Restart=always
RestartSec=5
TimeoutStopSec=45
KillSignal=SIGTERM
UMask=0027
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT

  cat > "/etc/systemd/system/delainah-$environment-frontend.service" <<UNIT
[Unit]
Description=De-Lainah $environment Next.js frontend
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$user
Group=$group
WorkingDirectory=$app/frontend
EnvironmentFile=$CONFIG_DIR/$environment-frontend.env
Environment=HOME=$app
ExecStart=/usr/bin/npm run start -- --hostname 127.0.0.1 --port $frontend
Restart=always
RestartSec=5
TimeoutStopSec=45
KillSignal=SIGTERM
UMask=0027
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT

  cat > "/etc/systemd/system/delainah-$environment-celery-worker.service" <<UNIT
[Unit]
Description=De-Lainah $environment Celery worker
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=simple
User=$user
Group=$group
WorkingDirectory=$app/backend
EnvironmentFile=$env_file
Environment=PYTHONUNBUFFERED=1
ExecStart=$app/backend/.venv/bin/celery -A config worker --loglevel=INFO --concurrency=1 --max-tasks-per-child=500
Restart=always
RestartSec=5
TimeoutStopSec=120
KillSignal=SIGTERM
UMask=0027
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT

  cat > "/etc/systemd/system/delainah-$environment-celery-beat.service" <<UNIT
[Unit]
Description=De-Lainah $environment Celery Beat
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target postgresql.service redis-server.service

[Service]
Type=simple
User=$user
Group=$group
WorkingDirectory=$app/backend
EnvironmentFile=$env_file
Environment=PYTHONUNBUFFERED=1
ExecStart=$app/backend/.venv/bin/celery -A config beat --loglevel=INFO --scheduler django_celery_beat.schedulers:DatabaseScheduler --pidfile=/run/$beat_runtime/beat.pid
RuntimeDirectory=$beat_runtime
RuntimeDirectoryMode=0750
Restart=always
RestartSec=5
TimeoutStopSec=60
KillSignal=SIGTERM
UMask=0027
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
  chmod 0644 /etc/systemd/system/delainah-"$environment"-*.service
}

write_nginx_site() {
  local environment="$1" frontend_domain="$2" api_domain="$3"
  local certificate_dir="$4" mode="${5:-https}"
  local frontend backend app site certificate_name
  frontend="$(frontend_port "$environment")"
  backend="$(backend_port "$environment")"
  app="$BASE_DIR/$environment"
  site="/etc/nginx/sites-available/delainah-$environment"
  certificate_name="$certificate_dir"

  if [[ "$mode" == http ]]; then
    cat > "$site" <<NGINX
server {
    listen 80;
    listen [::]:80;
    server_name $frontend_domain $api_domain;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
    }

    location / {
        return 404;
    }
}
NGINX
    chmod 0644 "$site"
    ln -sfn "$site" "/etc/nginx/sites-enabled/delainah-$environment"
    return
  fi

  cat > "$site" <<NGINX
server {
    listen 80;
    listen [::]:80;
    server_name $frontend_domain;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $frontend_domain;

    ssl_certificate $certificate_name/fullchain.pem;
    ssl_certificate_key $certificate_name/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    server_tokens off;

    client_max_body_size 25m;
    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options DENY always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
    }

    location /static/ {
        alias $app/backend/staticfiles/;
        expires 7d;
        access_log off;
    }

    location /api/v1/ {
        proxy_pass http://127.0.0.1:$backend;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 180s;
    }

    location /admin/ {
        proxy_pass http://127.0.0.1:$backend;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 180s;
    }

    location / {
        proxy_pass http://127.0.0.1:$frontend;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 180s;
    }
}

server {
    listen 80;
    listen [::]:80;
    server_name $api_domain;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $api_domain;

    ssl_certificate $certificate_name/fullchain.pem;
    ssl_certificate_key $certificate_name/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    server_tokens off;

    client_max_body_size 25m;
    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options DENY always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
    }

    location /static/ {
        alias $app/backend/staticfiles/;
        expires 7d;
        access_log off;
    }

    location / {
        proxy_pass http://127.0.0.1:$backend;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 180s;
    }
}
NGINX
  chmod 0644 "$site"
  ln -sfn "$site" "/etc/nginx/sites-enabled/delainah-$environment"
}

write_frontend_environment() {
  local environment="$1" file="$CONFIG_DIR/$environment-frontend.env"
  cat > "$file" <<ENV
NODE_ENV=production
PORT=$(frontend_port "$environment")
API_BASE_URL=http://127.0.0.1:$(backend_port "$environment")/api/v1
ENV
  chmod 0600 "$file"
}

install_backup_schedule() {
  install -d -o postgres -g postgres -m 0700 "$BACKUP_DIR"
  cat > /usr/local/sbin/delainah-db-backup <<'BACKUP'
#!/usr/bin/env bash
set -Eeuo pipefail
backup_dir="/var/backups/delainah"
today="$(date -u +%F)"
for database in delainah_staging delainah_production; do
  temporary="$(runuser -u postgres -- mktemp "$backup_dir/$database-$today.XXXXXX")"
  if ! runuser -u postgres -- pg_dump --format=custom --file="$temporary" "$database"; then
    runuser -u postgres -- rm -f -- "$temporary"
    exit 1
  fi
  runuser -u postgres -- mv -f -- "$temporary" "$backup_dir/$database-$today.dump"
done
runuser -u postgres -- find "$backup_dir" -type f -name 'delainah_*.dump' -mtime +14 -delete
BACKUP
  chmod 0750 /usr/local/sbin/delainah-db-backup

  cat > /etc/systemd/system/delainah-db-backup.service <<'UNIT'
[Unit]
Description=Daily local PostgreSQL backups for De-Lainah
After=postgresql.service
Requires=postgresql.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/delainah-db-backup
UMask=0077
UNIT
  cat > /etc/systemd/system/delainah-db-backup.timer <<'UNIT'
[Unit]
Description=Run daily De-Lainah PostgreSQL backups

[Timer]
OnCalendar=*-*-* 03:17:00
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  chmod 0644 /etc/systemd/system/delainah-db-backup.{service,timer}
}

bootstrap() {
  local local_test=false
  if [[ "${1:-}" == --local-test ]]; then
    local_test=true
    shift
  fi
  if [[ "$local_test" == true ]]; then
    [[ "$#" -eq 4 ]] || { usage; exit 2; }
  else
    [[ "$#" -eq 5 ]] || { usage; exit 2; }
  fi

  local staging_frontend_domain="$1"
  local staging_api_domain="$2"
  local production_frontend_domain="$3"
  local production_api_domain="$4"
  local email=""
  if [[ "$local_test" == false ]]; then email="$5"; fi
  local domains=(
    "$staging_frontend_domain" "$staging_api_domain"
    "$production_frontend_domain" "$production_api_domain"
  )
  local i j domain
  for domain in "${domains[@]}"; do validate_domain "$domain"; done
  for ((i = 0; i < ${#domains[@]}; i++)); do
    for ((j = i + 1; j < ${#domains[@]}; j++)); do
      [[ "${domains[i]}" != "${domains[j]}" ]] \
        || die "Each environment needs a unique frontend/API hostname."
    done
  done
  if [[ "$local_test" == false ]]; then
    [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] \
      || die "Provide a valid Let's Encrypt email address."
  fi
  require_root "bootstrap"

  [[ -f "$SOURCE_ROOT/backend/.env.example" && -f "$SOURCE_ROOT/frontend/package-lock.json" ]] \
    || die "Run this command from the project source tree."

  install_host_packages
  install -d -o root -g root -m 0750 "$CONFIG_DIR"
  install -d -o root -g root -m 0755 /var/www/html
  install -d -o root -g root -m 0755 "$BASE_DIR"

  for environment in staging production; do
    local frontend_domain api_domain user group env_file certificate_dir
    if [[ "$environment" == staging ]]; then
      frontend_domain="$staging_frontend_domain"
      api_domain="$staging_api_domain"
    else
      frontend_domain="$production_frontend_domain"
      api_domain="$production_api_domain"
    fi
    user="$environment"
    create_environment_user "$environment"
    group="$(id -gn "$user")"
    env_file="$BASE_DIR/$environment/backend/.env"

    if [[ ! -e "$env_file" ]]; then
      install -o "$user" -g "$group" -m 0600 \
        "$SOURCE_ROOT/backend/.env.example" "$env_file"
    fi
    printf '%s\n' "$frontend_domain" > "$CONFIG_DIR/$environment-frontend.domain"
    printf '%s\n' "$api_domain" > "$CONFIG_DIR/$environment-api.domain"
    chmod 0600 "$CONFIG_DIR/$environment-frontend.domain" "$CONFIG_DIR/$environment-api.domain"
    write_frontend_environment "$environment"
    # Initialize the database credentials before writing managed settings.
    ensure_database "$environment"
    write_systemd_units "$environment"
    if [[ "$local_test" == true ]]; then
      ensure_local_certificate "$environment" "$frontend_domain" "$api_domain"
      certificate_dir="$CONFIG_DIR/local-certs/$environment"
      write_nginx_site "$environment" "$frontend_domain" "$api_domain" "$certificate_dir"
    else
      certificate_dir="/etc/letsencrypt/live/$frontend_domain"
      if [[ -s "$certificate_dir/fullchain.pem" && -s "$certificate_dir/privkey.pem" ]] \
        && certificate_covers_host "$certificate_dir/fullchain.pem" "$api_domain"; then
        write_nginx_site "$environment" "$frontend_domain" "$api_domain" "$certificate_dir"
      else
        write_nginx_site "$environment" "$frontend_domain" "$api_domain" "$certificate_dir" http
      fi
    fi
  done

  install_backup_schedule
  if [[ "$local_test" == false ]]; then
    install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
    cat > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx <<'HOOK'
#!/usr/bin/env bash
systemctl reload nginx.service
HOOK
    chmod 0750 /etc/letsencrypt/renewal-hooks/deploy/reload-nginx
  fi

  nginx -t
  systemctl reload nginx.service
  if [[ "$local_test" == false ]]; then
    for environment in staging production; do
      local frontend_domain api_domain certificate_dir
      frontend_domain="$(domain_for "$environment" frontend)"
      api_domain="$(domain_for "$environment" api)"
      certificate_dir="/etc/letsencrypt/live/$frontend_domain"
      if [[ ! -s "$certificate_dir/fullchain.pem" || ! -s "$certificate_dir/privkey.pem" ]] \
        || ! certificate_covers_host "$certificate_dir/fullchain.pem" "$api_domain"; then
        log "Requesting HTTPS certificate for $frontend_domain and $api_domain..."
        certbot certonly --webroot --webroot-path /var/www/html \
          --non-interactive --agree-tos --expand \
          --email "$email" --cert-name "$frontend_domain" \
          -d "$frontend_domain" -d "$api_domain"
      fi
    done
    for environment in staging production; do
      frontend_domain="$(domain_for "$environment" frontend)"
      api_domain="$(domain_for "$environment" api)"
      write_nginx_site "$environment" "$frontend_domain" "$api_domain" \
        "/etc/letsencrypt/live/$frontend_domain"
    done
    nginx -t
    systemctl reload nginx.service
  fi
  systemctl daemon-reload
  systemctl enable --now redis-server.service postgresql.service nginx.service
  if [[ "$local_test" == false ]]; then systemctl enable --now certbot.timer; fi
  systemctl enable --now delainah-db-backup.timer
  systemctl start delainah-db-backup.service

  if [[ "$local_test" == true ]]; then
    log "Local-test bootstrap complete (self-signed certificates)."
  else
    log "Host bootstrap complete."
  fi
  log "Deploy the application with:"
  log "  sudo $SCRIPT_DIR/deploy.sh deploy staging"
  log "  sudo $SCRIPT_DIR/deploy.sh deploy production"
}

deploy_environment() {
  local environment="$1"
  validate_environment "$environment"
  require_root "deploy $environment"

  [[ -f "$SOURCE_ROOT/backend/manage.py" && -f "$SOURCE_ROOT/frontend/package-lock.json" ]] \
    || die "Run this command from the project source tree."
  local domain user group app backend frontend bport fport
  domain="$(domain_for "$environment" frontend)"
  user="$environment"
  id "$user" >/dev/null 2>&1 || die "Missing service user '$user'; run bootstrap first."
  app="$BASE_DIR/$environment"
  backend="$app/backend"
  frontend="$app/frontend"
  bport="$(backend_port "$environment")"
  fport="$(frontend_port "$environment")"
  group="$(id -gn "$user")"

  install -d -o "$user" -g "$group" -m 0750 "$backend" "$frontend"
  log "Syncing source to the isolated $environment account..."
  rsync -a --delete --chown="$user:$group" \
    --exclude='/.env' \
    --exclude='/.venv/' \
    --exclude='/staticfiles/' \
    --exclude='/media/' \
    --exclude='/db.sqlite3' \
    "$SOURCE_ROOT/backend/" "$backend/"
  rsync -a --delete --chown="$user:$group" \
    --exclude='/.env.local' \
    --exclude='/node_modules/' \
    --exclude='/.next/' \
    "$SOURCE_ROOT/frontend/" "$frontend/"
  chown "$user:$group" "$app" "$backend" "$frontend"

  log "Installing backend dependencies..."
  runuser -u "$user" -- python3 -m venv "$backend/.venv"
  runuser -u "$user" -- "$backend/.venv/bin/python" -m pip install --upgrade pip
  runuser -u "$user" -- "$backend/.venv/bin/pip" install -r "$backend/requirements.txt"
  runuser -u "$user" -- "$backend/.venv/bin/python" -m pip check

  log "Installing and building the frontend..."
  runuser -u "$user" -- env \
    HOME="$app" NPM_CONFIG_CACHE="$app/.npm" \
    API_BASE_URL="http://127.0.0.1:$bport/api/v1" NODE_ENV=production \
    npm --prefix "$frontend" ci --include=dev
  runuser -u "$user" -- env \
    HOME="$app" NPM_CONFIG_CACHE="$app/.npm" \
    API_BASE_URL="http://127.0.0.1:$bport/api/v1" NODE_ENV=production \
    npm --prefix "$frontend" run build

  log "Checking Django configuration, applying migrations, and collecting static files..."
  runuser -u "$user" -- "$backend/.venv/bin/python" "$backend/manage.py" check --deploy
  runuser -u "$user" -- "$backend/.venv/bin/python" "$backend/manage.py" migrate --noinput
  runuser -u "$user" -- "$backend/.venv/bin/python" "$backend/manage.py" seed_rbac
  runuser -u "$user" -- "$backend/.venv/bin/python" "$backend/manage.py" seed_document_types
  runuser -u "$user" -- "$backend/.venv/bin/python" "$backend/manage.py" collectstatic --noinput
  setfacl -m u:www-data:--x "$app" "$backend"
  setfacl -R -m u:www-data:r-X "$backend/staticfiles"

  systemctl daemon-reload
  systemctl enable --now \
    "delainah-$environment-backend.service" \
    "delainah-$environment-frontend.service" \
    "delainah-$environment-celery-worker.service" \
    "delainah-$environment-celery-beat.service"
  systemctl restart \
    "delainah-$environment-backend.service" \
    "delainah-$environment-frontend.service" \
    "delainah-$environment-celery-worker.service" \
    "delainah-$environment-celery-beat.service"

  local ready=false
  for _ in $(seq 1 30); do
    if curl --fail --silent --show-error --output /dev/null \
      -H "Host: $domain" "http://127.0.0.1:$fport/"; then
      ready=true
      break
    fi
    sleep 1
  done
  [[ "$ready" == true ]] || {
    systemctl --no-pager --full status "delainah-$environment-frontend.service" || true
    die "$environment frontend did not become ready; inspect journalctl for service logs."
  }
  nginx -t
  systemctl reload nginx.service
  log "$environment frontend: https://$domain"
  log "$environment API: https://$(domain_for "$environment" api)/api/v1"
  log "Logs: sudo journalctl -u delainah-$environment-backend -u delainah-$environment-frontend -u delainah-$environment-celery-worker -u delainah-$environment-celery-beat -f"
}

show_status() {
  require_root "status"
  local environment
  if [[ "$#" -eq 1 ]]; then
    validate_environment "$1"
    systemctl --no-pager --full status \
      "delainah-$1-backend.service" "delainah-$1-frontend.service" \
      "delainah-$1-celery-worker.service" "delainah-$1-celery-beat.service"
  else
    for environment in staging production; do
      systemctl --no-pager --full status \
        "delainah-$environment-backend.service" "delainah-$environment-frontend.service" \
        "delainah-$environment-celery-worker.service" "delainah-$environment-celery-beat.service" || true
    done
    systemctl --no-pager --full status delainah-db-backup.timer
  fi
}

main() {
  [[ "$#" -ge 1 ]] || { usage; exit 2; }
  local command="$1"
  shift
  case "$command" in
    bootstrap) bootstrap "$@" ;;
    deploy)
      [[ "$#" -eq 1 ]] || { usage; exit 2; }
      deploy_environment "$1"
      ;;
    status)
      [[ "$#" -le 1 ]] || { usage; exit 2; }
      show_status "$@"
      ;;
    -h|--help|help) usage ;;
    *) usage; die "Unknown command: $command" ;;
  esac
}

main "$@"
