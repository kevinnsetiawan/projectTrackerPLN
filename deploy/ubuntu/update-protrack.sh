#!/usr/bin/env bash
# Perbarui instalasi native Pro-Track dari checkout sumber.
# Dipasang sebagai /usr/local/sbin/protrack-update (root:root 0755).
#
#   sudo protrack-update              # sinkron dari SOURCE_DIR + build + restart
#   sudo env GIT_PULL=1 protrack-update   # git pull --ff-only dulu (bila SOURCE_DIR repo git)
#
# Build berjalan sebagai root; layanan tetap berjalan sebagai user protrack
# dengan akses baca saja. Konfigurasi di /etc/protrack tidak diubah.
set -Eeuo pipefail

log()  { printf '\033[1;34m[protrack]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[gagal]\033[0m %s\n' "$*" >&2; exit 1; }
trap 'die "baris $LINENO: perintah gagal -> $BASH_COMMAND"' ERR

CONF=/etc/protrack/install.conf
[ -f "$CONF" ] || die "instalasi belum ada: $CONF tidak ditemukan (jalankan setup-protrack.sh)"
# shellcheck disable=SC1090
. "$CONF"

[ "$(id -u)" -eq 0 ] || die "jalankan sebagai root: sudo protrack-update"
[ -f "$SOURCE_DIR/package.json" ] || die "sumber kode tidak ditemukan di $SOURCE_DIR"

exec 9>/var/lock/protrack-update.lock
flock -n 9 || die "proses update lain sedang berjalan"

if [ "${GIT_PULL:-0}" = "1" ]; then
  [ -d "$SOURCE_DIR/.git" ] || die "GIT_PULL=1 tetapi $SOURCE_DIR bukan repo git"
  log "git pull --ff-only di $SOURCE_DIR"
  git -C "$SOURCE_DIR" pull --ff-only
fi

log "Menyalin kode ke $APP_DIR"
rsync -a --delete --chown=root:root \
  --exclude='.git/' --exclude='node_modules/' --exclude='dist/' \
  --exclude='.env' --exclude='.env.*' --exclude='*.log' \
  --exclude='.vercel/' --exclude='.DS_Store' \
  "$SOURCE_DIR"/ "$APP_DIR"/

cd "$APP_DIR"
log "npm ci"
npm ci --no-audit --no-fund --include=dev
log "npm run build"
npm run build
log "npm prune --omit=dev"
npm prune --omit=dev --no-audit --no-fund
chmod -R a+rX "$APP_DIR"
[ -f "$APP_DIR/dist/index.html" ] || die "build tidak menghasilkan dist/index.html"

log "Restart layanan protrack-api"
systemctl restart protrack-api.service

for _ in $(seq 1 45); do
  if curl -fsS --max-time 3 http://127.0.0.1:4000/api/auth/config >/dev/null 2>&1; then
    log "Update selesai; API sehat."
    exit 0
  fi
  sleep 1
done

journalctl -u protrack-api.service -n 60 --no-pager || true
die "API tidak sehat setelah update. Periksa log di atas."
