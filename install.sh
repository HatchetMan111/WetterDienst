#!/usr/bin/env bash
###############################################################################
# WetterDienst – Einzeiler-Installer im Community-Script-Stil
#
# Auf dem Proxmox-Host als root ausführen. Erstellt den LXC, spielt die
# Wetter-Anwendung ein (wetterdienst + eigene REST-API + PLZ-Archiv) und
# startet alles per systemd. Ist CT 120 belegt, wird automatisch die nächste
# freie ID gewählt (IP-Oktett folgt der ID, solange keine eigene IP gesetzt ist).
# Vorhandenen Container per --update nur aktualisieren statt neu erstellen.
#
# Neuinstallation (Standard: nächste freie ID ab 120, Netzwerk per DHCP):
#   bash -c "$(wget -qLO - https://github.com/HatchetMan111/WetterDienst/raw/main/install.sh)"
#
# Mit eigenen Werten (statische IP statt DHCP):
#   curl -fsSL https://github.com/HatchetMan111/WetterDienst/raw/main/install.sh -o /tmp/wd-install.sh
#   CTID=121 IPV4=192.168.1.121/24 GW=192.168.1.1 STORAGE=local bash /tmp/wd-install.sh
#
# Bestehenden Container aktualisieren (App-Dateien neu einspielen + Restart):
#   bash -c "$(wget -qLO - https://github.com/HatchetMan111/WetterDienst/raw/main/install.sh)" -- --update 120
#
# Alle Variablen (CTID, CT_HOSTNAME, STORAGE, DISK_SIZE, CORES, MEMORY, SWAP,
# BRIDGE, IPV4, GW, DNS, UNPRIVILEGED, AUTOSTART, SSH_PUBKEY,
# WETTERDIENST_VERSION, APP_PORT, WITH_CADDY, WITH_RADAR_EXTRA) per Env setzbar.
###############################################################################
set -euo pipefail

# ---------- Konfiguration (Defaults, per Env überschreibbar) ----------
# CTID_EXPLICIT merkt, ob die ID bewusst gewählt wurde (kein Auto-Ausweichen).
# Die übrigen Werte werden hier nur für Anzeige/Validierung defaultet und
# NICHT exportiert – create-lxc.sh defaultet selbst (Erkennung explizit/default
# läuft dort über die originale Umgebung).
CTID_EXPLICIT=0
if [[ -n "${CTID:-}" ]]; then CTID_EXPLICIT=1; fi
CTID="${CTID:-120}"
CT_HOSTNAME="${CT_HOSTNAME:-wetterdienst}"  # NICHT HOSTNAME: bash belegt das mit dem Proxmox-Hostnamen
STORAGE="${STORAGE:-local-lvm}"
DISK_SIZE="${DISK_SIZE:-32G}"
CORES="${CORES:-2}"
MEMORY="${MEMORY:-2048}"
SWAP="${SWAP:-512}"
BRIDGE="${BRIDGE:-vmbr0}"
IPV4="${IPV4:-dhcp}"  # Standard DHCP; statisch z.B. IPV4=192.168.1.120/24 GW=192.168.1.1
GW="${GW:-192.168.1.1}"
DNS="${DNS:-192.168.1.1 1.1.1.1}"
UNPRIVILEGED="${UNPRIVILEGED:-1}"
AUTOSTART="${AUTOSTART:-1}"
SSH_PUBKEY="${SSH_PUBKEY:-${HOME:-/root}/.ssh/id_rsa.pub}"
REPO="${REPO:-HatchetMan111/WetterDienst}"
BRANCH="${BRANCH:-main}"
SRC_DIR="${SRC_DIR:-/tmp/wetterdienst-src}"
# ----------------------------------------------------------------------

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info() { echo -e "${CYAN}[INFO]${NC} $*"; }
ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
fail() { echo -e "${RED}[FEHLER]${NC} $*" >&2; exit 1; }

MODE="install"
if [[ "${1:-}" == "--update" ]]; then
  MODE="update"
  if [[ -n "${2:-}" ]]; then CTID="$2"; CTID_EXPLICIT=1; fi
elif [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  sed -n '2,/^####*$/p' "$0" | sed 's/^# \?//'
  exit 0
fi

[[ $EUID -eq 0 ]] || fail "Bitte als root auf dem Proxmox-Host ausführen."
command -v pct >/dev/null 2>&1 || fail "'pct' nicht gefunden – kein Proxmox-Host?"
if ! command -v wget >/dev/null 2>&1 && ! command -v curl >/dev/null 2>&1 && ! command -v git >/dev/null 2>&1; then
  fail "Weder wget, curl noch git gefunden – mindestens eines wird zum Laden der Quellen benötigt."
fi

echo -e "${GREEN}"
cat <<'LOGO'
 __        __    _   _           ____  _                _
 \ \      / /__| |_| |_ ___ _ _|  _ \(_) ___ _ __  ___| |_
  \ \ /\ / / _ \ __| __/ _ \ '__| | | | |/ _ \ '_ \/ __| __|
   \ V  V /  __/ |_| ||  __/ |  | |_| | |  __/ | | \__ \ |_
    \_/\_/ \___|\__|\__\___|_|  |____/|_|\___|_| |_|___/\__|
LOGO
echo -e "${NC}"

fetch_sources() {
  info "Lade Quellen ($REPO@$BRANCH) nach $SRC_DIR ..."
  rm -rf "$SRC_DIR" && mkdir -p "$SRC_DIR"
  local attempt=0
  while [[ $attempt -lt 3 ]]; do
    attempt=$((attempt + 1))
    if try_tarball || try_git; then
      ok "Quellen bereit."
      return 0
    fi
    if [[ $attempt -lt 3 ]]; then
      warn "Versuch $attempt/3 fehlgeschlagen – warte 5s ..."
      sleep 5
    fi
  done
  fail "Download fehlgeschlagen. Prüfen: Host-Internet (curl -sI https://github.com), Proxy-Env (env | grep -i proxy), Platte (df -h /tmp)."
}

# Weg 1: Tarball (schnell, kein git nötig) – mit Integritätsprüfung, damit
# keine HTML-Fehlerseite (Proxy!) als Repo entpackt wird.
try_tarball() {
  local url="https://github.com/${REPO}/archive/refs/heads/${BRANCH}.tar.gz"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 2 --max-time 180 -o "$SRC_DIR/repo.tar.gz" "$url" 2>"$SRC_DIR/dl.log" || return 1
  else
    wget -O "$SRC_DIR/repo.tar.gz" "$url" -T 180 -t 2 2>"$SRC_DIR/dl.log" || return 1
  fi
  if ! tar -tzf "$SRC_DIR/repo.tar.gz" >/dev/null 2>&1; then
    warn "Tarball defekt (evtl. Proxy-Fehlerseite). Log-Auszug:"
    head -5 "$SRC_DIR/dl.log" || true
    return 1
  fi
  tar -xzf "$SRC_DIR/repo.tar.gz" -C "$SRC_DIR" --strip-components=1 || return 1
  [[ -f "$SRC_DIR/setup.sh" && -f "$SRC_DIR/create-lxc.sh" ]] || return 1
  return 0
}

# Weg 2: flacher Git-Klon (Fallback, umgeht Tarball-Endpunkt)
try_git() {
  command -v git >/dev/null 2>&1 || return 1
  rm -rf "$SRC_DIR/git"
  git clone --depth 1 --branch "$BRANCH" "https://github.com/${REPO}.git" "$SRC_DIR/git" 2>"$SRC_DIR/dl.log" || return 1
  cp -a "$SRC_DIR/git/." "$SRC_DIR/" || return 1
  rm -rf "$SRC_DIR/git" "$SRC_DIR/.git" "$SRC_DIR/repo.tar.gz"
  [[ -f "$SRC_DIR/setup.sh" && -f "$SRC_DIR/create-lxc.sh" ]] || return 1
  return 0
}

container_ip() {
  pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}' || true
}

validate_config() {
  local net_label="$IPV4"
  if [[ "$IPV4" != "dhcp" ]]; then net_label="$IPV4 via $BRIDGE · GW $GW"; else net_label="DHCP via $BRIDGE"; fi
  info "Konfiguration: CT $CTID ($CT_HOSTNAME) · $CORES vCPU · ${MEMORY} MB RAM · $DISK_SIZE auf $STORAGE · Netz: $net_label"
  [[ "$CTID" =~ ^[0-9]+$ ]] || fail "CTID muss numerisch sein (aktuell: $CTID)."
  if [[ "$IPV4" != "dhcp" ]]; then
    [[ "$IPV4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || fail "IPV4 muss 'dhcp' oder CIDR sein, z.B. 192.168.1.120/24 (aktuell: $IPV4)."
  fi
  [[ -d "/sys/class/net/$BRIDGE" ]] || fail "Bridge '$BRIDGE' existiert nicht auf diesem Host."
  # Storage wird in create-lxc.sh inhaltsbewusst geprüft/gewählt (rootdir-fähig).
  ok "Konfiguration plausibel."
}

print_summary() {
  local ip
  ip="$(container_ip)"
  if [[ -z "$ip" ]]; then ip="<CT-IP>"; fi
  echo ""
  ok "WetterDienst läuft auf CT $CTID"
  echo "  Archiv-Seite : http://$ip:8000/archiv  (PLZ eintragen, Station wählen, Historie laden)"
  echo "  API-Docs     : http://$ip:8000/docs"
  echo "  Native API   : http://$ip:3000/api/..."
  echo "  Logs         : pct exec $CTID -- journalctl -u weather-api -f"
}

if [[ "$MODE" == "update" ]]; then
  pct status "$CTID" >/dev/null 2>&1 || fail "CT $CTID existiert nicht – erst normal installieren."
  info "Update-Modus: CT $CTID wird aktualisiert (kein Neuaufbau)."
  fetch_sources
  export CTID  # push-and-setup.sh übernimmt den Rest (Dateien pushen + setup.sh mit Env)
  bash "$SRC_DIR/push-and-setup.sh" "$CTID"
  print_summary
  exit 0
fi

# --- Neuinstallation (create-lxc.sh weicht bei belegter Standard-ID automatisch aus) ---
validate_config

fetch_sources
info "Erstelle Container ..."
export CTID CTID_EXPLICIT  # create-lxc.sh liest alle Werte per Env (CT_HOSTNAME, IPV4, STORAGE, ...)
export CHOSEN_CTID_FILE="$SRC_DIR/chosen_ctid"
bash "$SRC_DIR/create-lxc.sh"
if [[ -f "$CHOSEN_CTID_FILE" ]]; then
  CTID="$(cat "$CHOSEN_CTID_FILE")"
  export CTID
  ok "Weiter mit CT $CTID."
fi
info "Spiele Anwendung ein ..."
bash "$SRC_DIR/push-and-setup.sh" "$CTID"
print_summary
