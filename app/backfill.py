#!/usr/bin/env python3
"""Cron-/CLI-Backfill: Station ins DuckDB-Archiv laden (jahrweise, RAM-schonend).

Läuft mit dem venv-Python und den Rechten des Archiv-Eigentümers, z.B. im LXC:
  sudo -u wetterdienst /opt/wetterdienst-venv/bin/python /opt/weather-api/backfill.py --station 05779
Eigenes Datenverzeichnis: WEATHER_DATA_DIR=/pfad/... (braucht Schreibrechte).

Beispiel:
  python backfill.py --station 05779 --start 1991-01-01
  python backfill.py --station 05779 --start 1900-01-01 --end 2024-12-31
Nutzt dieselben Helfer wie weather_api.py (wetterdienst DWD daily climate_summary).
"""
import argparse
import datetime as dt
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from weather_api import _archive_upsert, _fetch_daily  # noqa: E402


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--station", required=True, help="DWD station_id, z.B. 05779")
    p.add_argument("--start", default="1991-01-01")
    p.add_argument("--end", default=str(dt.date.today()))
    p.add_argument("--step", type=int, default=5, help="Jahre pro Chunk")
    a = p.parse_args()
    y0, y1 = int(a.start[:4]), int(a.end[:4])
    total = 0
    for y in range(y0, y1 + 1, a.step):
        s = max(a.start, f"{y}-01-01")
        e = min(a.end, f"{min(y + a.step - 1, y1)}-12-31")
        print(f"{a.station} {s}..{e} ...", flush=True)
        try:
            rows = _fetch_daily(a.station, s, e)
        except Exception as exc:
            print(f"  FEHLER: {exc}")
            continue
        n = _archive_upsert(a.station, rows)
        total += n
        print(f"  {len(rows)} Zeilen, {n} gespeichert")
    print(f"FERTIG: {total} Zeilen für {a.station}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
