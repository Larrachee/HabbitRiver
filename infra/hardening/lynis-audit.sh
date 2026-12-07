#!/usr/bin/env bash
# Audit hardening VM dengan Lynis (baca saja, tidak mengubah konfigurasi apa pun).
#
#   sudo bash infra/hardening/lynis-audit.sh before     # sebelum perbaikan
#   ... terapkan perbaikan (SSH, firewall, dll.) ...
#   sudo bash infra/hardening/lynis-audit.sh after      # sesudah: ikut menampilkan selisih dengan "before"
#
# Hasil: ringkasan di layar dan di lynis-<label>-<tanggal>.txt (root repo), laporan mentah di /var/log/lynis-report-<label>.dat.
# Bukti untuk rubrik 3.2/3.3: hardening index dan daftar temuan sebelum/sesudah.

set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Jalankan dengan sudo."; exit 1; }

LABEL="${1:-audit}"
case "$LABEL" in *[!A-Za-z0-9_-]*) echo "Label hanya boleh huruf, angka, - dan _"; exit 1 ;; esac
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
REPORT="/var/log/lynis-report-$LABEL.dat"
LOGF="/var/log/lynis-$LABEL.log"
OUT="$REPO/lynis-$LABEL-$(date +%Y%m%d-%H%M).txt"

if ! command -v lynis >/dev/null 2>&1; then
  echo "Memasang lynis ..."
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq lynis >/dev/null
fi
echo "Lynis $(lynis show version) | label: $LABEL | $(date '+%Y-%m-%d %H:%M:%S')"
echo "Menjalankan audit (1-3 menit) ..."
rm -f "$REPORT" "$LOGF"
lynis audit system --quick --no-colors --logfile "$LOGF" --report-file "$REPORT" >/dev/null 2>&1 || true
[ -s "$REPORT" ] || { echo "Laporan tidak terbentuk. Lihat $LOGF"; exit 1; }

idx()  { grep -m1 '^hardening_index=' "$1" | cut -d= -f2; }
ids()  { grep "^$2\[\]=" "$1" | cut -d= -f2- | cut -d'|' -f1 | sort -u; }
show() { { grep "^$2\[\]=" "$1" || true; } | cut -d= -f2- | awk -F'|' '{printf "  %-14s %s\n", $1, $2}'; }

{
  echo "== Ringkasan Lynis ($LABEL) | host $(hostname) | $(date '+%Y-%m-%d %H:%M')"
  echo "Hardening index : $(idx "$REPORT") / 100"
  echo "Warning         : $(ids "$REPORT" warning | grep -c . || true)"
  echo "Suggestion      : $(ids "$REPORT" suggestion | grep -c . || true)"
  echo
  echo "== Warning"
  show "$REPORT" warning
  echo
  echo "== Suggestion (30 pertama)"
  show "$REPORT" suggestion | head -30

  PREV="/var/log/lynis-report-before.dat"
  if [ "$LABEL" != "before" ] && [ -s "$PREV" ]; then
    echo
    echo "== Perbandingan dengan 'before'"
    echo "Hardening index : $(idx "$PREV") -> $(idx "$REPORT")"
    echo "Temuan yang sudah beres (ada di 'before', hilang sekarang):"
    comm -23 <(ids "$PREV" suggestion; ids "$PREV" warning) <(ids "$REPORT" suggestion; ids "$REPORT" warning) | sed 's/^/  /'
    echo "Temuan baru:"
    comm -13 <(ids "$PREV" suggestion; ids "$PREV" warning) <(ids "$REPORT" suggestion; ids "$REPORT" warning) | sed 's/^/  /'
  fi
} | tee "$OUT"

chown "$(stat -c %U "$REPO")":"$(stat -c %G "$REPO")" "$OUT" 2>/dev/null || true
echo
echo "Ringkasan tersimpan di $OUT"
echo "Detail satu temuan: sudo lynis show details <ID>   (mis. SSH-7440)"
