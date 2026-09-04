#!/usr/bin/env bash
# Proxmox Host: LXC "wetterdienst" erstellen
# Auf dem Proxmox-Host als root ausführen, NICHT im Container.
# Alle Werte per Env überschreibbar, z.B.: CTID=121 IPV4=192.168.1.121/24 bash create-lxc.sh
set -euo pipefail

# ---------- Konfiguration (anpassen oder per Env setzen) ----------
CTID="${CTID:-120}"
HOSTNAME="${HOSTNAME:-wetterdienst}"
TEMPLATE="${TEMPLATE:-}"                 # leer = automatisch neuestes debian-13-standard
STORAGE="${STORAGE:-local-lvm}"          # z.B. local-lvm oder local-zfs
DISK_SIZE="${DISK_SIZE:-32G}"
CORES="${CORES:-2}"
MEMORY="${MEMORY:-2048}"                 # MB
SWAP="${SWAP:-512}"                      # MB
BRIDGE="${BRIDGE:-vmbr0}"
IPV4="${IPV4:-192.168.1.120/24}"         # statisch anpassen
GW="${GW:-192.168.1.1}"
DNS="${DNS:-192.168.1.1 1.1.1.1}"
UNPRIVILEGED="${UNPRIVILEGED:-1}"        # 1 = unprivileged (empfohlen)
AUTOSTART="${AUTOSTART:-1}"              # 1 = Start beim Boot
SSH_PUBKEY="${SSH_PUBKEY:-${HOME}/.ssh/id_rsa.pub}"  # optional, "" lassen zum Überspringen
# ----------------------------------------------

if pct status "$CTID" &>/dev/null; then
  echo "CT $CTID existiert bereits. Abbruch."
  pct status "$CTID"
  exit 1
fi

# Template auflösen: neuestes debian-13-standard aus den verfügbaren Templates
pveam update >/dev/null 2>&1 || true
if [[ -z "$TEMPLATE" ]]; then
  TEMPLATE="$(pveam available --section system 2>/dev/null \
    | grep -o 'debian-13-standard_[^ ]*\.tar\.zst' | sort -V | tail -1)"
  if [[ -z "$TEMPLATE" ]]; then
    # Fallback: bereits heruntergeladene Templates prüfen
    TEMPLATE="$(pveam list local 2>/dev/null \
      | grep -o 'debian-13-standard_[^ ]*\.tar\.zst' | sort -V | tail -1)"
  fi
  if [[ -z "$TEMPLATE" ]]; then
    echo "FEHLER: kein debian-13-standard Template gefunden." >&2
    exit 1
  fi
  TEMPLATE="local:vztmpl/${TEMPLATE}"
fi
TEMPLATE_FILE="${TEMPLATE##*:}"

if ! pveam list local 2>/dev/null | grep -q "$TEMPLATE_FILE"; then
  echo "Lade Template $TEMPLATE_FILE ..."
  pveam download local "$TEMPLATE_FILE"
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
