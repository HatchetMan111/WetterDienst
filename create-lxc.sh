#!/usr/bin/env bash
# Proxmox Host: LXC "wetterdienst" erstellen
# Auf dem Proxmox-Host als root ausführen, NICHT im Container.
set -euo pipefail

# ---------- Konfiguration (anpassen) ----------
CTID=120
HOSTNAME="wetterdienst"
TEMPLATE="local:vztmpl/debian-13-standard_13.0-1_amd64.tar.zst"
STORAGE="local-lvm"          # z.B. local-lvm oder local-zfs
DISK_SIZE="32G"
CORES=2
MEMORY=2048                  # MB
SWAP=512                     # MB
BRIDGE="vmbr0"
IPV4="192.168.1.120/24"      # statisch anpassen
GW="192.168.1.1"
DNS="192.168.1.1 1.1.1.1"
UNPRIVILEGED=1               # 1 = unprivileged (empfohlen)
AUTOSTART=1                  # 1 = Start beim Boot
SSH_PUBKEY="${HOME}/.ssh/id_rsa.pub"  # optional, "" lassen zum Überspringen
# ----------------------------------------------

if pct status "$CTID" &>/dev/null; then
  echo "CT $CTID existiert bereits. Abbruch."
  pct status "$CTID"
  exit 1
fi

# Template ggf. aktualisieren
pveam update >/dev/null 2>&1 || true
if ! pveam list local | grep -q "debian-13-standard"; then
  echo "Lade Debian-13-Template ..."
  pveam download local debian-13-standard_13.0-1_amd64.tar.zst || \
  pveam download local debian-13-standard_13.1-2_amd64.tar.zst
  # Falls Version abweicht, TEMPLATE-Variable anpassen und erneut starten
fi

echo "Erstelle CT $CTID ($HOSTNAME) ..."
pct create "$CTID" "$TEMPLATE" \
  --hostname "$HOSTNAME" \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --swap "$SWAP" \
  --rootfs "${STORAGE}:${DISK_SIZE}" \
  --net0 "name=eth0,bridge=${BRIDGE},ip=${IPV4},gw=${GW},ip6=auto" \
  --nameserver "${DNS}" \
  --searchdomain "lan" \
  --unprivileged "$UNPRIVILEGED" \
  --onboot "$AUTOSTART" \
  --start 1 \
  --features nesting=1

if [[ -n "$SSH_PUBKEY" && -f "$SSH_PUBKEY" ]]; then
  pct push "$CTID" "$SSH_PUBKEY" /root/.ssh/authorized_keys --perms 600 || true
fi

echo "Warte auf Netzwerk ..."
sleep 8
pct exec "$CTID" -- ping -c1 -W3 1.1.1.1 || pct exec "$CTID" -- ip a

echo ""
echo "Container läuft. Nächster Schritt (Dateien in den CT kopieren + Setup starten):"
echo "  pct push $CTID setup.sh /root/setup.sh"
echo "  pct push $CTID app/weather_api.py /root/weather_api.py"
echo "  pct exec $CTID -- bash /root/setup.sh"
echo ""
echo "Oder aus diesem Repo-Verzeichnis heraus alles auf einmal:"
echo "  ./push-and-setup.sh $CTID"
