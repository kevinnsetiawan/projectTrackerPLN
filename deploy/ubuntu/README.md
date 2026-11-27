# Pro-Track di Ubuntu (native Node + systemd + PostgreSQL)

Panduan ini memasang Pro-Track langsung di Ubuntu tanpa Docker:

```
Internet ──▶ Nginx (80/443, TLS Let's Encrypt)
                ├── /            → /opt/protrack/app/dist  (SPA hasil build)
                └── /api/…       → 127.0.0.1:4000           (Express, systemd)
                                   └── PostgreSQL 127.0.0.1:5432/protrack
```

| Komponen | Lokasi |
| --- | --- |
| Kode aplikasi (root-owned, read-only untuk service) | `/opt/protrack/app` |
| Konfigurasi rahasia | `/etc/protrack/protrack.env` (`0640 root:protrack`) |
| Password DB & JWT | `/etc/protrack/db.password`, `/etc/protrack/jwt.secret` (`0600`) |
| Layanan API | `protrack-api.service` (user sistem `protrack`) |
| Site Nginx | `/etc/nginx/sites-available/protrack.conf` |
| Skrip update | `/usr/local/sbin/protrack-update` |
| Skrip backup | `/usr/local/sbin/protrack-backup` + timer harian 02:30 UTC |
| Backup | `/var/backups/protrack/*.dump` (retensi 7) |

Data bisnis (termasuk lampiran base64) **hanya** ada di PostgreSQL. Jangan pakai PGlite in-memory untuk produksi.

---

## 1. Prasyarat

- Ubuntu 22.04 / 24.04 / 26.04 LTS, akses `sudo`, RAM ≥ 2 GB (build Vite butuh ~1 GB).
- Domain dengan **A record** (dan AAAA bila ada IPv6) mengarah ke IP publik server.
- Port **80** dan **443** terbuka dari internet (Let's Encrypt butuh 80).
- Port 22 untuk SSH.

Cek DNS sebelum mulai (harus menampilkan IP server):

```bash
getent hosts protrack.contoh.com
```

> Instalasi ini membuat role & database PostgreSQL bernama `protrack`. Jangan jalankan pada server yang sudah menyimpan database Pro-Track lain.

---

## 2. Unggah kode ke server

Repo bersifat privat, pilih salah satu.

**A. Git clone dengan deploy key (disarankan untuk update rutin)**

```bash
sudo apt-get update && sudo apt-get install -y git
sudo mkdir -p /srv/protrack-src && sudo chown "$USER" /srv/protrack-src
ssh-keygen -t ed25519 -C "protrack-deploy" -f ~/.ssh/protrack_deploy -N ""
cat ~/.ssh/protrack_deploy.pub     # tambahkan sebagai Deploy Key (read-only) di GitHub
GIT_SSH_COMMAND="ssh -i ~/.ssh/protrack_deploy" \
  git clone git@github.com:udawidi/projectTrackerPLN.git /srv/protrack-src
```

**B. Salin arsip dari komputer Windows (tanpa Git di server)**

```powershell
# di Windows, dari root repo
git archive --format=tar.gz -o protrack.tar.gz HEAD
scp .\protrack.tar.gz user@IP-SERVER:/tmp/
```

```bash
# di server
sudo mkdir -p /srv/protrack-src
sudo tar -xzf /tmp/protrack.tar.gz -C /srv/protrack-src
sudo chown -R root:root /srv/protrack-src
```

---

## 3. Jalankan installer

```bash
cd /srv/protrack-src        # atau path checkout Anda
sudo bash deploy/ubuntu/setup-protrack.sh \
  --domain=protrack.contoh.com \
  --email=admin@contoh.com \
  --admin-email=admin@contoh.com \
  --admin-name="Admin Pro-Track"
```

Opsi lain:

| Opsi | Fungsi |
| --- | --- |
| `--skip-tls` | lewati Let's Encrypt (akses HTTP saja) |
| `--enable-ufw` | aktifkan UFW: OpenSSH + Nginx Full |
| `--reset-env` | tulis ulang `protrack.env` (mis. setelah ganti `PG_POOL_MAX`) |
| `--reset-admin-password` | buat ulang password admin di `/root/protrack-admin.txt` |
| `--source-dir=/path` | sumber kode selain root repo skrip |
| `--app-dir=/path` | direktori aplikasi selain `/opt/protrack/app` |

Skrip idempoten: aman dijalankan ulang. Password DB dan `JWT_SECRET` dibuat sekali dan tidak dirotasi otomatis, sehingga sesi dan data lama tetap valid.

Di akhir skrip, kredensial admin pertama ditulis ke `/root/protrack-admin.txt` (`0600`). **Pindahkan ke password manager lalu hapus file tersebut.**

---

## 4. Verifikasi

```bash
systemctl status protrack-api --no-pager
curl -fsS http://127.0.0.1:4000/api/auth/config      # registrationOpen:false
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:4000/api/projects   # 401
curl -I https://protrack.contoh.com                  # 200, HSTS setelah TLS
curl -I http://protrack.contoh.com                   # 301 → https
```

Pastikan port API tidak terbuka dari luar (harus `Connection refused`):

```bash
curl -m 3 http://IP-PUBLIK-SERVER:4000/api/auth/config
```

Bila UFW tidak diaktifkan oleh installer:

```bash
sudo ufw allow OpenSSH
sudo ufw allow 'Nginx Full'
sudo ufw enable
sudo ufw status
```

---

## 5. Setelah login

1. **Organisasi** — isi nama dan kode resmi Unit Induk serta UPT. Data contoh tidak dibuat otomatis.
2. **Pengguna** — tetapkan keanggotaan dan role per unit (Admin UPT/Unit Induk, Dalkon, Engineering, Vendor, Staff). Satu email boleh punya role berbeda di unit berbeda.
3. **Security Matrix** — hanya superadmin terverifikasi; ubah capability per jenis unit bila perlu.
4. Pastikan `REGISTRATION_OPEN=0` dan tidak ada akun demo.

### Catatan superadmin

`server/scripts/migrate-units.js --promote-verified-root` hanya mempromosikan identitas terverifikasi **`dilankanjut@gmail.com`**. Bila admin pertama memakai email lain, jangan mengubah skrip itu asal-asalan: gunakan email tersebut untuk akun root, atau jalankan operasional sebagai Admin Unit Induk yang diberi keanggotaan unit. Akses teknis root tanpa keanggotaan tetap tidak memberi akses proyek.

```bash
sudo -u protrack -H bash -c \
  'cd /opt/protrack/app && set -a && . /etc/protrack/protrack.env && set +a \
   && node server/scripts/migrate-units.js --promote-verified-root'
```

---

## 6. Update rilis

```bash
# dari checkout sumber yang sudah diperbarui (git pull manual)
sudo protrack-update

# atau biarkan skrip menarik commit terbaru lebih dulu
sudo env GIT_PULL=1 protrack-update
```

Alur: sinkron kode → `npm ci` → `npm run build` → `npm prune --omit=dev` → restart → health check. Konfigurasi di `/etc/protrack` tidak tersentuh. Bila health check gagal, log 60 baris terakhir dicetak.

Perubahan skema database pada rilis baru tetap memerlukan backup yang diuji restore lebih dulu (lihat bagian berikut).

---

## 7. Backup dan restore

```bash
sudo systemctl list-timers protrack-backup.timer
sudo systemctl start protrack-backup.service
sudo journalctl -u protrack-backup -n 30 --no-pager

ls -lh /var/backups/protrack/
```

- Format `pg_dump -Fc`, retensi 7 dump terbaru, batal bila ruang bebas < 5 GiB.
- Dump baru diverifikasi dengan `pg_restore -l` sebelum dump lama dihapus.

Uji restore ke database sementara (tidak menyentuh produksi):

```bash
sudo protrack-backup /var/backups/protrack/protrack-XXXXXXXXTXXXXXXZ.dump
```

Salin dump ke mesin lain secara berkala — backup di server yang sama bukan disaster recovery.

---

## 8. Log dan troubleshooting

```bash
journalctl -u protrack-api -f          # log aplikasi
journalctl -u nginx -n 100 --no-pager  # log nginx
tail -f /var/log/nginx/error.log
nginx -t
```

| Gejala | Penyebab umum | Tindakan |
| --- | --- | --- |
| 502 Bad Gateway | API mati / gagal start | `journalctl -u protrack-api -n 80`; cek `DATABASE_URL` & `JWT_SECRET` |
| Halaman putih, aset 404 | `dist/` tidak ada / build gagal | `sudo protrack-update`; cek `ls /opt/protrack/app/dist` |
| Login gagal, tabel users kosong | belum ada akun | buat admin: `node server/scripts/create-admin.js` (lihat bawah) |
| Realtime tidak jalan | SSE ter-buffer / koneksi putus | pastikan `location = /api/events/stream` dengan `proxy_buffering off` |
| certbot gagal | DNS belum mengarah / port 80 tertutup | perbaiki A record, `sudo certbot --nginx -d DOMAIN` |
| `EADDRINUSE` | port 4000 dipakai proses lain | `sudo ss -ltnp | grep 4000` |
| Perubahan tidak muncul | cache HTML | `expires -1` sudah aktif; hard refresh |

Buat/reset identitas admin (tidak memberi keanggotaan unit):

```bash
sudo -u protrack -H bash -c \
  'cd /opt/protrack/app && set -a && . /etc/protrack/protrack.env && set +a \
   && node server/scripts/create-admin.js admin@contoh.com "PasswordKuat123" "Nama Admin"'
```

---

## 9. Checklist keamanan

- [ ] `JWT_SECRET` acak ≥ 32 byte (dibuat installer) dan hanya di `/etc/protrack`.
- [ ] `protrack.env` `0640 root:protrack`; `db.password`/`jwt.secret` `0600 root`.
- [ ] `REGISTRATION_OPEN=0`, `SEED_DEMO=0`, tidak ada `DEMO_*_PASS` di produksi.
- [ ] API hanya listen `127.0.0.1:4000` (`HOST=127.0.0.1`).
- [ ] UFW aktif; hanya 22/80/443 terbuka.
- [ ] HTTPS aktif dan redirect HTTP → HTTPS.
- [ ] Timer backup aktif dan uji restore pernah lulus.
- [ ] `/root/protrack-admin.txt` dihapus setelah kredensial disimpan.
- [ ] `apt upgrade` terjadwal; reboot bila kernel/PostgreSQL diperbarui.

---

## 10. Menghapus instalasi

```bash
sudo systemctl disable --now protrack-api protrack-backup.timer
sudo rm -f /etc/systemd/system/protrack-api.service \
           /etc/systemd/system/protrack-backup.service \
           /etc/systemd/system/protrack-backup.timer
sudo systemctl daemon-reload
sudo rm -f /etc/nginx/sites-enabled/protrack.conf /etc/nginx/sites-available/protrack.conf
sudo nginx -t && sudo systemctl reload nginx
# data tetap disimpan sampai Anda menghapusnya secara sadar:
#   sudo -u postgres dropdb protrack && sudo -u postgres dropuser protrack
#   sudo rm -rf /opt/protrack /etc/protrack /var/backups/protrack
```

Jangan hapus database sebelum backup terbaru diverifikasi.
