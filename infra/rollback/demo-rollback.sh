#!/usr/bin/env bash
# Demo rollback otomatis untuk bukti rubrik 5.3: men-deploy versi yang SENGAJA rusak (backend langsung keluar),
# lalu memperlihatkan deploy.sh mendeteksi kegagalan dan mengembalikan versi sebelumnya.
#
#   bash infra/rollback/demo-rollback.sh
#
# Aplikasi mati sekitar 2-4 menit selama demo. Branch uji dibuat LOKAL saja (tidak di-push) dan dihapus setelahnya.

set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
BR=demo-broken

git diff --quiet && git diff --cached --quiet || { echo "Ada perubahan lokal yang belum di-commit; bersihkan dulu."; exit 3; }
[ -f backend/src/server.js ] || { echo "backend/src/server.js tidak ditemukan."; exit 3; }
ORIG="$(git symbolic-ref --short -q HEAD || git rev-parse HEAD)"

cleanup() {
  git switch --quiet "$ORIG" 2>/dev/null || true
  git branch -D "$BR" >/dev/null 2>&1 || true
}
trap cleanup EXIT

git branch -D "$BR" >/dev/null 2>&1 || true
git switch --quiet -c "$BR"
sed -i '1i process.exit(1); // DEMO: versi rusak sengaja' backend/src/server.js
git -c user.name=demo -c user.email=demo@localhost commit --quiet -am "demo: versi rusak (backend langsung keluar)"
git switch --quiet "$ORIG"

echo "== Menjalankan deploy.sh dengan versi rusak. Pantau Telegram/Grafana/Glances di waktu yang sama."
bash infra/rollback/deploy.sh "$BR"
rc=$?
echo
case "$rc" in
  1) echo "HASIL: deploy gagal terdeteksi dan ROLLBACK BERHASIL (kode keluar 1 = yang diharapkan)." ;;
  0) echo "HASIL TIDAK TERDUGA: versi rusak lolos health check. Periksa backend/src/server.js." ;;
  *) echo "HASIL: kode keluar $rc. Lihat log di infra/rollback/state/." ;;
esac
echo "Cek akhir: $(curl -fsS --max-time 3 http://127.0.0.1:8080/api/health 2>/dev/null || echo 'health TIDAK OK')"
echo "Ambil screenshot: keluaran di atas (baris GAGAL, ROLLBACK OTOMATIS, ROLLBACK BERHASIL, RINGKASAN)."
