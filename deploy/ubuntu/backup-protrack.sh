#!/usr/bin/env bash
# Backup harian PostgreSQL Pro-Track (custom format, siap pg_restore).
# Dipasang sebagai /usr/local/sbin/protrack-backup (root:root 0755).
#
#   sudo protrack-backup
#   sudo protrack-backup /path/ke/dump.dump     # restore ke database sementara
set -Eeuo pipefail

DEST="${BACKUP_DIR:-/var/backups/protrack}"
KEEP="${BACKUP_KEEP:-7}"
MIN_FREE_GIB="${BACKUP_MIN_FREE_GIB:-5}"
DB_NAME="${DB_NAME:-protrack}"

log() { printf '\033[1;34m[protrack-backup]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[gagal]\033[0m %s\n' "$*" >&2; exit 1; }
trap 'die "baris $LINENO: perintah gagal -> $BASH_COMMAND"' ERR

# ---------------------------------------------------------------- restore mode
if [ "$#" -ge 1 ]; then
  dump="$1"
  [ -s "$dump" ] || die "dump tidak ditemukan/kosong: $dump"
  tmpdb="protrack_restore_$(date -u +%Y%m%d%H%M%S)"
  log "Uji restore $dump -> database sementara $tmpdb"
  sudo -u postgres createdb "$tmpdb"
  trap 'sudo -u postgres dropdb --if-exists "$tmpdb" >/dev/null 2>&1 || true' EXIT
  sudo -u postgres pg_restore --no-owner --exit-on-error -d "$tmpdb" < "$dump"
  ok="$(sudo -u postgres psql -d "$tmpdb" -tAc \
    "SELECT CASE WHEN to_regclass('public.users') IS NOT NULL AND (SELECT count(*) FROM users) > 0 THEN 1 ELSE 0 END")"
  [ "$ok" = "1" ] || die "restore berhasil tetapi tabel users kosong/tidak ada"
  log "Uji restore lulus: $dump"
  exit 0
fi

# ---------------------------------------------------------------- backup mode
[ "$(id -u)" -eq 0 ] || die "jalankan sebagai root"
exec 9>/var/lock/protrack-backup.lock
flock -n 9 || { log "backup lain sedang berjalan; dilewati"; exit 0; }

install -d -m 0700 "$DEST"
free_kib="$(df -Pk "$DEST" | awk 'NR==2 {print $4}')"
[ "${free_kib:-0}" -ge $((MIN_FREE_GIB * 1024 * 1024)) ] \
  || die "ruang bebas < ${MIN_FREE_GIB} GiB di $DEST"

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
final="$DEST/protrack-$stamp.dump"
tmp="$final.tmp"
trap 'rm -f "$tmp"' EXIT

log "pg_dump $DB_NAME -> $final"
sudo -u postgres pg_dump -Fc --no-owner --no-privileges -d "$DB_NAME" > "$tmp"
[ -s "$tmp" ] || { rm -f "$tmp"; die "dump kosong"; }
pg_restore -l "$tmp" >/dev/null || { rm -f "$tmp"; die "dump tidak valid"; }
chmod 0600 "$tmp"
mv "$tmp" "$final"
sha256sum "$final" > "$final.sha256"
log "Dump valid: $(du -h "$final" | cut -f1)"

# Retensi: hanya menghapus setelah dump baru valid.
mapfile -t dumps < <(ls -1t "$DEST"/protrack-*.dump 2>/dev/null || true)
if [ "${#dumps[@]}" -gt "$KEEP" ]; then
  for old in "${dumps[@]:$KEEP}"; do
    log "Menghapus dump lama: $(basename "$old")"
    rm -f "$old" "$old.sha256"
  done
fi
log "Selesai. Jumlah dump tersimpan: $(ls -1 "$DEST"/protrack-*.dump | wc -l)"
