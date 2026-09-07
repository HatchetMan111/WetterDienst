#!/usr/bin/env bash
# Läuft IM LXC (Debian 13, als root). Idempotent.
set -euo pipefail

WETTERDIENST_VERSION="${WETTERDIENST_VERSION:-0.136.0}"
VENV="/opt/wetterdienst-venv"
APP_DIR="/opt/weather-api"
DATA_DIR="/var/lib/wetterdienst"
APP_PORT="${APP_PORT:-8000}"
RESTAPI_LISTEN="${RESTAPI_LISTEN:-0.0.0.0:3000}"
WITH_CADDY="${WITH_CADDY:-0}"
WITH_RADAR_EXTRA="${WITH_RADAR_EXTRA:-0}"  # 1 = schwere radarplus-Abhängigkeiten (wradlib) mitinstallieren

export DEBIAN_FRONTEND=noninteractive

echo "[0/7] Netzwerk-Check (Abbruch statt 30-Min-Hänger) ..."
if ! getent hosts deb.debian.org >/dev/null 2>&1 && ! ping -c1 -W5 1.1.1.1 >/dev/null 2>&1; then
  echo "FEHLER: kein Internet im Container (weder DNS noch ping 1.1.1.1)." >&2
  echo "Auf dem Proxmox-Host prüfen: Gateway (GW), DNS, Firewall, IP-Konflikt." >&2
  echo "Siehe README Abschnitt 'Netzwerkprobleme?'. Danach setup.sh erneut starten." >&2
  exit 1
fi
# Harte Timeouts für apt (Default: ewige Retries bei totem Netz)
cat >/etc/apt/apt.conf.d/99-wetterdienst-timeouts <<'EOF'
Acquire::http::Timeout "20";
Acquire::https::Timeout "20";
Acquire::Retries "2";
EOF

echo "[1/7] Systempakete ..."
apt-get update
apt-get install -y --no-install-recommends \
  python3 python3-venv python3-pip curl ca-certificates \
  build-essential libssl-dev libffi-dev \
  sqlite3 htop tmux jq
rm -rf /var/lib/apt/lists/*

echo "[2/7] User + Verzeichnisse ..."
id wetterdienst &>/dev/null || useradd -r -m -s /bin/bash wetterdienst
mkdir -p "$APP_DIR" "$DATA_DIR" /var/cache/wetterdienst
chown -R wetterdienst:wetterdienst "$DATA_DIR" /var/cache/wetterdienst
chmod 755 "$APP_DIR"

echo "[3/7] venv + wetterdienst $WETTERDIENST_VERSION ..."
python3 --version
if [[ ! -x "$VENV/bin/python" ]]; then
  python3 -m venv "$VENV"
fi
"$VENV/bin/pip" install --upgrade pip wheel
# Gepinnt, mit den für dieses Setup relevanten Extras:
# restapi = FastAPI/Uvicorn, duckdb = Export/SQL, mcp = Model Context Protocol
EXTRAS="restapi,duckdb,mcp,export"
if [[ "$WITH_RADAR_EXTRA" == "1" ]]; then
  EXTRAS="$EXTRAS,radar,radarplus"
else
  EXTRAS="$EXTRAS,radar"  # leichtes Radar ohne wradlib/xradar
fi
"$VENV/bin/pip" install "wetterdienst[$EXTRAS]==${WETTERDIENST_VERSION}"
# Eigene API-Basis (im venv, damit systemd denselben Interpreter nutzt)
"$VENV/bin/pip" install -r "$APP_DIR/requirements.txt" || \
"$VENV/bin/pip" install fastapi 'uvicorn[standard]' duckdb httpx python-dotenv
# Alte CPUs ohne AVX2 (z.B. ältere Homelab-Xeons): Standard-Polars stirbt mit
# "Illegal instruction" beim Import. Upstream hat für 1.43+ keinen kompatiblen
# Build mehr (rtcompat yanked, lts-cpu endet bei 1.33/1.34) – daher letzte
# kompatible Reihe sauber installieren (ersetzt polars + polars-runtime-32).
# pip-meckert ggf. über die wetterdienst-Pin (>=1.43), läuft aber: DWD-Pfade
# nutzen stabiles DataFrame-Core-API. Smoke-Test unten beweist den Import.
if ! grep -qw avx2 /proc/cpuinfo 2>/dev/null; then
  echo "CPU ohne AVX2 erkannt – installiere kompatiblen Polars-Build (lts-cpu 1.33.x) ..."
  "$VENV/bin/pip" uninstall -y polars polars-runtime-32
  "$VENV/bin/pip" install "polars-lts-cpu==1.33.1"
fi

"$VENV/bin/python" -c "import wetterdienst; print('wetterdienst', wetterdienst.__version__)"
"$VENV/bin/wetterdienst" --help | head -20 || true

echo "[4/7] Berechtigungen ..."
chown -R wetterdienst:wetterdienst "$APP_DIR"
chmod 644 "$APP_DIR"/weather_api.py 2>/dev/null || true

echo "[5/7] systemd-Services aktivieren ..."
systemctl daemon-reload
systemctl enable --now wetterdienst-restapi.service
systemctl enable --now weather-api.service
systemctl enable --now weather-warmup.timer

echo "[6/7] Smoke-Test ..."
sleep 5
curl -fsS "http://127.0.0.1:${APP_PORT}/health" | head -c 500; echo
# Native wetterdienst-REST-API braucht beim ersten Start etwas länger
curl -fsS "http://127.0.0.1:3000/api/version" 2>/dev/null | head -c 300 || echo "(native REST API noch am Starten - journalctl -u wetterdienst-restapi prüfen)"

echo "[7/7] Optional: Caddy ..."
if [[ "$WITH_CADDY" == "1" ]]; then
  apt-get update && apt-get install -y debian-keyring debian-archive-keyring apt-transport-https curl
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | tee /etc/apt/sources.list.d/caddy-stable.list
  apt-get update && apt-get install -y caddy
  echo "Caddyfile-Beispiel liegt in caddy/Caddyfile.example - anpassen + 'systemctl reload caddy'"
fi

echo ""
echo "OK. Ports: eigene API :$APP_PORT | native wetterdienst-REST :3000 | Daten: $DATA_DIR"
echo "Logs: journalctl -u weather-api -f | journalctl -u wetterdienst-restapi -f"
