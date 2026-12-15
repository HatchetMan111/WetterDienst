# WetterDienst – selbstgehosteter Wetterdienst fürs Homelab

Selbstgehostete Wetter-Anwendung auf Basis von
[earthobservations/wetterdienst](https://github.com/earthobservations/wetterdienst)
(gepinnt: **0.136.0**): DWD-Messdaten, MOSMIX-Vorhersagen, Warnungen und
historische Zeitreihen hinter einer stabilen eigenen REST-API – mit
PLZ-Suche, DuckDB-Archiv und einfacher HTML-Auswertung. Läuft in einem
Proxmox-LXC (Debian 13, unprivileged). Alle Wetterdaten bleiben auf deinem Server.

## Was es kann

- **Aktuell & Vorhersage**: nächste DWD-Station zum Standort, Stundenwerte, MOSMIX-Forecast
- **Warnungen**: DWD-Warnungen (mit Fallback auf den offiziellen DWD-CAP-Feed)
- **Historie & Archiv**: Tageshistorie je Station (bis ins 19. Jh., je nach Station) ins lokale DuckDB-Archiv laden – inkl. Klimanormal 1991–2020 und Heizgradtagen als Referenz
- **PLZ-Suche**: beliebige deutsche PLZ eintragen → Ort wird geokodiert → nächste Stationen → Historie + Auswertung (multi-user-fähig, kein Account nötig), Links teilbar (`?plz=…&station=…`)
- **Auswertung**: Jahrestabelle (Temperaturmittel, Anomalie vs. Normal, Niederschlag, Heiß-/Sommer-/Frost-/Eistage, Heizgradtage) + Kurve mit Niederschlagsbalken, CSV-Export, letzte 12 Monate – als HTML-Seite direkt im Container
- **App-Design**: `/archiv`-Seite im Material-3-Stil (Hero mit aktueller Temperatur, Detail-Kacheln, Stundenleiste, Dark Mode) – inspiriert von Breezy Weather, Vanilla-JS ohne Framework
- **Zwei APIs**: eigene schlanke API (`:8000`) für Home Assistant/Grafana/Skripte + native wetterdienst-REST-API (`:3000`) parallel

## Schnellstart: Einzeiler (Proxmox-Host als root)

```bash
bash -c "$(wget -qLO - https://github.com/HatchetMan111/WetterDienst/raw/main/install.sh)"
```

Ist CT 120 belegt, wird automatisch die nächste freie ID gewählt. Netzwerk läuft
standardmäßig per **DHCP** (wie Community-Scripts) – statisch nur bei expliziter
`IPV4` (plus `GW`). Explizit gesetzte IDs werden nie überschrieben.

Mit eigenen Werten / bestehenden Container aktualisieren (Beispiel statische IP):

```bash
curl -fsSL https://github.com/HatchetMan111/WetterDienst/raw/main/install.sh -o /tmp/wd-install.sh
CTID=121 IPV4=192.168.1.121/24 GW=192.168.1.1 bash /tmp/wd-install.sh
bash /tmp/wd-install.sh --update 120
```


## Netzwerkprobleme? (hängt bei [1/7] / „Temporary failure resolving")

Symptome: `ping 1.1.1.1` → 100 % Verlust, `apt` mit DNS-Fehlern. Der Installer
versucht es ~60 s lang und bricht dann mit **automatischer Diagnose** ab
(Host-Route, Bridge-IP, CT-Routen, DNS, Firewall-Status plus Einschätzung
Gateway- vs. Upstream-Problem) – bei älterem Stand mit `Ctrl+C` abbrechen. Prüfliste (root auf dem Host):

```bash
pct exec <ID> -- ip route              # default via <GW> erwartet
pct exec <ID> -- cat /etc/resolv.conf  # DNS erwartet
ip route | grep default                # stimmt GW? sonst GW-Env anpassen
pve-firewall status                    # Firewall (Datacenter/Node/CT) blockiert?
pct stop <ID> && ping <CT-IP>          # antwortet etwas? -> IP-Konflikt
```

Häufigste Ursachen: falsches Gateway, aktive Proxmox-Firewall, doppelte IP.
Nach dem Fix **kein** Neuaufbau nötig: `bash /tmp/wd-install.sh --update <ID>`.

## `Failed to spawn container` direkt nach `pct create`?

```
sync_wait: 34 An error occurred in another process (expected sequence number 7)
__lxc_start: … Failed to spawn container "112"
```

Ursache (alt, behoben): falsche Template-Architektur – `pveam available` listet
**amd64 und arm64**, ungefiltert sortiert sich arm64 immer nach vorn und der
Container startet nicht (arm64-Init auf x86_64-Host). Der Installer filtert
jetzt strikt nach der Host-Architektur (`uname -m` → `amd64`/`arm64`) und bricht
bei explizit gesetztem, nicht passendem `TEMPLATE=` vorab mit klarer Meldung ab:

```bash
# passendes Template manuell wählen (Architektur = Host-Architektur!)
TEMPLATE=local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst bash /tmp/wd-install.sh
```

Bleibt von einem fehlgeschlagenen Lauf ein halb erstellter Container zurück
(neuere Installer räumen ihn selbst weg), erst zerstören, dann neu starten –
`--update` geht auf einem nie gestarteten Container nicht:

```bash
pct destroy <ID> --purge
bash -c "$(wget -qLO - https://github.com/HatchetMan111/WetterDienst/raw/main/install.sh)"
```

## Manuell (Proxmox-Host als root)

```bash
# 1) Variablen oben in create-lxc.sh prüfen (IP/Gateway/Storage/Bridge)
bash create-lxc.sh
# 2) Setup in den Container pushen + installieren
bash push-and-setup.sh 120
```

Danach:

- Archiv-Seite: `http://<CT-IP>:8000/archiv` (PLZ eintragen, Station wählen, Historie laden)
- API-Docs: `http://<CT-IP>:8000/docs`
- Native API: `http://<CT-IP>:3000/api/...`

## API-Überblick (`:8000`)

| Methode | Pfad | Beschreibung |
|---|---|---|
| `GET` | `/health` | Gesundheitscheck |
| `GET` | `/weather/stations?lat&lon` | nächste DWD-Stationen |
| `GET` | `/weather/current?lat&lon` | aktuellste Messwerte der nächsten Station |
| `GET` | `/weather/forecast?lat&lon` | MOSMIX-Vorhersage |
| `GET` | `/weather/history?station_id&start_date&end_date` | Historie (Tage/Stunden) |
| `GET` | `/weather/warnings?lat&lon` | Wetterwarnungen |
| `GET` | `/archive/lookup?plz=97980` | PLZ → Ort + nächste Stationen |
| `GET` | `/archive/history?station_id&start_date&end_date` | Historie laden + archivieren |
| `GET` | `/archive/stats?station_id` | Jahres-/Monats-Auswertung, Klimanormal, Parameter-Inventar |
| `GET` | `/archive/monthly?station_id&year=2024` | Detail-Monate eines Jahres |
| `GET` | `/archive/records?station_id` | Allzeit-Rekorde mit Datum |
| `GET` | `/archiv` | HTML-Auswertung (PLZ-Suche, Kurven, Tabellen, Monatsansicht) |

Backfill per CLI (im LXC, RAM-schonend in Jahres-Chunks):

```bash
/opt/wetterdienst-venv/bin/python /opt/weather-api/backfill.py --station 05779 --start 1991-01-01
```

## Struktur

```
.
├── create-lxc.sh / push-and-setup.sh / setup.sh  # LXC erstellen, deployen, installieren
├── app/
│   ├── weather_api.py        # eigene FastAPI (Wetter + Archiv + PLZ)
│   ├── backfill.py           # CLI-Archivierung
│   ├── requirements.txt
│   └── static/archive.html   # HTML-Auswertung (Vanilla-JS, kein Framework)
├── systemd/                  # Units: native API :3000, eigene API :8000, Cache-Warmup
├── caddy/Caddyfile.example   # optionaler Reverse Proxy
└── weather-api.env.example
```

## Ressourcen (Standard)

CT 120 `wetterdienst`, Debian 13, unprivileged, 2 vCPU, 2048 MB RAM, 512 MB Swap,
32 GB Disk, Netzwerk per DHCP (statisch per `IPV4`/`GW`-Env), Autostart. Details siehe `create-lxc.sh`.

## Datenquellen & Hinweise

- Mess-/Vorhersagedaten: Deutscher Wetterdienst (DWD Open Data via wetterdienst), Lizenzen je Provider beachten
- PLZ-Geokodierung: Nominatim (OpenStreetMap), Ergebnis gecacht
- Upstream-Hinweis: wetterdienst ist pre-1.0 – Version pinnen, Updates bewusst einspielen
- Schweres Radar (wradlib/xradar) ist absichtlich default-aus, zuschaltbar via `WITH_RADAR_EXTRA=1`
- Alte CPU ohne AVX2 (z.B. ältere Xeons): wird automatisch erkannt, polars-lts-cpu 1.33.x installiert (letzte Reihe für alte CPUs)
- Ports via `/etc/weather-api.env` änderbar (`APP_PORT`, `WD_LISTEN`); Updates starten Services automatisch neu

## Lizenz

MIT
