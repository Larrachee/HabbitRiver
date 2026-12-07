# SOP Penanganan Insiden HabitRiver

Versi 1.0. Berlaku untuk VM HabitRiver (Docker Compose: `backend`, `frontend`/Nginx, `mongo`), diakses lewat Tailscale.
Isi kolom **[ISI]** dengan nama sebenarnya sebelum dikumpulkan.

## 1. Peran

| Peran | Tugas | Orang |
|---|---|---|
| Incident Commander | memutuskan tingkat insiden, containment, dan kapan pulih | [ISI] |
| Operator monitoring | memantau Grafana, Snort, dan Glances; menerima notifikasi Telegram | [ISI] |
| Operator aplikasi | menjalankan deploy, rollback, dan perbaikan kode | [ISI] |

Satu orang boleh memegang lebih dari satu peran. Kanal komunikasi: grup Telegram tim.

## 2. Tingkat insiden dan target waktu

| Tingkat | Contoh | Mulai ditangani | Pulih |
|---|---|---|---|
| **SEV1** | aplikasi mati, dugaan kompromi server/akun admin, data bocor | 15 menit | 1 jam |
| **SEV2** | serangan aktif yang tertahan kontrol (brute force sampai 429, injection ditolak 400) | 1 jam | 4 jam |
| **SEV3** | pemindaian jaringan, percobaan yang tidak menembus, CVE baru | hari kerja berikutnya | 3 hari |

Alert `critical` di monitoring dianggap SEV1 sampai terbukti sebaliknya. `warning` dianggap SEV2 atau SEV3 sesuai isinya.

## 3. Sumber deteksi

| Sumber | Apa yang dilihat | Di mana |
|---|---|---|
| Snort IDS | brute force (T-01), injection (T-06), pemindaian (T-15), 403 berulang (T-04) | `sudo grep "HR T-" /var/log/snort/alert \| tail -30`, atau Grafana → Explore → `{job="snort"} \|= "HR T-"` |
| Grafana (Loki) | log terpusat, alert ke Telegram | `http://100.118.205.63:3000` |
| Glances | CPU, RAM, disk, container secara real-time | `http://100.118.205.63:61208` |
| Pipeline CI/CD | CVE baru, secret bocor, temuan SAST/IaC | tab Actions di GitHub, notifikasi Dependabot |
| UFW dan SSH | koneksi ditolak, login SSH gagal | `/var/log/ufw.log`, `/var/log/auth.log` |

## 4. Alur umum (semua insiden)

1. **Deteksi dan catat.** Tulis waktu pertama kali alert muncul (jam:menit). Ini dasar penghitungan MTTD.
2. **Triase (maks 10 menit).** Tetapkan tingkat (bagian 2), tunjuk Incident Commander, kabari grup Telegram.
3. **Amankan bukti dulu** sebelum mengubah apa pun (bagian 8).
4. **Containment.** Hentikan penyebaran dengan tindakan paling kecil yang cukup (playbook di bagian 5).
5. **Eradikasi.** Hilangkan penyebab: perbaiki kode atau konfigurasi, ganti rahasia, tambal dependency.
6. **Pemulihan.** Kembalikan layanan (rollback atau deploy perbaikan), lalu verifikasi (bagian 6).
7. **Review (maks 2 hari setelah pulih).** Isi template bagian 9 dan perbarui threat model atau aturan deteksi bila perlu.

## 5. Playbook per skenario

### A. Brute force login (T-01), alert `HR T-01`, respons 401/429
- Konfirmasi: `sudo grep "T-01" /var/log/snort/alert | tail -20`. Sumber serangan ada di kolom `IP:port ->`.
- Kontrol yang sudah bekerja: rate limit login 10 percobaan per 15 menit per IP (backend menjawab 429).
- Containment bila serangan terus berlanjut: `sudo ufw insert 1 deny from <IP-penyerang>`. Untuk sumber dari jaringan Tailscale, cabut juga perangkatnya di admin console Tailscale.
- Cek apakah ada login yang **berhasil** dari IP itu: `docker compose logs backend | grep -i login | tail -50`. Bila ya, perlakukan sebagai kompromi akun (playbook E).
- Pemulihan: tidak perlu restart. Reset jatah rate limit hanya untuk uji internal: `docker compose restart backend`.

### B. Injection (T-06), alert `HR T-06`
- Konfirmasi respons: permintaan normal ke API yang diserang harus dijawab `400 Input tidak valid` (validasi Zod dan sanitasi operator Mongo).
- Periksa log backend dan Nginx pada waktu alert: `docker compose logs --since 30m backend frontend`.
- **Bila ada respons 200 untuk payload berisi `$ne`, `$gt`, dan sejenisnya, anggap kontrol gagal** (SEV1): lanjut ke playbook E dan perbaiki validasi di `backend/src`.
- Bila semua ditolak 400: catat sebagai SEV2, blokir IP penyerang bila berulang (perintah UFW di playbook A).

### C. Pemindaian jaringan (T-15), alert `HR T-15`
- Konfirmasi sumber dan port yang disentuh: `sudo grep "T-15" /var/log/snort/alert | tail`, `sudo grep UFW /var/log/ufw.log | tail -30`.
- Sumber dikenal (anggota tim sedang menguji): catat, tidak ada tindakan lain.
- Sumber tidak dikenal: blokir (`ufw insert 1 deny from <IP>`), pastikan hanya port 8080 yang terbuka (`sudo ss -tlnp`) dan UFW aktif (`sudo ufw status verbose`).

### D. Aplikasi mati atau tidak sehat (SEV1)
1. Lihat kondisi: `cd ~/habitriver && docker compose ps` dan `curl -s http://127.0.0.1:8080/api/health`.
2. Cari penyebab: `docker compose logs --tail 100 backend`, `df -h /`, `free -h`.
3. **Bila baru ada deploy:** `bash infra/rollback/rollback.sh`. Rollback memeriksa health sendiri dan membackup database lebih dulu. Lihat riwayat dengan `bash infra/rollback/rollback.sh --list`.
4. Bila bukan karena deploy: `docker compose up -d` (menyalakan container yang mati). Bila `mongo` korup, pulihkan dari backup (bagian 7).
5. Belum pulih dalam 15 menit: eskalasi ke Incident Commander dan putuskan apakah layanan diumumkan tidak tersedia.
- Catatan: setelah rollback, repo di VM berada pada commit lama. Jangan `git pull` begitu saja; perbaiki kodenya, push, lalu `bash infra/rollback/deploy.sh`.

### E. Dugaan kompromi akun atau server (SEV1)
1. **Bukti dulu** (bagian 8).
2. Containment: matikan jalur masuk publik dengan `docker compose stop frontend` (aplikasi offline, data utuh).
3. Putar semua rahasia: `JWT_SECRET` di `.env` (membatalkan semua token aktif), `ADMIN_PASSWORD`, token GitHub, dan kunci SSH bila perlu. Lalu `docker compose up -d`.
4. Periksa akses SSH: `last -a | head`, `sudo grep -E "Accepted|Failed" /var/log/auth.log | tail -50`.
5. Bila server dicurigai: bangun ulang dari image bersih (`docker compose build --no-cache`), dan pertimbangkan membuat ulang VM.
6. Nyalakan kembali `docker compose start frontend`, verifikasi (bagian 6).

### F. Kerentanan baru dari pipeline (Trivy, npm audit, Dependabot)
- Terima notifikasi, tetapkan SEV3 (SEV2 bila exploit publik dan paket dipakai langsung).
- Perbarui dependency atau image dasar, buka PR, tunggu pipeline hijau, lalu deploy dengan `bash infra/rollback/deploy.sh`.

## 6. Verifikasi pemulihan

```bash
bash infra/verify-vm.sh        # semua baris PASS, dan smoke test keamanan lulus
curl -s http://127.0.0.1:8080/api/health
```
Pantau 30 menit setelah pulih: tidak ada alert baru di Grafana dan Telegram.

## 7. Rollback dan backup data

| Tindakan | Perintah |
|---|---|
| Deploy dengan rollback otomatis | `bash infra/rollback/deploy.sh` |
| Rollback manual ke deploy sukses sebelumnya | `bash infra/rollback/rollback.sh` |
| Rollback ke commit tertentu | `bash infra/rollback/rollback.sh <commit>` |
| Lihat riwayat deploy sukses | `bash infra/rollback/rollback.sh --list` |
| Latihan rollback (aplikasi mati 2-4 menit) | `bash infra/rollback/demo-rollback.sh` |

`deploy.sh` membackup MongoDB sebelum deploy (5 terakhir, di `infra/rollback/state/backups/`), memeriksa `/api/health` tiga kali berturut-turut, dan bila gagal otomatis kembali ke versi sebelumnya. Kode keluar: 0 sukses, 1 gagal tapi rollback berhasil, 2 rollback juga gagal (intervensi manual), 3 tidak dijalankan.

Pulihkan data dari backup (hanya bila data rusak, bukan karena kode):
```bash
docker compose exec -T mongo sh -c 'mongorestore --archive --gzip --drop --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin' < infra/rollback/state/backups/<berkas>.archive.gz
```

## 8. Pengumpulan bukti (sebelum mengubah apa pun)

```bash
D=~/bukti-$(date +%Y%m%d-%H%M); mkdir -p $D && cd ~/habitriver
docker compose logs --no-color --since 6h > $D/docker.log
sudo cp /var/log/snort/alert $D/snort-alert.txt
sudo cp /var/log/auth.log /var/log/ufw.log $D/ 2>/dev/null
docker compose ps > $D/ps.txt; sudo ufw status verbose > $D/ufw.txt; sudo ss -tlnp > $D/ports.txt
sudo chown -R "$USER": $D && sha256sum $D/* > $D/SHA256SUMS
```
Hash `SHA256SUMS` menjaga keutuhan bukti. Jangan menyalin berkas bukti ke tempat umum karena log bisa memuat data pengguna.

## 9. Template review pasca-insiden

| Item | Isi |
|---|---|
| ID dan tanggal | INS-AAAA-MM-DD-1 |
| Tingkat | SEV? |
| Ringkasan | apa yang terjadi, dampak |
| Linimasa | alert pertama (MTTD), mulai ditangani, containment, pulih (MTTR) |
| Akar masalah | |
| Yang berjalan baik | kontrol atau alert yang bekerja |
| Yang gagal atau lambat | |
| Tindakan perbaikan | siapa, apa, tenggat |
| Perubahan pada threat model atau aturan deteksi | |

## 10. Latihan (bukti kesiapan)

Lakukan minimal sekali dan simpan screenshot serta ringkasan waktu:

| Skenario | Cara | Yang diukur |
|---|---|---|
| Brute force dan injection | uji PowerShell dari laptop (login salah 12 kali, payload `$ne`) | waktu alert Snort muncul sampai Telegram masuk |
| Aplikasi mati | hentikan backend sementara, lihat alert dan notifikasi | MTTD dan MTTR |
| Deploy rusak | `bash infra/rollback/demo-rollback.sh` | waktu deteksi dan waktu pulih otomatis |

## 11. Pemetaan ke threat model

| Ancaman | Deteksi | Playbook |
|---|---|---|
| T-01 brute force | Snort 1000001/1000002/1000005, rate limit 429 | A |
| T-02 token/JWT, T-13 rahasia | pipeline gitleaks, log backend | E |
| T-04/T-05 akses ditolak | Snort 1000004 | A, E |
| T-06 injection | Snort 1000003, validasi 400 | B |
| T-07 ketersediaan | health check, Glances | D |
| T-12 kerentanan dependency | Trivy, npm audit, Dependabot | F |
| T-15 pemindaian | Snort 1000010/1000011 | C |
| T-16 SSH | `auth.log`, Snort 1000020 | C, E |
