#!/usr/bin/env bash
# Mengunci versi library CDN dan menambahkan SRI (integrity) di frontend/public/index.html.
# Menutup temuan ZAP "Sub Resource Integrity Attribute Missing" dan risiko T-12 (library CDN tanpa versi tetap).
#
#   bash infra/hardening/pin-cdn-sri.sh            # jalankan dari mana saja di dalam repo; butuh internet (curl, openssl, python3)
#   CHARTJS_VERSION=4.5.1 bash infra/hardening/pin-cdn-sri.sh   # paksa versi chart.js tertentu
#
# Yang dilakukan:
#   - chart.js: versi yang SEKARANG dilayani CDN dikunci (https://cdn.jsdelivr.net/npm/chart.js@X.Y.Z)
#   - chart.js, canvas-confetti, Font Awesome: hash sha384 dihitung dari berkasnya, lalu ditambahkan
#     integrity="sha384-..." dan crossorigin="anonymous" pada tag yang sesuai.
#   - Aman dijalankan ulang (tag yang sudah punya integrity dilewati). Ubah hanya index.html; periksa dengan git diff.
# Google Fonts tidak bisa diberi SRI (CSS-nya berbeda per browser); itu dicatat sebagai risiko yang diterima.

set -euo pipefail
cd "$(dirname "$0")/../.."
HTML=frontend/public/index.html
[ -f "$HTML" ] || { echo "$HTML tidak ditemukan."; exit 1; }
for t in curl openssl python3; do command -v "$t" >/dev/null || { echo "$t tidak terpasang."; exit 1; }; done

VER="${CHARTJS_VERSION:-}"
if [ -z "$VER" ]; then
  VER="$(curl -fsSI https://cdn.jsdelivr.net/npm/chart.js | tr -d '\r' | awk -F': ' 'tolower($1)=="x-jsd-version"{print $2}')"
fi
[ -n "$VER" ] || { echo "Versi chart.js tidak terdeteksi. Isi manual: CHARTJS_VERSION=4.x.y bash $0"; exit 1; }

export CHART="https://cdn.jsdelivr.net/npm/chart.js@$VER"
export CONF="https://cdn.jsdelivr.net/npm/canvas-confetti@1.9.2/dist/confetti.browser.min.js"
export FA="https://cdnjs.cloudflare.com/ajax/libs/font-awesome/6.4.0/css/all.min.css"

sri() { curl -fsSL "$1" | openssl dgst -sha384 -binary | openssl base64 -A; }
echo "chart.js terkunci di versi $VER"
export CHART_SRI="$(sri "$CHART")"; export CONF_SRI="$(sri "$CONF")"; export FA_SRI="$(sri "$FA")"
for v in CHART_SRI CONF_SRI FA_SRI; do [ -n "${!v}" ] || { echo "Gagal menghitung hash ($v)."; exit 1; }; done

python3 -I - "$HTML" <<'PY'
import os, re, sys
path = sys.argv[1]
items = [
    (r'https://cdn\.jsdelivr\.net/npm/chart\.js(?:@[^"\']*)?', os.environ["CHART"], os.environ["CHART_SRI"]),
    (r'https://cdn\.jsdelivr\.net/npm/canvas-confetti@[^"\']*',   os.environ["CONF"],  os.environ["CONF_SRI"]),
    (r'https://cdnjs\.cloudflare\.com/ajax/libs/font-awesome/[^"\']*', os.environ["FA"], os.environ["FA_SRI"]),
]
s = open(path, encoding="utf-8", newline="").read()   # newline="": akhir baris (LF/CRLF) dipertahankan apa adanya
for pat, new, h in items:
    m = re.search(r'<(?:script|link)\b[^>]*?' + pat + r'[^>]*>', s)
    if not m:
        print("TIDAK DITEMUKAN di index.html:", new); continue
    tag = m.group(0)
    if "integrity=" in tag:
        print("sudah ada integrity, dilewati:", new); continue
    t = re.sub(pat, new, tag, count=1)
    extra = ' integrity="sha384-%s"' % h
    if "crossorigin" not in t:
        extra += ' crossorigin="anonymous"'
    t = (t[:-2].rstrip() + extra + " />") if t.endswith("/>") else (t[:-1].rstrip() + extra + ">")
    s = s.replace(tag, t, 1)
    print("diperbarui:", new)
open(path, "w", encoding="utf-8", newline="").write(s)
PY

echo
git --no-pager diff --stat -- "$HTML" 2>/dev/null || true
echo "Periksa: git diff $HTML"
echo "Lalu buka aplikasi di browser (Ctrl+F5), buka Console (F12): tidak boleh ada error 'integrity' atau 'Failed to find a valid digest'."
