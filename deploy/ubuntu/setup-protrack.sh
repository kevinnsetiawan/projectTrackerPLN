#!/usr/bin/env bash
# ============================================================================
# PLN Pro-Track — instalasi produksi di Ubuntu (native)
#
#   Node.js (systemd) + PostgreSQL lokal + Nginx reverse proxy + Let's Encrypt
#
# Pemakaian (dari root checkout repo, sebagai root):
#
#   sudo bash deploy/ubuntu/setup-protrack.sh \
#     --domain=protrack.contoh.com --email=admin@contoh.com \
#     --admin-email=admin@contoh.com
#
# Skrip ini idempoten: aman dijalankan ulang untuk memperbaiki instalasi.
# Rahasia (password DB, JWT_SECRET) dibuat sekali dan tidak diubah pada
# eksekusi berikutnya kecuali diminta eksplisit.
#
# Opsi:
#   --domain=DOMAIN          domain publik (wajib)
#   --email=EMAIL            email pendaftaran Let's Encrypt (wajib kecuali --skip-tls)
#   --admin-email=EMAIL      buat identitas admin pertama (opsional)
#   --admin-name=NAMA        nama tampilan admin (default: Administrator)
#   --skip-tls               jangan pasang sertifikat (akses via HTTP saja)
#   --reset-env              tulis ulang /etc/protrack/protrack.env
#   --reset-admin-password   buat ulang password admin (menimpa file kredensial)
#   --enable-ufw             aktifkan firewall UFW (OpenSSH + Nginx)
#   --source-dir=PATH        sumber kode (default: root repo skrip ini)
#   --app-dir=PATH           direktori aplikasi (default: /opt/protrack/app)
#
# Jangan menjalankan skrip ini pada server yang sudah memakai database
# Pro-Track lain: skrip membuat role/database baru bernama "protrack".
# ============================================================================
set -Eeuo pipefail

log()  { printf '\033[1;34m[protrack]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[peringatan]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[gagal]\033[0m %s\n' "$*" >&2; exit 1; }
trap 'die "baris $LINENO: perintah gagal -> $BASH_COMMAND"' ERR

# ---------------------------------------------------------------- parameter
DOMAIN="${DOMAIN:-}"
CERTBOT_EMAIL="${CERTBOT_EMAIL:-}"
ADMIN_EMAIL="${ADMIN_EMAIL:-}"
ADMIN_NAME="${ADMIN_NAME:-Administrator}"
SKIP_TLS="${SKIP_TLS:-0}"
RESET_ENV="${RESET_ENV:-0}"
RESET_ADMIN_PASSWORD="${RESET_ADMIN_PASSWORD:-0}"
ENABLE_UFW="${ENABLE_UFW:-0}"
SOURCE_DIR="${SOURCE_DIR:-}"

usage() {
  sed -n '2,31p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

for arg in "$@"; do
  case "$arg" in
    --domain=*)             DOMAIN="${arg#*=}" ;;
    --email=*)              CERTBOT_EMAIL="${arg#*=}" ;;
    --admin-email=*)        ADMIN_EMAIL="${arg#*=}" ;;
    --admin-name=*)         ADMIN_NAME="${arg#*=}" ;;
    --source-dir=*)         SOURCE_DIR="${arg#*=}" ;;
    --app-dir=*)            APP_DIR="${arg#*=}" ;;
    --skip-tls)             SKIP_TLS=1 ;;
    --reset-env)            RESET_ENV=1 ;;
    --reset-admin-password) RESET_ADMIN_PASSWORD=1 ;;
    --enable-ufw)           ENABLE_UFW=1 ;;
    -h|--help)              usage; exit 0 ;;
    *)                      die "argumen tidak dikenal: $arg (lihat --help)" ;;
  esac
done

APP_USER="protrack"
APP_DIR="${APP_DIR:-/opt/protrack/app}"
CONF_DIR="/etc/protrack"
ENV_FILE="$CONF_DIR/protrack.env"
DB_NAME="protrack"
DB_USER="protrack"

# ---------------------------------------------------------------- prasyarat
[ "$(id -u)" -eq 0 ] || die "jalankan sebagai root: sudo bash $0 ..."
[ -n "$DOMAIN" ] || die "domain wajib diisi: --domain=protrack.contoh.com"
[[ "$DOMAIN" =~ ^[a-zA-Z0-9.-]+$ ]] || die "format domain tidak valid: $DOMAIN"
[[ "$ADMIN_NAME" =~ ^[[:alnum:][:space:]._-]+$ ]] \
  || die "nama admin hanya boleh huruf, angka, spasi, titik, garis bawah, dan strip"
[[ "$APP_DIR" = /* ]] || die "--app-dir harus berupa path absolut"
[[ "$APP_DIR" != *"'"* ]] || die "--app-dir tidak boleh memuat tanda kutip tunggal"

if [ "$SKIP_TLS" != "1" ]; then
  [ -n "$CERTBOT_EMAIL" ] || die "email Let's Encrypt wajib: --email=admin@contoh.com (atau pakai --skip-tls)"
  [[ "$CERTBOT_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] \
    || die "format email Let's Encrypt tidak valid: $CERTBOT_EMAIL"
fi
if [ -n "$ADMIN_EMAIL" ]; then
  [[ "$ADMIN_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] \
    || die "format --admin-email tidak valid: $ADMIN_EMAIL"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_DIR="${SOURCE_DIR:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
[ -f "$SOURCE_DIR/package.json" ] || die "sumber kode tidak ditemukan di $SOURCE_DIR (pakai --source-dir=PATH)"
[ -f "$SOURCE_DIR/package-lock.json" ] || die "package-lock.json tidak ada di $SOURCE_DIR (npm ci membutuhkannya)"
[ -f "$SCRIPT_DIR/protrack-api.service" ] || die "template systemd hilang: $SCRIPT_DIR/protrack-api.service"
[ -f "$SCRIPT_DIR/nginx-protrack.conf" ] || die "template nginx hilang: $SCRIPT_DIR/nginx-protrack.conf"

# shellcheck disable=SC1091
. /etc/os-release
[ "${ID:-}" = "ubuntu" ] || die "skrip ini untuk Ubuntu (terdeteksi: ${ID:-unknown}). Lihat docs/self-host.md untuk jalur Docker."
OS_MAJOR="${VERSION_ID%%.*}"
[ "${OS_MAJOR:-0}" -ge 22 ] 2>/dev/null || die "butuh Ubuntu 22.04 atau lebih baru (terdeteksi: ${VERSION_ID:-?})"

export DEBIAN_FRONTEND=noninteractive
log "Target: Ubuntu ${VERSION_ID} • domain ${DOMAIN} • aplikasi ${APP_DIR}"

# ---------------------------------------------------------------- 1. paket
log "Langkah 1/10 — memasang paket dasar"
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  ca-certificates curl gnupg git rsync openssl sudo ufw \
  nginx postgresql postgresql-contrib certbot python3-certbot-nginx

ensure_node() {
  local major=0
  if command -v node >/dev/null 2>&1; then
    major="$(node -p 'Number(process.versions.node.split(".")[0])')"
  fi
  if [ "$major" -ge 20 ]; then
    log "Node.js $(node -v) sudah tersedia"
    return 0
  fi
  log "Memasang Node.js 22 (NodeSource)"
  if install -d -m 0755 /etc/apt/keyrings \
     && curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
        | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg \
     && printf 'deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main\n' \
        > /etc/apt/sources.list.d/nodesource.list \
     && apt-get update -qq \
     && apt-get install -y -qq nodejs; then
    :
  else
    warn "NodeSource tidak dapat dipakai; mencoba paket Node.js dari repo Ubuntu"
    rm -f /etc/apt/sources.list.d/nodesource.list
    apt-get update -qq
    apt-get install -y -qq nodejs npm || die "Node.js tidak dapat dipasang"
  fi
  major="$(node -p 'Number(process.versions.node.split(".")[0])')"
  [ "$major" -ge 20 ] || die "Node.js >= 20 dibutuhkan (terpasang: $(node -v))"
  log "Node.js $(node -v) terpasang"
}
ensure_node
command -v npm >/dev/null 2>&1 || die "npm tidak ditemukan setelah instalasi Node.js"

# ---------------------------------------------------------------- 2. akun
log "Langkah 2/10 — menyiapkan akun layanan $APP_USER"
if ! id -u "$APP_USER" >/dev/null 2>&1; then
  useradd --system --user-group --home-dir /var/lib/protrack --create-home \
    --shell /usr/sbin/nologin "$APP_USER"
  log "Akun sistem $APP_USER dibuat"
else
  log "Akun sistem $APP_USER sudah ada"
fi
install -d -m 0750 -o root -g "$APP_USER" "$CONF_DIR"
install -d -m 0755 -o root -g root /opt/protrack

# ---------------------------------------------------------------- 3. rahasia
log "Langkah 3/10 — menyiapkan rahasia (sekali, tidak dirotasi otomatis)"
if [ ! -s "$CONF_DIR/db.password" ]; then
  umask 077
  openssl rand -hex 24 > "$CONF_DIR/db.password"
fi
if [ ! -s "$CONF_DIR/jwt.secret" ]; then
  umask 077
  openssl rand -hex 48 > "$CONF_DIR/jwt.secret"
fi
chown root:root "$CONF_DIR/db.password" "$CONF_DIR/jwt.secret"
chmod 0600 "$CONF_DIR/db.password" "$CONF_DIR/jwt.secret"
DB_PASS="$(tr -d '\r\n' < "$CONF_DIR/db.password")"
JWT_SECRET="$(tr -d '\r\n' < "$CONF_DIR/jwt.secret")"
# Bila env sudah ada, DATABASE_URL di dalamnya adalah sumber kebenaran: pakai
# password tersebut agar role database dan aplikasi tidak pernah berbeda.
if [ -f "$ENV_FILE" ]; then
  env_pass="$(sed -n 's|^DATABASE_URL=postgresql://[^:]*:\([^@]*\)@.*|\1|p' "$ENV_FILE" | head -n1)"
  if [ -n "$env_pass" ]; then
    DB_PASS="$env_pass"
    printf '%s\n' "$DB_PASS" > "$CONF_DIR/db.password"
    chmod 0600 "$CONF_DIR/db.password"
  fi
fi
[ "${#DB_PASS}" -ge 32 ] || die "file $CONF_DIR/db.password tidak valid"
[ "${#JWT_SECRET}" -ge 32 ] || die "file $CONF_DIR/jwt.secret tidak valid"

# ---------------------------------------------------------------- 4. postgres
log "Langkah 4/10 — menyiapkan PostgreSQL lokal"
systemctl enable --now postgresql >/dev/null 2>&1 || systemctl start postgresql
for _ in $(seq 1 30); do
  if pg_isready -q; then break; fi
  sleep 1
done
pg_isready -q || die "PostgreSQL tidak siap menerima koneksi"

role_exists="$(sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='${DB_USER}'")"
if [ "$role_exists" = "1" ]; then
  sudo -u postgres psql -v ON_ERROR_STOP=1 -q <<SQL
ALTER ROLE ${DB_USER} WITH LOGIN PASSWORD '${DB_PASS}';
SQL
  log "Role database ${DB_USER} disinkronkan dengan password tersimpan"
else
  sudo -u postgres psql -v ON_ERROR_STOP=1 -q <<SQL
CREATE ROLE ${DB_USER} WITH LOGIN PASSWORD '${DB_PASS}';
SQL
  log "Role database ${DB_USER} dibuat"
fi

db_exists="$(sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'")"
if [ "$db_exists" = "1" ]; then
  log "Database ${DB_NAME} sudah ada (data dipertahankan)"
else
  sudo -u postgres createdb -O "$DB_USER" "$DB_NAME"
  log "Database ${DB_NAME} dibuat"
fi

PGPASSWORD="$DB_PASS" psql -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" -tAc 'SELECT 1' >/dev/null \
  || die "koneksi TCP PostgreSQL gagal (periksa pg_hba.conf untuk 127.0.0.1)"

# ---------------------------------------------------------------- 5. env
log "Langkah 5/10 — menulis konfigurasi runtime"
if [ -f "$ENV_FILE" ] && [ "$RESET_ENV" != "1" ]; then
  log "Mempertahankan $ENV_FILE yang sudah ada (pakai --reset-env untuk menulis ulang)"
else
  umask 027
  cat > "$ENV_FILE" <<EOF
# Dikelola oleh deploy/ubuntu/setup-protrack.sh — jangan commit ke Git.
NODE_ENV=production
PORT=4000
HOST=127.0.0.1
DB_DRIVER=pg
DATABASE_URL=postgresql://${DB_USER}:${DB_PASS}@127.0.0.1:5432/${DB_NAME}
DB_SSL=0
PG_POOL_MAX=5
JWT_SECRET=${JWT_SECRET}
SEED_DEMO=0
READ_AUTH=1
REGISTRATION_OPEN=0
TRUST_PROXY=loopback
CORS_ORIGIN=
FONNTE_TOKEN=
FONNTE_TARGET=
EOF
  log "Konfigurasi ditulis ke $ENV_FILE"
fi
chown root:"$APP_USER" "$ENV_FILE"
chmod 0640 "$ENV_FILE"

# ---------------------------------------------------------------- 6. kode
log "Langkah 6/10 — menyalin kode sumber ke $APP_DIR"
install -d -m 0755 -o root -g root "$APP_DIR"
rsync -a --delete --chown=root:root \
  --exclude='.git/' --exclude='node_modules/' --exclude='dist/' \
  --exclude='.env' --exclude='.env.*' --exclude='*.log' \
  --exclude='.vercel/' --exclude='.DS_Store' \
  "$SOURCE_DIR"/ "$APP_DIR"/

# ---------------------------------------------------------------- 7. build
log "Langkah 7/10 — instalasi dependensi dan build frontend"
cd "$APP_DIR"
npm ci --no-audit --no-fund --include=dev
npm run build
npm prune --omit=dev --no-audit --no-fund
chmod -R a+rX "$APP_DIR"
[ -f "$APP_DIR/dist/index.html" ] || die "build tidak menghasilkan dist/index.html"

# ---------------------------------------------------------------- 8. systemd
log "Langkah 8/10 — memasang dan menjalankan layanan protrack-api"
NODE_BIN="$(command -v node)"
sed -e "s|__NODE_BIN__|${NODE_BIN}|g" \
    -e "s|__APP_DIR__|${APP_DIR}|g" \
    -e "s|__ENV_FILE__|${ENV_FILE}|g" \
    -e "s|__APP_USER__|${APP_USER}|g" \
    "$SCRIPT_DIR/protrack-api.service" > /etc/systemd/system/protrack-api.service
chmod 0644 /etc/systemd/system/protrack-api.service
systemctl daemon-reload
systemctl enable protrack-api.service >/dev/null 2>&1
systemctl restart protrack-api.service

health_ok=0
for _ in $(seq 1 45); do
  if curl -fsS --max-time 3 http://127.0.0.1:4000/api/auth/config >/dev/null 2>&1; then
    health_ok=1; break
  fi
  sleep 1
done
if [ "$health_ok" != "1" ]; then
  warn "API belum merespons. Cuplikan log:"
  journalctl -u protrack-api.service -n 60 --no-pager || true
  die "layanan protrack-api gagal sehat"
fi
log "API sehat di 127.0.0.1:4000"

# ---------------------------------------------------------------- 9. nginx
log "Langkah 9/10 — mengonfigurasi Nginx"
sed -e "s|__DOMAIN__|${DOMAIN}|g" \
    -e "s|__APP_DIR__|${APP_DIR}|g" \
    "$SCRIPT_DIR/nginx-protrack.conf" > /etc/nginx/sites-available/protrack.conf
chmod 0644 /etc/nginx/sites-available/protrack.conf
ln -sfn /etc/nginx/sites-available/protrack.conf /etc/nginx/sites-enabled/protrack.conf
nginx -t
systemctl enable nginx >/dev/null 2>&1
systemctl reload nginx
log "Nginx menyajikan SPA dan mem-proxy /api/ ke 127.0.0.1:4000"

if [ "$SKIP_TLS" != "1" ]; then
  if getent hosts "$DOMAIN" >/dev/null 2>&1; then
    log "DNS $DOMAIN ter-resolve; meminta sertifikat Let's Encrypt"
  else
    warn "DNS $DOMAIN belum ter-resolve dari server ini — certbot kemungkinan gagal"
  fi
  if certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos \
       --email "$CERTBOT_EMAIL" --redirect; then
    log "HTTPS aktif: https://$DOMAIN"
  else
    warn "certbot gagal. Perbaiki DNS A record + port 80, lalu jalankan:"
    warn "  certbot --nginx -d $DOMAIN"
  fi
else
  warn "TLS dilewati (--skip-tls); aplikasi hanya tersedia via HTTP"
fi

# ---------------------------------------------------------------- 10. admin
log "Langkah 10/10 — identitas admin dan skrip operasional"
if [ -n "$ADMIN_EMAIL" ]; then
  if [ -s /root/protrack-admin.txt ] && [ "$RESET_ADMIN_PASSWORD" != "1" ]; then
    log "Kredensial admin sudah ada di /root/protrack-admin.txt (tidak direset)"
  else
    ADMIN_PASS="$(openssl rand -hex 16)"
    sudo -u "$APP_USER" -H bash -c \
      "cd '${APP_DIR}' && set -a && . '${ENV_FILE}' && set +a && node server/scripts/create-admin.js '${ADMIN_EMAIL}' '${ADMIN_PASS}' '${ADMIN_NAME}'"
    umask 077
    printf 'email=%s\npassword=%s\n' "$ADMIN_EMAIL" "$ADMIN_PASS" > /root/protrack-admin.txt
    chmod 0600 /root/protrack-admin.txt
    log "Akun admin ${ADMIN_EMAIL} dibuat; kredensial di /root/protrack-admin.txt (0600)"
  fi
else
  warn "Tanpa --admin-email belum ada akun untuk login. Buat nanti dengan:"
  warn "  sudo -u protrack -H bash -c 'cd $APP_DIR && set -a && . $ENV_FILE && set +a && node server/scripts/create-admin.js <email> <password>'"
fi

install -m 0755 -o root -g root "$SCRIPT_DIR/update-protrack.sh" /usr/local/sbin/protrack-update
install -m 0755 -o root -g root "$SCRIPT_DIR/backup-protrack.sh" /usr/local/sbin/protrack-backup
install -m 0644 -o root -g root "$SCRIPT_DIR/protrack-backup.service" /etc/systemd/system/protrack-backup.service
install -m 0644 -o root -g root "$SCRIPT_DIR/protrack-backup.timer"   /etc/systemd/system/protrack-backup.timer
systemctl daemon-reload
systemctl enable --now protrack-backup.timer >/dev/null 2>&1

cat > "$CONF_DIR/install.conf" <<EOF
SOURCE_DIR="${SOURCE_DIR}"
APP_DIR="${APP_DIR}"
APP_USER="${APP_USER}"
ENV_FILE="${ENV_FILE}"
DOMAIN="${DOMAIN}"
EOF
chmod 0644 "$CONF_DIR/install.conf"

if [ "$ENABLE_UFW" = "1" ]; then
  log "Mengaktifkan UFW (OpenSSH + Nginx)"
  ufw allow OpenSSH >/dev/null
  ufw allow 'Nginx Full' >/dev/null
  ufw --force enable >/dev/null
else
  warn "UFW tidak diaktifkan. Bila ingin: ufw allow OpenSSH && ufw allow 'Nginx Full' && ufw enable"
fi

# ---------------------------------------------------------------- ringkasan
SCHEME="http"
if [ "$SKIP_TLS" != "1" ]; then SCHEME="https"; fi
cat <<EOF

============================================================
 Instalasi Pro-Track selesai
============================================================
 Aplikasi   : ${APP_DIR}
 Konfigurasi: ${ENV_FILE} (0640 root:${APP_USER})
 Layanan    : systemctl status protrack-api
 Log        : journalctl -u protrack-api -f
 Web        : ${SCHEME}://${DOMAIN}
 Kesehatan  : curl -fsS http://127.0.0.1:4000/api/auth/config
 Backup     : systemctl list-timers protrack-backup.timer
              /var/backups/protrack/
 Update     : sudo protrack-update

 Langkah manual berikutnya:
 1. Login, lalu isi nama/kode Unit Induk dan UPT di menu Organisasi.
 2. Tetapkan keanggotaan + role setiap akun (Admin UPT/Unit Induk,
    Dalkon, Engineering, Vendor, Staff) melalui menu Pengguna.
 3. Verifikasi: curl -i http://127.0.0.1:4000/api/projects -> 401.
 4. Pastikan registrasi tetap tertutup (REGISTRATION_OPEN=0).
============================================================
EOF
