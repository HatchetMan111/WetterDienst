#!/usr/bin/env bash
# Proxmox Host: LXC "wetterdienst" erstellen
# Auf dem Proxmox-Host als root ausführen, NICHT im Container.
# Alle Werte per Env überschreibbar, z.B.: CTID=121 IPV4=192.168.1.121/24 bash create-lxc.sh
set -euo pipefail

# ---------- Konfiguration (anpassen oder per Env setzen) ----------
# Erkennung, ob der Wert explizit gesetzt wurde (für Auto-ID-Auswahl relevant).
# install.sh übergibt das vorab bestimmte CTID_EXPLICIT (0/1); direkter Aufruf
# erkennt es an gesetzten/unsetzten Variablen.
if [[ -n "${CTID_EXPLICIT:-}" ]]; then
  if [[ "$CTID_EXPLICIT" == "1" ]]; then CTID_WAS_DEFAULT=0; else CTID_WAS_DEFAULT=1; fi
else
  CTID_WAS_DEFAULT=0; [[ -n "${CTID:-}" ]] || CTID_WAS_DEFAULT=1
fi
CTID="${CTID:-120}"
IPV4_WAS_DEFAULT=0; [[ -n "${IPV4:-}" ]] || IPV4_WAS_DEFAULT=1
# Standard: DHCP (wie Community-Scripts) – statisch nur bei expliziter IPV4,
# z.B. IPV4=192.168.1.120/24 GW=192.168.1.1. Vermeidet falsches Subnetz/Gateway.
IPV4="${IPV4:-dhcp}"
# CT_HOSTNAME statt HOSTNAME: $HOSTNAME setzt bash automatisch auf den
# Proxmox-Hostnamen (z.B. "Prox") und würde den Default übersteuern.
CT_HOSTNAME="${CT_HOSTNAME:-wetterdienst}"
TEMPLATE="${TEMPLATE:-}"                 # leer = automatisch neuestes debian-13-standard
STORAGE_WAS_DEFAULT=0; [[ -n "${STORAGE:-}" ]] || STORAGE_WAS_DEFAULT=1
STORAGE="${STORAGE:-local-lvm}"          # Default; falls unbrauchbar -> erstes aktives rootdir-Storage
DISK_SIZE="${DISK_SIZE:-32G}"
CORES="${CORES:-2}"
MEMORY="${MEMORY:-2048}"                 # MB
SWAP="${SWAP:-512}"                      # MB
BRIDGE="${BRIDGE:-vmbr0}"
GW="${GW:-192.168.1.1}"
DNS="${DNS:-192.168.1.1 1.1.1.1}"
UNPRIVILEGED="${UNPRIVILEGED:-1}"        # 1 = unprivileged (empfohlen)
AUTOSTART="${AUTOSTART:-1}"              # 1 = Start beim Boot
SSH_PUBKEY="${SSH_PUBKEY:-${HOME}/.ssh/id_rsa.pub}"  # optional, "" lassen zum Überspringen
# ----------------------------------------------

if pct status "$CTID" &>/dev/null; then
  if [[ "$CTID_WAS_DEFAULT" == "1" ]]; then
    # Standard-ID belegt und keine explizite ID gewünscht:
    # automatisch auf die nächste freie ID ausweichen.
    NEWID="$(pvesh get /cluster/nextid 2>/dev/null || true)"
    if ! [[ "$NEWID" =~ ^[0-9]+$ ]] || pct status "$NEWID" &>/dev/null; then
      NEWID=120
      while pct status "$NEWID" &>/dev/null; do NEWID=$((NEWID + 1)); done
    fi
    echo "CT $CTID ist belegt – weiche auf nächste freie ID $NEWID aus."
    CTID="$NEWID"
    if [[ "$IPV4_WAS_DEFAULT" == "1" ]]; then
      echo "Netzwerk: DHCP (Standard) – keine IP-Anpassung nötig."
    else
      echo "Hinweis: konfigurierte IP $IPV4 beibehalten (war explizit gesetzt)."
    fi
  else
    echo "CT $CTID existiert bereits. Abbruch."
    pct status "$CTID"
    echo "Update? → bash install.sh --update $CTID (bzw. andere CTID per Env setzen)."
    exit 1
  fi
fi

# Template auflösen: neuestes debian-13-standard der HOST-Architektur.
# ACHTUNG: 'pveam available' listet BEIDE Architekturen (amd64 + arm64) –
# ungefiltert gewinnt per 'sort -V | tail -1' immer arm64 (sortiert hinter
# amd64) und der Container startet auf einem x86_64-Host nicht
# ("sync_wait: 34 ... Failed to spawn"). Daher strikt nach Host-Arch filtern.
case "$(uname -m)" in
  x86_64|amd64)   HOST_TEMPLATE_ARCH="amd64" ;;
  aarch64|arm64)  HOST_TEMPLATE_ARCH="arm64" ;;
  armv7*|armv6*)  HOST_TEMPLATE_ARCH="armhf" ;;
  *)              HOST_TEMPLATE_ARCH="" ;;
esac
pveam update >/dev/null 2>&1 || true
if [[ -z "$TEMPLATE" ]]; then
  if [[ -z "$HOST_TEMPLATE_ARCH" ]]; then
    echo "FEHLER: Host-Architektur '$(uname -m)' nicht zugeordnet – kein automatisches Template möglich." >&2
    echo "Bitte TEMPLATE explizit setzen, z.B.: TEMPLATE=local:vztmpl/debian-13-standard_13.x-x_<arch>.tar.zst bash create-lxc.sh" >&2
    exit 1
  fi
  CANDIDATE="$(pveam available --section system 2>/dev/null | grep -o "debian-13-standard_[^ ]*_${HOST_TEMPLATE_ARCH}\.tar\.zst" | sort -V | tail -1 || true)"
  if [[ -z "$CANDIDATE" ]]; then
    # Fallback: bereits heruntergeladene Templates prüfen
    CANDIDATE="$(pveam list local 2>/dev/null | grep -o "debian-13-standard_[^ ]*_${HOST_TEMPLATE_ARCH}\.tar\.zst" | sort -V | tail -1 || true)"
  fi
  if [[ -z "$CANDIDATE" ]]; then
    echo "FEHLER: kein debian-13-standard Template für ${HOST_TEMPLATE_ARCH} (Host: $(uname -m)) gefunden." >&2
    echo "Entweder 'pveam update && pveam available --section system | grep debian' prüfen" >&2
    echo "oder per Env setzen: TEMPLATE=local:vztmpl/debian-13-standard_13.x-x_${HOST_TEMPLATE_ARCH}.tar.zst" >&2
    exit 1
  fi
  TEMPLATE="local:vztmpl/${CANDIDATE}"
  echo "Host-Architektur: $(uname -m) → Template: ${CANDIDATE}"
fi
TEMPLATE_FILE="${TEMPLATE##*:}"
# Architektur eines explizit gesetzten Templates gegen den Host prüfen –
# lieber hier klar abbrechen als kryptisch beim Container-Start (s.o.).
if [[ -n "$HOST_TEMPLATE_ARCH" && "$TEMPLATE_FILE" =~ _([A-Za-z0-9]+)\.tar\.(zst|gz|xz)$ ]]; then
  TEMPLATE_ARCH="${BASH_REMATCH[1]}"
  if [[ "$TEMPLATE_ARCH" != "$HOST_TEMPLATE_ARCH" ]]; then
    echo "FEHLER: Template-Architektur '${TEMPLATE_ARCH}' passt nicht zum Host ($(uname -m) → ${HOST_TEMPLATE_ARCH})." >&2
    echo "Ein ${TEMPLATE_ARCH}-Container auf diesem Host startet nicht ('Failed to spawn container')." >&2
    echo "Passendes Template wählen, z.B.: TEMPLATE=local:vztmpl/debian-13-standard_13.x-x_${HOST_TEMPLATE_ARCH}.tar.zst" >&2
    exit 1
  fi
fi

if ! pveam list local 2>/dev/null | grep -q "$TEMPLATE_FILE"; then
  echo "Lade Template $TEMPLATE_FILE ..."
  pveam download local "$TEMPLATE_FILE"
fi

# Storage auflösen: Default ist nur ein Vorschlag – genommen wird das erste
# AKTIVE Storage mit rootdir-Content (Container-Disks). Auf vielen Hosts ist
# das 'local' (dir), nicht 'local-lvm' (lvmthin ohne Thin-Pool schlägt fehl:
# "no such logical volume"). Explizit gesetztes STORAGE wird nie umgebogen.
rootdir_storages() {
  pvesm status --content rootdir 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}' || true
}
if [[ "$STORAGE_WAS_DEFAULT" == "1" ]] && ! rootdir_storages | grep -qx "$STORAGE"; then
  # Default unbrauchbar -> erstes aktives rootdir-Storage nehmen
  AUTO_STORAGE="$(rootdir_storages | head -1)"
  if [[ -n "$AUTO_STORAGE" ]]; then
    echo "Hinweis: nehme Storage '$AUTO_STORAGE' statt Default '$STORAGE' (per STORAGE-Env überschreibbar)."
    STORAGE="$AUTO_STORAGE"
  fi
fi
if ! rootdir_storages | grep -qx "$STORAGE"; then
  echo "FEHLER: Storage '$STORAGE' existiert nicht oder kann keine Container-Disks halten." >&2
  echo "Verfügbar (rootdir-fähig): $(rootdir_storages | tr '\n' ' ')" >&2
  echo "Per Env setzen, z.B.: STORAGE=local bash create-lxc.sh" >&2
  exit 1
fi
ROOTFS_SIZE="${DISK_SIZE%G}"  # numerisch in GB – gilt für lvmthin, zfs und dir

# Netzwerk: DHCP-Standard, statisch nur bei expliziter IPV4.
# Bei DHCP liefert der Router IP+Gateway+DNS – keine statischen Werte setzen.
NS_ARGS=()
if [[ "$IPV4" == "dhcp" ]]; then
  NET0="name=eth0,bridge=${BRIDGE},ip=dhcp,ip6=auto"
  IP_LABEL="DHCP"
else
  NET0="name=eth0,bridge=${BRIDGE},ip=${IPV4},gw=${GW},ip6=auto"
  NS_ARGS=(--nameserver "$DNS" --searchdomain "lan")
  IP_LABEL="$IPV4"
fi

echo "Erstelle CT $CTID ($CT_HOSTNAME) auf $STORAGE ..."
if ! pct create "$CTID" "$TEMPLATE" \
  --hostname "$CT_HOSTNAME" \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --swap "$SWAP" \
  --rootfs "${STORAGE}:${ROOTFS_SIZE}" \
  --net0 "$NET0" \
  "${NS_ARGS[@]}" \
  --unprivileged "$UNPRIVILEGED" \
  --onboot "$AUTOSTART" \
  --start 1 \
  --features nesting=1; then
  # Halben Container nicht liegen lassen (blockiert die ID, verwirrt --update).
  echo "FEHLER: 'pct create' für CT $CTID ist fehlgeschlagen (Details oben)." >&2
  echo "Räume den halb erstellten Container wieder weg ..." >&2
  pct stop "$CTID" >/dev/null 2>&1 || true
  if pct destroy "$CTID" --purge >/dev/null 2>&1; then
    echo "CT $CTID entfernt – Ursache beheben und Installer einfach erneut starten." >&2
  else
    echo "Automatische Bereinigung fehlgeschlagen – bitte manuell: pct destroy $CTID --purge" >&2
  fi
  exit 1
fi

if [[ -n "$SSH_PUBKEY" && -f "$SSH_PUBKEY" ]]; then
  pct exec "$CTID" -- mkdir -p /root/.ssh
  pct push "$CTID" "$SSH_PUBKEY" /root/.ssh/authorized_keys --perms 600 || true
fi

echo "Warte auf Netzwerk (bis zu ~60s – Bridge-Forwarding braucht einen Moment) ..."
# Preflight: ohne funktionierendes Netz hängen apt/pip später endlos (30+ Min).
# Lieber mit Retry und automatischer Diagnose abbrechen als raten lassen.
NET_OK=0
for TRY in 1 2 3 4 5 6; do
  if pct exec "$CTID" -- ping -c2 -W5 1.1.1.1 >/dev/null 2>&1; then NET_OK=1; break; fi
  echo "Versuch $TRY/6 ohne Antwort – warte 10s ..."
  sleep 10
done
if [[ "$NET_OK" != "1" ]]; then
  echo "FEHLER: CT $CTID hat keine IPv4-Verbindung nach außen." >&2
  echo "--- Diagnose (automatisch erhoben) ---" >&2
  echo "Host default-Route: $(ip route 2>/dev/null | grep '^default' || echo '?')" >&2
  echo "Host $BRIDGE-Adresse: $(ip -4 addr show "$BRIDGE" 2>/dev/null | sed -n 's/.*inet \([0-9.\/]*\).*/\1/p' | tr '\n' ' ')" >&2
  echo "Host-Firewall: $(pve-firewall status 2>/dev/null || echo '? (pve-firewall nicht abfragbar)')" >&2
  echo "CT Routen: $(pct exec "$CTID" -- ip route 2>/dev/null | tr '\n' '; ')" >&2
  echo "CT DNS: $(pct exec "$CTID" -- cat /etc/resolv.conf 2>/dev/null | grep -v '^[#;]' | grep -v '^[[:space:]]*$' | tr '\n' ' ')" >&2
  # Effektives Gateway aus der CT-Routentabelle (bei DHCP vom Router, sonst $GW)
  CT_GW="$(pct exec "$CTID" -- ip route 2>/dev/null | awk '/^default /{print $3; exit}')"
  if [[ -z "$CT_GW" ]]; then CT_GW="$GW"; fi
  if pct exec "$CTID" -- ping -c2 -W5 "$CT_GW" >/dev/null 2>&1; then
    echo "-> Gateway $CT_GW ist vom CT erreichbar, Internet dahinter nicht: Router-Upstream oder Firewall (Proxmox/Router) prüfen." >&2
  else
    echo "-> Gateway $CT_GW ist vom CT NICHT erreichbar: IP/Subnetz/Gateway passen nicht zum LAN, oder Firewall/VLAN blockiert." >&2
    echo "   CT-Adresse laut Config: $IP_LABEL – passt sie zum LAN des Hosts (siehe Host $BRIDGE-Adresse oben)?" >&2
    echo "   Standard ist DHCP; für statisch: IPV4=... GW=... per Env setzen." >&2
  fi
  echo "Danach (kein Neuaufbau nötig): bash install.sh --update $CTID  (Setup fortsetzen)" >&2
  echo "  oder bei Neuaufbau: pct stop $CTID && pct destroy $CTID" >&2
  exit 1
fi
if ! pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1; then
  echo "WARNUNG: DNS im CT scheitert (ping geht, Namen nicht)." >&2
  echo "Inhalt /etc/resolv.conf des Containers:" >&2
  pct exec "$CTID" -- cat /etc/resolv.conf || true
  echo "Tipp: DNS-Env prüfen (z.B. DNS=\"1.1.1.1 8.8.8.8\") und CT neu erstellen." >&2
fi
echo "Netzwerk-Check OK."

echo ""
echo "Container läuft (CT $CTID, IP $IP_LABEL). Nächster Schritt (Dateien in den CT kopieren + Setup starten):"
echo "  pct push $CTID setup.sh /root/setup.sh"
echo "  pct push $CTID app/weather_api.py /root/weather_api.py"
echo "  pct exec $CTID -- bash /root/setup.sh"
echo ""
echo "Oder aus diesem Repo-Verzeichnis heraus alles auf einmal:"
echo "  ./push-and-setup.sh $CTID"

# Rückmeldung der (ggf. automatisch gewählten) ID an aufrufende Skripte
if [[ -n "${CHOSEN_CTID_FILE:-}" ]]; then
  echo "$CTID" > "$CHOSEN_CTID_FILE"
fi
