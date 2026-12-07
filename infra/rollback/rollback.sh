#!/usr/bin/env bash
# Rollback MANUAL ke versi yang pernah sukses di-deploy.
#
#   bash infra/rollback/rollback.sh              # kembali ke deploy sukses sebelum yang sekarang
#   bash infra/rollback/rollback.sh <commit>     # kembali ke commit tertentu
#   bash infra/rollback/rollback.sh --list       # tampilkan riwayat deploy sukses
#
# Memakai deploy.sh, jadi rollback pun diperiksa health-nya dan dibackup dulu.

set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
HIST=infra/rollback/state/history

if [ "${1:-}" = "--list" ]; then
  [ -s "$HIST" ] || { echo "Belum ada riwayat deploy sukses ($HIST)."; exit 0; }
  nl -ba "$HIST" | while read -r n sha ts ref; do
    printf '%3s  %s  %s  %-12s %s\n' "$n" "${sha:0:10}" "$ts" "$ref" "$(git log -1 --format=%s "$sha" 2>/dev/null | cut -c1-50)"
  done
  exit 0
fi

TARGET="${1:-}"
if [ -z "$TARGET" ]; then
  [ "$(wc -l < "$HIST" 2>/dev/null || echo 0)" -ge 2 ] || { echo "Riwayat kurang dari 2 deploy sukses. Beri commit sebagai argumen: rollback.sh <commit>"; exit 3; }
  TARGET="$(tail -n 2 "$HIST" | head -n 1 | cut -d' ' -f1)"
fi
git rev-parse --verify --quiet "$TARGET^{commit}" >/dev/null || { echo "Commit '$TARGET' tidak ditemukan."; exit 3; }

echo "Rollback ke ${TARGET:0:10}: $(git log -1 --format=%s "$TARGET")"
exec bash infra/rollback/deploy.sh "$TARGET"
