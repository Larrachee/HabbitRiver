#!/usr/bin/env bash
# Deploy HabitRiver dengan ROLLBACK OTOMATIS bila versi baru tidak sehat.
#
#   bash infra/rollback/deploy.sh              # deploy origin/main
#   bash infra/rollback/deploy.sh <ref>        # deploy branch/tag/commit tertentu (dipakai untuk uji)
#
# Alur:  cek repo bersih -> backup MongoDB -> pindah ke versi baru -> docker compose up --build
#        -> health check (3x berturut-turut OK dalam batas waktu)
#        -> sehat: catat ke riwayat   |   tidak sehat: kembali ke versi sebelumnya, build ulang, cek lagi
#
# Kode keluar: 0 = deploy sukses | 1 = deploy gagal tapi rollback berhasil | 2 = rollback juga gagal (manual, lihat SOP) | 3 = tidak jadi dijalankan
# Opsi lingkungan: HEALTH_TIMEOUT=90 (detik), HEALTH_URL, BACKUP=1 (0 untuk lewati), BACKUP_REQUIRED=0

set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3

STATE=infra/rollback/state
mkdir -p "$STATE/backups"
LOG="$STATE/deploy-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:8080/api/health}"
TIMEOUT="${HEALTH_TIMEOUT:-90}"
BACKUP="${BACKUP:-1}"
HIST="$STATE/history"

say()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die()  { say "BATAL: $*"; exit 3; }

wait_health() {
  local deadline=$((SECONDS + TIMEOUT)) ok=0
  while [ "$SECONDS" -lt "$deadline" ]; do
    if curl -fsS --max-time 3 "$HEALTH_URL" 2>/dev/null | grep -q '"status":"ok"'; then
      ok=$((ok + 1)); [ "$ok" -ge 3 ] && return 0
    else
      ok=0
    fi
    sleep 2
  done
  return 1
}

deploy_current() {   # build + jalankan versi yang sedang di-checkout; sukses bila sehat
  docker compose up -d --build || { say "docker compose up/build gagal"; return 1; }
  wait_health
}

REF="${1:-}"; IS_DEFAULT=0
[ -n "$REF" ] || { REF="origin/main"; IS_DEFAULT=1; }

# ---------------------------------------------------------------- 1. prasyarat
command -v docker >/dev/null || die "docker tidak terpasang"
git diff --quiet && git diff --cached --quiet || die "ada perubahan lokal yang belum di-commit di VM (git status). Tidak ditimpa."
if ! git fetch --quiet origin; then
  [ "$IS_DEFAULT" -eq 0 ] || die "git fetch gagal (offline atau kredensial). Tidak ada yang diubah."
  say "peringatan: git fetch gagal, memakai ref lokal $REF"
fi
PREV="$(git rev-parse HEAD)" || die "bukan repository git"
NEW="$(git rev-parse --verify --quiet "$REF^{commit}")" || die "ref '$REF' tidak ditemukan"

say "versi saat ini : ${PREV:0:10} $(git log -1 --format=%s "$PREV" | cut -c1-60)"
say "versi baru     : ${NEW:0:10} $(git log -1 --format=%s "$NEW" | cut -c1-60)   (ref: $REF)"
T0=$SECONDS

# ---------------------------------------------------------------- 2. backup database
if [ "$BACKUP" = "1" ]; then
  BF="$STATE/backups/mongo-$(date +%Y%m%d-%H%M%S).archive.gz"
  if docker compose exec -T mongo sh -c 'mongodump --quiet --archive --gzip --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin' > "$BF" 2>/dev/null && [ -s "$BF" ]; then
    say "backup MongoDB: $BF ($(du -h "$BF" | cut -f1))"
    ls -1t "$STATE"/backups/mongo-*.archive.gz 2>/dev/null | tail -n +6 | xargs -r rm -f   # simpan 5 terakhir
  else
    rm -f "$BF"
    [ "${BACKUP_REQUIRED:-0}" = "1" ] && die "backup MongoDB gagal dan BACKUP_REQUIRED=1"
    say "peringatan: backup MongoDB gagal (mongo belum jalan atau nama variabel kredensial berbeda). Lanjut tanpa backup."
  fi
fi

# ---------------------------------------------------------------- 3. deploy versi baru
say "memindahkan ke versi baru dan membangun ulang ..."
git switch --detach --quiet "$NEW" || die "gagal pindah ke $NEW"
if deploy_current; then
  say "SEHAT: versi baru lolos health check"
  echo "$NEW $(date -Is) $REF" >> "$HIST"
  if [ "$IS_DEFAULT" -eq 1 ]; then   # kembali ke branch main supaya 'git pull' biasa tetap bekerja
    git switch --quiet main 2>/dev/null && git merge --quiet --ff-only origin/main 2>/dev/null
  fi
  say "DEPLOY SUKSES dalam $((SECONDS - T0)) detik"
  exit 0
fi

# ---------------------------------------------------------------- 4. rollback otomatis
T_FAIL=$SECONDS
say "GAGAL: versi baru tidak sehat dalam ${TIMEOUT} detik (terdeteksi pada detik $((T_FAIL - T0)))"
say "--- 30 baris terakhir log backend (untuk analisis) ---"
docker compose logs --no-color --tail 30 backend 2>&1 | sed 's/^/    /'
say "ROLLBACK OTOMATIS ke ${PREV:0:10} ..."
git switch --detach --quiet "$PREV" || { say "GAGAL pindah ke versi sebelumnya"; exit 2; }
if deploy_current; then
  if [ "$(git rev-parse main 2>/dev/null)" = "$PREV" ]; then git switch --quiet main; fi
  say "ROLLBACK BERHASIL: aplikasi kembali sehat di ${PREV:0:10}"
  say "RINGKASAN: deteksi kegagalan $((T_FAIL - T0)) dtk | pulih $((SECONDS - T_FAIL)) dtk setelah deteksi | total $((SECONDS - T0)) dtk"
  exit 1
fi
say "ROLLBACK GAGAL: versi sebelumnya juga tidak sehat. Intervensi manual (lihat docs/SOP-INSIDEN.md, bagian 'Aplikasi mati')."
exit 2
