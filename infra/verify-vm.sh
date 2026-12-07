#!/usr/bin/env bash
# Verifikasi menyeluruh lingkungan HabitRiver di VM. Jalankan dari mana saja di dalam repo:
#   bash infra/verify-vm.sh
# Opsional: TRIVY=1 bash infra/verify-vm.sh   (ikut memindai image dengan Trivy, lebih lama)
# Hasil juga disimpan ke verify-<tanggal>.log di root repo (sudah di-ignore git), untuk bukti rubrik.

set -u
cd "$(dirname "$0")/.." || exit 2
LOG="verify-$(date +%Y%m%d-%H%M).log"
exec > >(tee "$LOG") 2>&1

BASE="${BASE_URL:-http://127.0.0.1:8080}"
PASS=0; FAIL=0; SKIP=0
ok()      { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
bad()     { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m  %s\n' "$1"; }
skip()    { SKIP=$((SKIP + 1)); printf '  \033[33mSKIP\033[0m  %s\n' "$1"; }
section() { printf '\n== %s\n' "$1"; }
have()    { command -v "$1" >/dev/null 2>&1; }

echo "HabitRiver: verifikasi VM  |  $(date '+%Y-%m-%d %H:%M:%S %Z')  |  host $(hostname)"

# ------------------------------------------------------------------ 1
section "1. Aplikasi (Docker Compose)"
if have docker; then
  running=" $(docker compose ps --status running --services 2>/dev/null | sort | tr '\n' ' ')"
  for s in mongo backend frontend; do
    case "$running" in *" $s "*) ok "service $s berjalan" ;; *) bad "service $s tidak berjalan" ;; esac
  done
  if curl -fsS "$BASE/api/health" 2>/dev/null | grep -q '"status":"ok"'; then
    ok "GET /api/health mengembalikan status ok"
  else
    bad "GET /api/health gagal di $BASE"
  fi
  docker compose logs backend 2>/dev/null | grep -q "API berjalan" \
    && ok "backend tersambung ke MongoDB dan mendengarkan port" || bad "log backend tidak menunjukkan 'API berjalan'"
else
  bad "docker tidak terpasang"
fi

# ------------------------------------------------------------------ 2
section "2. Isolasi jaringan dan hak akses container (T-08, T-14)"
if have docker; then
  # Tanya Docker langsung: tidak boleh ada port backend/mongo yang di-publish ke host.
  # (Proses lain di VM, mis. Grafana di port 3000, tidak ikut dihitung sebagai kegagalan aplikasi.)
  for pair in mongo:27017 backend:3000; do
    svc="${pair%%:*}"; p="${pair##*:}"
    pub="$(docker compose port "$svc" "$p" 2>/dev/null)"
    if [ -n "$pub" ]; then bad "$svc mem-publish port $p ke host ($pub); seharusnya hanya di jaringan internal Docker"
    else ok "$svc tidak mem-publish port $p ke host"; fi
  done
  if have ss; then
    other="$(sudo ss -tlnp 2>/dev/null | grep -E '[:.]3000\b' | grep -v 'docker-proxy' | awk '{print $NF}' | head -1)"
    [ -n "$other" ] && echo "        info: port 3000 di host dipakai proses lain ($other), bukan oleh aplikasi HabitRiver"
  fi
else
  skip "docker tidak tersedia untuk cek port"
fi
if have docker; then
  for s in backend frontend; do
    uid="$(docker compose exec -T "$s" id -u 2>/dev/null | tr -d '\r')"
    if [ -n "$uid" ] && [ "$uid" != "0" ]; then ok "$s berjalan non-root (uid=$uid)"; else bad "$s berjalan sebagai root atau tidak terjangkau"; fi
  done
fi

# ------------------------------------------------------------------ 3
section "3. Pengelolaan rahasia (T-13)"
if [ -f .env ]; then
  [ "$(stat -c %a .env)" = "600" ] && ok ".env berizin 600" || bad ".env berizin $(stat -c %a .env) (seharusnya 600: chmod 600 .env)"
  if have git && git rev-parse --git-dir >/dev/null 2>&1; then
    git check-ignore -q .env && ok ".env ada di .gitignore" || bad ".env tidak di-ignore git"
    git ls-files --error-unmatch .env >/dev/null 2>&1 && bad ".env sudah ter-commit ke git" || ok ".env tidak ter-commit"
  fi
  grep -q '^ADMIN_PASSWORD=GANTI' .env && bad "ADMIN_PASSWORD masih berisi nilai contoh" || ok "ADMIN_PASSWORD sudah diganti"
else
  bad ".env tidak ditemukan"
fi

# ------------------------------------------------------------------ 4
section "4. Firewall dan akses jarak jauh (T-08, T-15)"
if have ufw; then
  st="$(sudo ufw status verbose 2>/dev/null)"
  echo "$st" | grep -q "Status: active"       && ok "UFW aktif"                          || bad "UFW tidak aktif"
  echo "$st" | grep -q "deny (incoming)"      && ok "UFW default menolak trafik masuk"   || bad "UFW default bukan deny incoming"
  echo "$st" | grep -qE "^22|OpenSSH"         && ok "SSH diizinkan"                      || bad "aturan SSH tidak ditemukan"
else
  bad "ufw tidak terpasang"
fi
if have tailscale; then
  ip4="$(tailscale ip -4 2>/dev/null | head -1)"
  [ -n "$ip4" ] && ok "Tailscale aktif ($ip4)" || bad "Tailscale terpasang tetapi belum login (sudo tailscale up)"
else
  skip "Tailscale belum terpasang"
fi

# ------------------------------------------------------------------ 5
section "5. IDS Snort (T-01, T-15)"
units="$(systemctl list-units 'snort-habitriver@*' --state=active --no-legend 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
if [ -n "$units" ]; then
  ok "Snort aktif: $units"
  n="$(grep -c '^alert' /etc/snort/rules/local.rules 2>/dev/null)"
  [ "${n:-0}" -ge 8 ] && ok "aturan HabitRiver dimuat ($n aturan)" || bad "aturan HabitRiver kurang (${n:-0} dari 8)"
else
  skip "Snort belum terpasang (sudo bash infra/snort/install-snort.sh)"
fi

# ------------------------------------------------------------------ 5b
section "5b. Monitoring dan logging terpusat (kriteria 5.1 dan 5.2)"
MENV=infra/monitoring/.env.monitoring
if [ -f "$MENV" ] && have docker; then
  mrun=" $(docker compose --env-file "$MENV" -f infra/monitoring/docker-compose.monitoring.yml ps --status running --services 2>/dev/null | sort | tr '\n' ' ')"
  for s in prometheus alertmanager grafana loki alloy blackbox node-exporter cadvisor; do
    case "$mrun" in *" $s "*) ok "monitoring: $s berjalan" ;; *) bad "monitoring: $s tidak berjalan" ;; esac
  done
  MB="$(grep -m1 '^BIND_IP=' "$MENV" | cut -d= -f2-)"; MB="${MB:-127.0.0.1}"
  if have jq; then
    down="$(curl -fsS "http://$MB:9090/api/v1/targets" 2>/dev/null | jq -r '.data.activeTargets[] | select(.health!="up") | .labels.job' | sort -u | tr '\n' ' ')"
    [ -z "$down" ] && ok "semua target Prometheus UP" || bad "target Prometheus DOWN: $down"
  else
    skip "cek target Prometheus dilewati (butuh jq)"
  fi
  [ -s infra/monitoring/secrets/telegram_token ] && ok "notifikasi Telegram dikonfigurasi" || skip "Telegram belum dikonfigurasi"
  ss -tln | grep -E ":(3001|9090|9093)\b" | grep -qE "(0\.0\.0\.0|\*|\[::\]):(3001|9090|9093)\b" \
    && bad "port monitoring terbuka di semua interface (seharusnya hanya di $MB)" || ok "port monitoring hanya di $MB"
else
  skip "monitoring belum dipasang (sudo bash infra/monitoring/install-monitoring.sh)"
fi

# ------------------------------------------------------------------ 6 (opsional)
if [ "${TRIVY:-0}" = "1" ] && have docker; then
  section "6. Pemindaian image dengan Trivy (T-12)"
  for img in $(docker compose config --images 2>/dev/null | grep -E 'backend|frontend'); do
    if docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v "$HOME/.cache/trivy:/root/.cache/trivy" \
         ghcr.io/aquasecurity/trivy:latest image --quiet --severity CRITICAL,HIGH --ignore-unfixed --exit-code 1 "$img" >/dev/null 2>&1; then
      ok "Trivy: $img bersih dari CVE HIGH/CRITICAL yang sudah ada patchnya"
    else
      bad "Trivy: $img punya CVE HIGH/CRITICAL (jalankan Trivy tanpa --quiet untuk detail)"
    fi
  done
fi

# ------------------------------------------------------------------ 7 (paling akhir: menghabiskan rate limit login)
section "7. Smoke test keamanan aplikasi (scripts/security-smoke.sh)"
if [ -f scripts/security-smoke.sh ] && have jq && [ -f .env ]; then
  AU="$(grep '^ADMIN_USERNAME=' .env | cut -d= -f2-)"
  AP="$(grep '^ADMIN_PASSWORD=' .env | cut -d= -f2-)"
  if BASE_URL="$BASE" ADMIN_USERNAME="$AU" ADMIN_PASSWORD="$AP" bash scripts/security-smoke.sh; then
    ok "smoke test keamanan lulus"
  else
    bad "smoke test keamanan ada yang gagal (lihat baris FAIL di atas)"
  fi
  # smoke test sengaja menghabiskan jatah rate limit login; restart agar jatah kembali penuh
  if have docker; then
    docker compose restart backend >/dev/null 2>&1 && echo "  (backend di-restart untuk mereset rate limit)"
  fi
else
  skip "smoke test dilewati (butuh scripts/security-smoke.sh, jq, dan .env: sudo apt install -y jq)"
fi

printf '\n== RINGKASAN: %d lulus, %d gagal, %d dilewati  |  log: %s\n' "$PASS" "$FAIL" "$SKIP" "$LOG"
[ "$FAIL" -eq 0 ]
