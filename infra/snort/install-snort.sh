#!/usr/bin/env bash
# Memasang Snort 2.9 (paket Ubuntu) dengan aturan HabitRiver dan menjalankannya sebagai layanan systemd,
# satu instance per interface: LAN (enp6s18) dan Tailscale (tailscale0, trafik sudah terdekripsi di sini).
#
#   sudo bash infra/snort/install-snort.sh
#
# Opsional:
#   IFACES="enp6s18 tailscale0" HOME_NET="192.168.1.0/24,100.64.0.0/10" sudo -E bash infra/snort/install-snort.sh
#
# Aman dijalankan ulang. Layanan baru dinyalakan SETELAH konfigurasi lolos validasi (snort -T).

set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "Jalankan dengan sudo."; exit 1; }

HERE="$(cd "$(dirname "$0")" && pwd)"
LAN_IF="$(ip route show default | awk '{print $5; exit}')"
if [ -z "${IFACES:-}" ]; then
  IFACES="$LAN_IF"
  ip link show tailscale0 >/dev/null 2>&1 && IFACES="$IFACES tailscale0"
fi
# 100.64.0.0/10 = rentang alamat Tailscale
HOME_NET="${HOME_NET:-192.168.1.0/24,100.64.0.0/10}"
UNIT=/etc/systemd/system/snort-habitriver@.service
FIRST_IF="${IFACES%% *}"

[ -n "$FIRST_IF" ] || { echo "Interface jaringan tidak terdeteksi. Jalankan ulang dengan IFACES=\"nama1 nama2\"."; exit 1; }
[ -f "$HERE/local.rules" ] || { echo "local.rules tidak ditemukan di $HERE"; exit 1; }
echo "Interface : $IFACES"
echo "HOME_NET  : $HOME_NET"

# 1. Pasang paket. Skrip init bawaan paket menjalankan Snort di SEMUA interface (termasuk veth Docker)
#    dan membuat dpkg gagal, jadi selama instalasi start layanan diblokir lewat policy-rc.d.
#    Layanan yang dipakai adalah snort-habitriver@<interface> (langkah 4), bukan bawaan paket.
systemctl stop snort 2>/dev/null || true
pkill -x snort 2>/dev/null || true
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod +x /usr/sbin/policy-rc.d
trap 'rm -f /usr/sbin/policy-rc.d' EXIT

export DEBIAN_FRONTEND=noninteractive
dpkg --configure -a          # selesaikan instalasi yang sempat setengah jalan, kalau ada
apt-get update -qq
apt-get install -y snort
systemctl disable --now snort 2>/dev/null || true
rm -f /usr/sbin/policy-rc.d

SNORT_BIN="$(command -v snort)"
[ -n "$SNORT_BIN" ] || { echo "Binary snort tidak ditemukan setelah instalasi."; exit 1; }
"$SNORT_BIN" -V 2>&1 | grep -i version || true

# 2. Pasang aturan lokal dan pastikan snort.conf memuatnya
install -d /etc/snort/rules /var/log/snort
install -m 644 "$HERE/local.rules" /etc/snort/rules/local.rules
if ! grep -q '^include \$RULE_PATH/local.rules' /etc/snort/snort.conf; then
  echo 'include $RULE_PATH/local.rules' >> /etc/snort/snort.conf
fi

# 3. Validasi konfigurasi sebelum menyalakan apa pun
echo "Memvalidasi konfigurasi ..."
if ! "$SNORT_BIN" -T -c /etc/snort/snort.conf -i "$FIRST_IF" -S "HOME_NET=[$HOME_NET]" > /tmp/snort-validate.log 2>&1; then
  echo "VALIDASI GAGAL. 40 baris terakhir:"
  tail -40 /tmp/snort-validate.log
  exit 1
fi
grep -E "successfully validated|rules loaded|Rules Loaded" /tmp/snort-validate.log || tail -5 /tmp/snort-validate.log

# 4. Layanan systemd per interface. -k none: jangan buang paket yang checksum-nya "salah"
#    (normal di NIC virtual dan di tailscale0 karena offload). Alert fast di /var/log/snort/alert.
systemctl disable --now snort-habitriver 2>/dev/null || true   # unit lama (satu interface)
rm -f /etc/systemd/system/snort-habitriver.service

cat > "$UNIT" <<EOF
[Unit]
Description=Snort IDS (HabitRiver) di interface %i
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$SNORT_BIN -q -u snort -g snort -c /etc/snort/snort.conf -i %i -S HOME_NET=[$HOME_NET] -k none -A fast -l /var/log/snort
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
FAIL=0
for IF in $IFACES; do
  systemctl enable --now "snort-habitriver@$IF"
done
sleep 3
for IF in $IFACES; do
  if systemctl is-active --quiet "snort-habitriver@$IF"; then
    echo "AKTIF   snort-habitriver@$IF"
  else
    echo "GAGAL   snort-habitriver@$IF"; journalctl -u "snort-habitriver@$IF" -n 20 --no-pager; FAIL=1
  fi
done

[ "$FAIL" -eq 0 ] || exit 1
echo
echo "Pantau alert dengan:  sudo tail -f /var/log/snort/alert"
