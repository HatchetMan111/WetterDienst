#!/usr/bin/env bash
# Helper: Artefakte aus diesem Verzeichnis in den LXC pushen + Setup starten.
# Aufruf auf dem Proxmox-Host: ./push-and-setup.sh [CTID]
# Env wird an setup.sh weitergereicht, z.B.:
#   WETTERDIENST_VERSION=0.137.0 WITH_CADDY=1 WITH_RADAR_EXTRA=0 ./push-and-setup.sh 120
set -euo pipefail
CTID="${1:-120}"
DIR="$(cd "$(dirname "$0")" && pwd)"

pct push "$CTID" "$DIR/setup.sh" /root/setup.sh
pct exec "$CTID" -- mkdir -p /opt/weather-api/static /var/lib/wetterdienst
pct push "$CTID" "$DIR/app/weather_api.py" /opt/weather-api/weather_api.py
pct push "$CTID" "$DIR/app/requirements.txt" /opt/weather-api/requirements.txt
pct push "$CTID" "$DIR/app/backfill.py" /opt/weather-api/backfill.py
pct push "$CTID" "$DIR/app/static/archive.html" /opt/weather-api/static/archive.html
pct push "$CTID" "$DIR/systemd/wetterdienst-restapi.service" /etc/systemd/system/wetterdienst-restapi.service
pct push "$CTID" "$DIR/systemd/weather-api.service" /etc/systemd/system/weather-api.service
pct push "$CTID" "$DIR/systemd/weather-warmup.service" /etc/systemd/system/weather-warmup.service
pct push "$CTID" "$DIR/systemd/weather-warmup.timer" /etc/systemd/system/weather-warmup.timer
if [[ -f "$DIR/weather-api.env" ]]; then
  pct push "$CTID" "$DIR/weather-api.env" /etc/weather-api.env
elif [[ -f "$DIR/.env" ]]; then
  pct push "$CTID" "$DIR/.env" /etc/weather-api.env
fi
pct exec "$CTID" -- env \
  "WETTERDIENST_VERSION=${WETTERDIENST_VERSION:-0.136.0}" \
  "APP_PORT=${APP_PORT:-8000}" \
  "WITH_CADDY=${WITH_CADDY:-0}" \
  "WITH_RADAR_EXTRA=${WITH_RADAR_EXTRA:-0}" \
  bash /root/setup.sh
echo "Fertig. Test: curl http://<CT-IP>:8000/health && curl http://<CT-IP>:3000/api/stations?provider=dwd"
