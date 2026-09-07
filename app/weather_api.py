"""
Eigene Wetter-API auf Basis von wetterdienst (DWD-fokussiert).

Abstrahiert DWD-Messdaten / MOSMIX-Vorhersage / Warnungen / Historie / Stationen
hinter stabilen Endpunkten fuer Home Assistant, Grafana, Skripte:

  GET /health
  GET /weather/stations?lat=49.49&lon=9.77&count=5
  GET /weather/current?lat=49.49&lon=9.77
  GET /weather/forecast?lat=49.49&lon=9.77
  GET /weather/history?station_id=05779&start_date=2024-01-01&end_date=2024-01-31
  GET /weather/warnings?lat=49.49&lon=9.77
  GET /weather/radar?lat=49.49&lon=9.77   (Metadaten + DWD-Quellen, kein Bildproxy)

  Archiv (Tageshistorie im lokalen DuckDB-Archiv, PLZ-Suche, Auswertung):

  GET /archive/lookup?plz=97980
  GET /archive/history?station_id=05779&start_date=1991-01-01&end_date=2000-12-31
  GET /archive/stats?station_id=05779   (Jahreswerte, Klimanormal 1991-2020, Heizgradtage)
  GET /archiv   (HTML-Seite: PLZ-Suche, Aktuell, Historie, Auswertung)

Native wetterdienst-REST-API bleibt parallel auf :3000 verfuegbar
(`wetterdienst restapi --listen 0.0.0.0:3000`).

DuckDB: Ergebnisse werden in /var/lib/wetterdienst/weather.duckdb gecacht
(Tabellen weather_cache, stations_cache).
"""

from __future__ import annotations

import datetime as dt
import logging
import os
from pathlib import Path
from typing import Any

import duckdb
from dotenv import load_dotenv
from fastapi import FastAPI, HTTPException, Query
from fastapi.responses import HTMLResponse, JSONResponse
from fastapi.staticfiles import StaticFiles

load_dotenv("/etc/weather-api.env")
load_dotenv(".env")

log = logging.getLogger("weather-api")

DATA_DIR = Path(os.getenv("WEATHER_DATA_DIR", "/var/lib/wetterdienst"))
DATA_DIR.mkdir(parents=True, exist_ok=True)
DUCKDB_PATH = Path(os.getenv("WEATHER_DUCKDB", str(DATA_DIR / "weather.duckdb")))
CACHE_TTL_MIN = int(os.getenv("WEATHER_CACHE_TTL_MIN", "15"))
WETTERDIENST_CACHE_DIR = os.getenv("WETTERDIENST_CACHE_DIR", "/var/cache/wetterdienst")

if WETTERDIENST_CACHE_DIR:
    os.environ.setdefault("WETTERDIENST_CACHE_DIR", WETTERDIENST_CACHE_DIR)

app = FastAPI(title="Wetter-API (wetterdienst-LXC)", version="1.0.0")


# ---------------------------------------------------------------- DuckDB-Cache
def _db() -> duckdb.DuckDBPyConnection:
    con = duckdb.connect(str(DUCKDB_PATH))
    con.execute(
        """CREATE TABLE IF NOT EXISTS weather_cache(
               key VARCHAR PRIMARY KEY, fetched_at TIMESTAMP, payload JSON)"""
    )
    con.execute(
        """CREATE TABLE IF NOT EXISTS stations_cache(
               key VARCHAR PRIMARY KEY, fetched_at TIMESTAMP, payload JSON)"""
    )
    con.execute(
        """CREATE TABLE IF NOT EXISTS plz_cache(
               plz VARCHAR PRIMARY KEY, fetched_at TIMESTAMP, payload JSON)"""
    )
    con.execute(
        """CREATE TABLE IF NOT EXISTS dwd_daily(
               station_id VARCHAR, date DATE, parameter VARCHAR,
               value DOUBLE, quality DOUBLE,
               PRIMARY KEY (station_id, date, parameter))"""
    )
    return con


def _cache_get(table: str, key: str, ttl_min: int | None = None) -> Any | None:
    """Cache lesen. ttl_min=None -> globaler CACHE_TTL_MIN (15 Min, z.B. Messwerte).
    Längerlebige Inhalte (z.B. PLZ-Geometrie) übergeben eigenen TTL."""
    if ttl_min is None:
        ttl_min = CACHE_TTL_MIN
    try:
        con = _db()
        row = con.execute(
            f"SELECT fetched_at, payload FROM {table} WHERE key=?", [key]
        ).fetchone()
        con.close()
        if not row:
            return None
        fetched_at, payload = row
        if isinstance(fetched_at, str):
            fetched_at = dt.datetime.fromisoformat(fetched_at)
        age = dt.datetime.now(dt.timezone.utc) - fetched_at.replace(
            tzinfo=dt.timezone.utc
        ) if fetched_at.tzinfo is None else dt.datetime.now(dt.timezone.utc) - fetched_at
        if age > dt.timedelta(minutes=ttl_min):
            return None
        import json

        return json.loads(payload) if isinstance(payload, str) else payload
    except Exception as exc:  # Cache darf nie den Request killen
        log.warning("cache get failed: %s", exc)
        return None


def _cache_put(table: str, key: str, payload: Any) -> None:
    try:
        import json

        con = _db()
        con.execute(
            f"INSERT OR REPLACE INTO {table}(key, fetched_at, payload) VALUES (?,?,?)",
            [key, dt.datetime.now(dt.timezone.utc), json.dumps(payload, default=str)],
        )
        # Haushaltsführung: Einträge älter als 7 Tage entsorgen (DuckDB schlank halten)
        try:
            con.execute(
                f"DELETE FROM {table} WHERE fetched_at < ?",
                [dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=7)],
            )
        except Exception:
            pass
        con.close()
    except Exception as exc:
        log.warning("cache put failed: %s", exc)


# ------------------------------------------------------- wetterdienst-Helfer
# Gültige (resolution, dataset)-Kombinationen ändern sich je
# wetterdienst-Version (z.B. "temperature_air" vs. "air_temperature").
# climate_summary (kl) gibt es NUR für daily/monthly/annual – nie hourly.
# Darum: Kandidatenketten, erster gültiger gewinnt, sonst klare 502-Meldung.
_STATION_CANDIDATES = [
    [("daily", "climate_summary")],
    [("monthly", "climate_summary")],
]
_HOURLY_CANDIDATES = [
    [("hourly", "temperature_air"), ("hourly", "wind")],
    [("hourly", "temperature_air")],
    [("hourly", "air_temperature")],
    [("daily", "climate_summary")],  # Notnagel: Tageswerte statt Stundenwerte
]
_MOSMIX_CANDIDATES = [
    [("hourly", "large_scale")],
    [("hourly", "small_scale")],
]


def _resolve_observation_request(candidates: list[list[tuple]], **kwargs):  # type: ignore
    """Ersten gültigen DwdObservationRequest aus der Kandidatenkette bauen."""
    from wetterdienst.provider.dwd.observation import DwdObservationRequest

    last_exc: Exception | None = None
    for params in candidates:
        try:
            return DwdObservationRequest(parameters=params, **kwargs)
        except Exception as exc:  # ungültige Kombi -> nächsten Kandidaten
            last_exc = exc
            log.info("parameter set %s rejected: %s", params, exc)
    raise HTTPException(
        502, f"keine gültige Parameterkombination (zuletzt: {last_exc})"
    ) from last_exc
def _to_records(df: Any, limit: int = 200) -> list[dict]:
    """Polars- oder Pandas-DataFrame -> Liste von Dicts ( begrenzt )."""
    if df is None:
        return []
    try:
        if hasattr(df, "to_dicts"):  # polars
            rows = df.head(limit).to_dicts()
        elif hasattr(df, "to_dict"):  # pandas
            rows = df.head(limit).to_dict(orient="records")
        else:
            rows = list(df)[:limit]
        # Nicht-JSON-Typen defensiv stringifizieren
        out: list[dict] = []
        for r in rows:
            out.append({k: (v if isinstance(v, (str, int, float, bool, type(None))) else str(v)) for k, v in dict(r).items()})
        return out
    except Exception as exc:
        log.warning("df convert failed: %s", exc)
        return [{"_note": f"conversion failed: {exc}"}]


def _nearest_stations(lat: float, lon: float, count: int = 5) -> list[dict]:
    """Nächste DWD-Stationen (über daily-Klimastationen, dichtes Netz)."""
    req = _resolve_observation_request(_STATION_CANDIDATES)
    stations_df = req.filter_by_distance(latlon=(lat, lon), distance=50, unit="km").df
    if stations_df is None or len(stations_df) == 0:
        return []
    # Falls eine distance-Spalte existiert, danach sortieren
    try:
        if "distance" in stations_df.columns:
            stations_df = stations_df.sort("distance")
    except Exception:
        pass
    return _to_records(stations_df, limit=count)


def _observation_values(station_id: str, days_back: int = 2) -> list[dict]:
    end = dt.date.today()
    start = end - dt.timedelta(days=days_back)
    req = _resolve_observation_request(
        _HOURLY_CANDIDATES, start_date=str(start), end_date=str(end)
    ).filter_by_station_id(station_id=(station_id,))
    return _to_records(req.values.all().df, limit=200)


def _mosmix_forecast(station_id: str) -> list[dict]:
    """MOSMIX-Vorhersage fuer eine Stations-ID (large_scale, Fallback small_scale)."""
    try:
        from wetterdienst.provider.dwd.mosmix import DwdMosmixRequest  # type: ignore
    except Exception as exc:
        return [{"_note": f"MOSMIX-Modul nicht verfuegbar: {exc}"}]
    last_exc: Exception | None = None
    for params in _MOSMIX_CANDIDATES:
        try:
            req = DwdMosmixRequest(parameters=params).filter_by_station_id(
                station_id=(station_id,)
            )
            return _to_records(req.values.all().df, limit=200)
        except Exception as exc:
            last_exc = exc
            log.info("mosmix parameter set %s rejected: %s", params, exc)
    return [{"_note": f"MOSMIX-Parameter abgelehnt: {last_exc}"}]


# ----------------------------------------------------------------- Routen
@app.get("/health")
def health() -> dict:
    try:
        import wetterdienst

        wd_version = getattr(wetterdienst, "__version__", "unknown")
    except Exception:
        wd_version = "not installed"
    return {
        "status": "ok",
        "wetterdienst": wd_version,
        "duckdb": str(DUCKDB_PATH),
        "time_utc": dt.datetime.now(dt.timezone.utc).isoformat(),
    }


@app.get("/")
def root() -> dict:
    return {
        "service": "Wetter-API (wetterdienst-LXC)",
        "endpoints": [
            "/health",
            "/weather/stations?lat&lon",
            "/weather/current?lat&lon",
            "/weather/forecast?lat&lon",
            "/weather/history?station_id&start_date&end_date",
            "/weather/warnings?lat&lon",
            "/weather/radar?lat&lon",
            "/archive/lookup?plz",
            "/archive/history?station_id&start_date&end_date",
            "/archive/stats?station_id",
            "/archive/monthly?station_id&year",
            "/archive/records?station_id",
            "/archiv",
        ],
        "native_wetterdienst_restapi": "http://<host>:3000/api (siehe wetterdienst-Doku)",
        "docs": "/docs",
    }


@app.get("/weather/stations")
def stations(
    lat: float = Query(..., ge=-90, le=90),
    lon: float = Query(..., ge=-180, le=180),
    count: int = Query(5, ge=1, le=20),
) -> JSONResponse:
    key = f"stations:{round(lat,3)}:{round(lon,3)}:{count}"
    if (hit := _cache_get("stations_cache", key)) is not None:
        return JSONResponse({"source": "cache", "stations": hit})
    try:
        rows = _nearest_stations(lat, lon, count)
    except Exception as exc:
        raise HTTPException(502, f"DWD-Stationsabfrage fehlgeschlagen: {exc}") from exc
    _cache_put("stations_cache", key, rows)
    return JSONResponse({"source": "dwd", "stations": rows})


@app.get("/weather/current")
def current(
    lat: float = Query(..., ge=-90, le=90),
    lon: float = Query(..., ge=-180, le=180),
) -> JSONResponse:
    """Aktuellste Messwerte der naechsten Station (hourly-Datensätze, mit Fallback)."""
    key = f"current:{round(lat,3)}:{round(lon,3)}"
    if (hit := _cache_get("weather_cache", key)) is not None:
        return JSONResponse({"source": "cache", **hit})
    try:
        near = _nearest_stations(lat, lon, 1)
        if not near:
            raise HTTPException(404, "keine DWD-Station in der Naehe gefunden")
        sid = str(near[0].get("station_id", "")).strip()
        if not sid:
            raise HTTPException(502, f"Stations-ID fehlt: {near[0]}")
        values = _observation_values(sid)[-60:]  # ca. 6 Stunden x ~10 Parameter
        # Tageswerte (Max/Min/Niederschlag) dazu – macht Hero/Kacheln erst
        # aussagekräftig; darf current nie zum Fehlschlagen bringen.
        try:
            end = dt.date.today()
            start = end - dt.timedelta(days=2)
            req_daily = _resolve_observation_request(
                [[("daily", "climate_summary")]],
                start_date=str(start),
                end_date=str(end),
            ).filter_by_station_id(station_id=(sid,))
            values = values + _to_records(req_daily.values.all().df, limit=60)
        except Exception as exc:
            log.info("daily enrich for current failed: %s", exc)
        # Stunden- + Tageswerte gemischt (Frontend sortiert nach Datum)
        payload = {"station": near[0], "station_id": sid, "values": values}
    except HTTPException:
        raise
    except Exception as exc:
        raise HTTPException(502, f"DWD-Abfrage fehlgeschlagen: {exc}") from exc
    _cache_put("weather_cache", key, payload)
    return JSONResponse({"source": "dwd", **payload})


@app.get("/weather/forecast")
def forecast(
    lat: float = Query(..., ge=-90, le=90),
    lon: float = Query(..., ge=-180, le=180),
) -> JSONResponse:
    """MOSMIX-Vorhersage ueber die naechste Station."""
    key = f"forecast:{round(lat,3)}:{round(lon,3)}"
    if (hit := _cache_get("weather_cache", key)) is not None:
        return JSONResponse({"source": "cache", **hit})
    try:
        near = _nearest_stations(lat, lon, 1)
        if not near:
            raise HTTPException(404, "keine DWD-Station in der Naehe gefunden")
        sid = str(near[0].get("station_id", "")).strip()
        values = _mosmix_forecast(sid)
        payload = {"station": near[0], "station_id": sid, "forecast": values[:96]}
    except HTTPException:
        raise
    except Exception as exc:
        raise HTTPException(502, f"MOSMIX-Abfrage fehlgeschlagen: {exc}") from exc
    _cache_put("weather_cache", key, payload)
    return JSONResponse({"source": "dwd-mosmix", **payload})


@app.get("/weather/history")
def history(
    station_id: str = Query(..., min_length=3, description="z.B. 05779"),
    start_date: str = Query(..., description="YYYY-MM-DD"),
    end_date: str = Query(..., description="YYYY-MM-DD"),
    resolution: str = Query("daily", pattern="^(hourly|daily)$"),
) -> JSONResponse:
    key = f"history:{station_id}:{resolution}:{start_date}:{end_date}"
    if (hit := _cache_get("weather_cache", key)) is not None:
        return JSONResponse({"source": "cache", **hit})
    try:
        candidates = (
            [[("daily", "climate_summary")]] if resolution == "daily" else _HOURLY_CANDIDATES
        )
        req = _resolve_observation_request(
            candidates, start_date=start_date, end_date=end_date
        ).filter_by_station_id(station_id=(station_id,))
        values = _to_records(req.values.all().df, limit=2000)
        payload = {
            "station_id": station_id,
            "resolution": resolution,
            "start_date": start_date,
            "end_date": end_date,
            "count": len(values),
            "values": values,
        }
    except Exception as exc:
        raise HTTPException(502, f"Historien-Abfrage fehlgeschlagen: {exc}") from exc
    _cache_put("weather_cache", key, payload)
    return JSONResponse({"source": "dwd", **payload})


@app.get("/weather/warnings")
def warnings(
    lat: float = Query(..., ge=-90, le=90),
    lon: float = Query(..., ge=-180, le=180),
) -> JSONResponse:
    """DWD-Warnungen. Versucht wetterdienst, faellt auf DWD-CAP-JSON zurueck."""
    key = f"warnings:{round(lat,2)}:{round(lon,2)}"
    if (hit := _cache_get("weather_cache", key)) is not None:
        return JSONResponse({"source": "cache", **hit})
    # 1) Versuch ueber wetterdienst (API kann sich je Version aendern -> defensiv)
    try:
        from wetterdienst.provider.dwd.warning import (  # type: ignore
            DwdWarningRequest,
        )

        req = DwdWarningRequest()
        df = req.filter_by_distance(latlon=(lat, lon), distance=30, unit="km").df  # type: ignore
        rows = _to_records(df, limit=50)
        payload: dict = {"warnings": rows, "via": "wetterdienst"}
        _cache_put("weather_cache", key, payload)
        return JSONResponse({"source": "dwd", **payload})
    except Exception as exc:
        log.info("wetterdienst warnings unavailable (%s), fallback to DWD CAP", exc)
    # 2) Fallback: offizieller DWD-CAP-Feed (JSON, ungefiltert, Client filtert)
    try:
        import httpx

        url = "https://www.dwd.de/DWD/warnungen/warnapp/json/warnings.json"
        r = httpx.get(url, timeout=20, headers={"User-Agent": "wetterdienst-lxc/1.0"})
        r.raise_for_status()
        data = r.json()
        payload = {
            "via": "dwd-cap-fallback",
            "hint": "Upload enthaelt alle aktiven Warnungen; Filterung nach lat/lon clientseitig oder per /docs pruefen.",
            "warnings": data.get("warnings", data) if isinstance(data, dict) else data,
        }
        _cache_put("weather_cache", key, payload)
        return JSONResponse({"source": "dwd", **payload})
    except Exception as exc:
        raise HTTPException(502, f"Warnungs-Abfrage fehlgeschlagen: {exc}") from exc


# ------------------------------------------------- PLZ -> Ort -> Station
def _geocode_plz(plz: str) -> dict:
    """PLZ (DE) -> lat/lon via Nominatim, mit DuckDB-Cache (30 Tage).

    Langer TTL schont die Nominatim-Fair-Use-Policy (max ~1 Req/s):
    PLZ-Geometrien ändern sich praktisch nie."""
    plz = plz.strip()
    if not plz or len(plz) < 4:
        raise HTTPException(400, "ungueltige PLZ")
    key = plz
    try:
        con = _db()
        row = con.execute(
            "SELECT fetched_at, payload FROM plz_cache WHERE key=?", [key]
        ).fetchone()
        con.close()
        if row:
            import json as _json
            import datetime as _dt

            fetched_at = row[0]
            if isinstance(fetched_at, str):
                fetched_at = _dt.datetime.fromisoformat(fetched_at)
            now = _dt.datetime.now(_dt.timezone.utc)
            age = now - (fetched_at.replace(tzinfo=_dt.timezone.utc) if fetched_at.tzinfo is None else fetched_at)
            if age < _dt.timedelta(days=30):
                return _json.loads(row[1]) if isinstance(row[1], str) else row[1]
    except Exception:
        pass
    import httpx, json

    url = "https://nominatim.openstreetmap.org/search"
    r = httpx.get(
        url,
        params={"postalcode": plz, "country": "Germany", "format": "json", "limit": 1},
        headers={"User-Agent": "wetterdienst-lxc/1.0 (plz-geocode)"},
        timeout=20,
    )
    r.raise_for_status()
    items = r.json()
    if not items:
        raise HTTPException(404, f"PLZ {plz} nicht gefunden")
    it = items[0]
    payload = {
        "plz": plz,
        "lat": float(it["lat"]),
        "lon": float(it["lon"]),
        "display_name": it.get("display_name", ""),
    }
    try:
        con = _db()
        con.execute(
            "INSERT OR REPLACE INTO plz_cache(key, fetched_at, payload) VALUES (?,?,?)",
            [key, dt.datetime.now(dt.timezone.utc), json.dumps(payload)],
        )
        con.close()
    except Exception as exc:
        log.warning("plz cache put failed: %s", exc)
    return payload


def _fetch_daily(station_id: str, start: str, end: str) -> list[dict]:
    """Tageswerte (climate_summary, alle Parameter) fuer Station/Zeitraum."""
    from wetterdienst.provider.dwd.observation import DwdObservationRequest

    req = DwdObservationRequest(
        parameters=[("daily", "climate_summary")],
        start_date=start,
        end_date=end,
    ).filter_by_station_id(station_id=(station_id,))
    df = req.values.all().df
    if df is None or len(df) == 0:
        return []
    # voll zurueckgeben (history/stats begrenzen selbst); hier max 50k Zeilen
    if hasattr(df, "to_dicts"):
        rows = df.to_dicts()
    else:
        rows = df.to_dict(orient="records")
    out = []
    for r in rows:
        d = dict(r)
        out.append(
            {k: (v if isinstance(v, (str, int, float, bool, type(None))) else str(v)) for k, v in d.items()}
        )
        if len(out) >= 50000:
            break
    return out


def _archive_upsert(station_id: str, rows: list[dict]) -> int:
    """Messwert-Zeilen ins DuckDB-Archiv schreiben (idempotent).

    Eine Transaktion + executemany statt Einzel-INSERTs: Vollhistorie
    (100k+ Zeilen) läuft damit in Sekunden statt Minuten."""
    batch: list[tuple] = []
    for r in rows:
        try:
            date = str(r.get("date", ""))[:10]
            param = str(r.get("parameter", ""))
            val = r.get("value")
            q = r.get("quality")
            if not date or not param or val is None:
                continue
            batch.append(
                (station_id, date, param, float(val), float(q) if q is not None else None)
            )
        except Exception:
            continue
    if not batch:
        return 0
    con = _db()
    try:
        con.execute("BEGIN TRANSACTION")
        con.executemany(
            """INSERT OR REPLACE INTO dwd_daily(station_id, date, parameter, value, quality)
               VALUES (?,?,?,?,?)""",
            batch,
        )
        con.execute("COMMIT")
    except Exception:
        try:
            con.execute("ROLLBACK")
        except Exception:
            pass
        return 0
    finally:
        con.close()
    return len(batch)


@app.get("/archive/lookup")
def archive_lookup(plz: str = Query(..., min_length=4, max_length=6)) -> JSONResponse:
    """PLZ -> Koordinaten + naechste DWD-Stationen (multi-user-faehig)."""
    geo = _geocode_plz(plz)
    try:
        stations = _nearest_stations(geo["lat"], geo["lon"], 5)
    except Exception as exc:
        raise HTTPException(502, f"Stationssuche fehlgeschlagen: {exc}") from exc
    return JSONResponse({"geo": geo, "stations": stations})


@app.get("/archive/history")
def archive_history(
    station_id: str = Query(..., min_length=3),
    start_date: str = Query("1900-01-01"),
    end_date: str | None = Query(None, description="YYYY-MM-DD, Default: heute"),
    persist: bool = Query(True, description="ins DuckDB-Archiv uebernehmen"),
) -> JSONResponse:
    """Volle Tageshistorie einer Station, jahrweise (RAM-schonend).

    Max 10 Jahre pro Call (Browser-/Proxy-Timeouts!) – längere Zeiträume
    in Fenstern abrufen, siehe /archiv-Seite und backfill.py.
    Schreibt optional ins DuckDB-Archiv (idempotent)."""
    if not end_date:
        end_date = str(dt.date.today())
    try:
        y0 = int(start_date[:4])
        y1 = int(end_date[:4])
    except Exception:
        raise HTTPException(400, "Datum Format YYYY-MM-DD erwartet")
    if y1 - y0 > 10:
        raise HTTPException(400, "Zeitraum zu gross (max 10 Jahre pro Call, sonst in Fenstern blättern)")
    all_rows: list[dict] = []
    for y in range(y0, y1 + 1):
        s = max(start_date, f"{y}-01-01")
        e = min(end_date, f"{y}-12-31")
        if s > e:
            continue
        try:
            all_rows.extend(_fetch_daily(station_id, s, e))
        except Exception as exc:
            log.warning("fetch %s %s-%s failed: %s", station_id, s, e, exc)
    stored = _archive_upsert(station_id, all_rows) if persist else 0
    return JSONResponse(
        {
            "station_id": station_id,
            "start_date": start_date,
            "end_date": end_date,
            "rows": len(all_rows),
            "stored": stored,
            "values": all_rows[:5000],
            "truncated": len(all_rows) > 5000,
        }
    )


@app.get("/archive/stats")
def archive_stats(station_id: str = Query(..., min_length=3)) -> JSONResponse:
    """Jahres-/Monats-Auswertung aus dem Archiv.

    Kennzahlen je Jahr: Temperaturmittel, Niederschlagssumme, Kenntage
    (heiß/sommer/frost/eis), Heizgradtage (Basis 15 °C, Richtwert für
    Heizenergie-Vergleiche) – plus Klimanormal 1991–2020 als Referenz."""
    con = _db()
    yearly = con.execute(
        """SELECT strftime(date,'%Y') AS year,
             AVG(CASE WHEN parameter='temperature_air_mean_2m' THEN value END) AS t_mean,
             AVG(CASE WHEN parameter='temperature_air_max_2m' THEN value END) AS t_max_mean,
             AVG(CASE WHEN parameter='temperature_air_min_2m' THEN value END) AS t_min_mean,
             MAX(CASE WHEN parameter='temperature_air_max_2m' THEN value END) AS t_max_abs,
             MIN(CASE WHEN parameter='temperature_air_min_2m' THEN value END) AS t_min_abs,
             SUM(CASE WHEN parameter='precipitation_height' THEN value ELSE 0 END) AS precip_sum,
             SUM(CASE WHEN parameter='temperature_air_max_2m' AND value>=30 THEN 1 ELSE 0 END) AS hot_days,
             SUM(CASE WHEN parameter='temperature_air_max_2m' AND value>=25 THEN 1 ELSE 0 END) AS summer_days,
             SUM(CASE WHEN parameter='temperature_air_min_2m' AND value<0 THEN 1 ELSE 0 END) AS frost_days,
             SUM(CASE WHEN parameter='temperature_air_max_2m' AND value<0 THEN 1 ELSE 0 END) AS ice_days,
             SUM(CASE WHEN parameter='temperature_air_mean_2m' AND value<15 THEN (15-value) ELSE 0 END) AS heating_degree_days,
             COUNT(DISTINCT date) AS days
           FROM dwd_daily WHERE station_id=? GROUP BY 1 ORDER BY 1""",
        [station_id],
    ).fetchall()
    cols = [d[0] for d in con.description]
    monthly = con.execute(
        """SELECT strftime(date,'%Y-%m') AS ym,
             AVG(CASE WHEN parameter='temperature_air_mean_2m' THEN value END) AS t_mean,
             SUM(CASE WHEN parameter='precipitation_height' THEN value ELSE 0 END) AS precip_sum
           FROM dwd_daily WHERE station_id=? GROUP BY 1 ORDER BY 1 DESC LIMIT 12""",
        [station_id],
    ).fetchall()
    mcols = [d[0] for d in con.description]
    normal = con.execute(
        """SELECT AVG(CASE WHEN parameter='temperature_air_mean_2m' THEN value END),
                  SUM(CASE WHEN parameter='precipitation_height' THEN value ELSE 0 END)
                  / NULLIF(COUNT(DISTINCT strftime(date,'%Y')),0)
           FROM dwd_daily WHERE station_id=? AND date>='1991-01-01' AND date<'2021-01-01'""",
        [station_id],
    ).fetchone()
    count = con.execute(
        "SELECT COUNT(*), MIN(date), MAX(date) FROM dwd_daily WHERE station_id=?", [station_id]
    ).fetchone()
    params = [
        r[0]
        for r in con.execute(
            "SELECT DISTINCT parameter FROM dwd_daily WHERE station_id=? ORDER BY 1",
            [station_id],
        ).fetchall()
    ]
    normals_m = con.execute(
        """SELECT strftime(date,'%m') AS m,
             AVG(CASE WHEN parameter='temperature_air_mean_2m' THEN value END) AS t_mean,
             SUM(CASE WHEN parameter='precipitation_height' THEN value ELSE 0 END)
               / NULLIF(COUNT(DISTINCT strftime(date,'%Y')),0) AS precip_month
           FROM dwd_daily WHERE station_id=? AND date>='1991-01-01' AND date<'2021-01-01'
           GROUP BY 1 ORDER BY 1""",
        [station_id],
    ).fetchall()
    nmcols = [d[0] for d in con.description]
    con.close()
    return JSONResponse(
        {
            "station_id": station_id,
            "archived_rows": count[0],
            "archived_from": str(count[1]) if count[1] else None,
            "archived_to": str(count[2]) if count[2] else None,
            "parameters": params,
            "normal_1991_2020": {
                "t_mean": round(normal[0], 2) if normal[0] is not None else None,
                "precip_year": round(normal[1], 1) if normal[1] is not None else None,
            },
            "monthly_normals": [dict(zip(nmcols, r)) for r in normals_m],
            "yearly": [dict(zip(cols, r)) for r in yearly],
            "monthly_recent": [dict(zip(mcols, r)) for r in monthly],
        }
    )


@app.get("/archive/monthly")
def archive_monthly(
    station_id: str = Query(..., min_length=3),
    year: str = Query(..., pattern=r"^\d{4}$", description="Jahr, z.B. 2024"),
) -> JSONResponse:
    """Detail-Monatsansicht eines Jahres: je Monat Mittel-/Max-/Min-Temperatur,
    Extreme, Niederschlagssumme, Kenntage und Heizgradtage (Basis 15 °C)."""
    con = _db()
    rows = con.execute(
        """SELECT strftime(date,'%m') AS m,
             AVG(CASE WHEN parameter='temperature_air_mean_2m' THEN value END) AS t_mean,
             AVG(CASE WHEN parameter='temperature_air_max_2m' THEN value END) AS t_max_mean,
             AVG(CASE WHEN parameter='temperature_air_min_2m' THEN value END) AS t_min_mean,
             MAX(CASE WHEN parameter='temperature_air_max_2m' THEN value END) AS t_max_abs,
             MIN(CASE WHEN parameter='temperature_air_min_2m' THEN value END) AS t_min_abs,
             SUM(CASE WHEN parameter='precipitation_height' THEN value ELSE 0 END) AS precip_sum,
             SUM(CASE WHEN parameter='temperature_air_max_2m' AND value>=30 THEN 1 ELSE 0 END) AS hot_days,
             SUM(CASE WHEN parameter='temperature_air_max_2m' AND value>=25 THEN 1 ELSE 0 END) AS summer_days,
             SUM(CASE WHEN parameter='temperature_air_min_2m' AND value<0 THEN 1 ELSE 0 END) AS frost_days,
             SUM(CASE WHEN parameter='temperature_air_max_2m' AND value<0 THEN 1 ELSE 0 END) AS ice_days,
             SUM(CASE WHEN parameter='temperature_air_mean_2m' AND value<15 THEN (15-value) ELSE 0 END) AS heating_degree_days,
             COUNT(DISTINCT date) AS days
           FROM dwd_daily WHERE station_id=? AND strftime(date,'%Y')=?
           GROUP BY 1 ORDER BY 1""",
        [station_id, year],
    ).fetchall()
    cols = [d[0] for d in con.description]
    con.close()
    return JSONResponse(
        {"station_id": station_id, "year": year, "months": [dict(zip(cols, r)) for r in rows]}
    )


@app.get("/archive/records")
def archive_records(station_id: str = Query(..., min_length=3)) -> JSONResponse:
    """Allzeit-Rekorde einer Station aus dem Archiv: heißeste/kälteste Tage,
    nasseste Tage (jeweils mit Datum)."""
    con = _db()

    def top(parameter: str, desc: bool, limit: int) -> list[dict]:
        rows = con.execute(
            f"""SELECT date, value FROM dwd_daily WHERE station_id=?
                AND parameter=? AND value IS NOT NULL
                ORDER BY value {'DESC' if desc else 'ASC'} LIMIT ?""",
            [station_id, parameter, limit],
        ).fetchall()
        return [{"date": str(r[0])[:10], "value": r[1]} for r in rows]

    out = {
        "station_id": station_id,
        "hottest_days": top("temperature_air_max_2m", True, 5),
        "coldest_days": top("temperature_air_min_2m", False, 5),
        "wettest_days": top("precipitation_height", True, 5),
    }
    con.close()
    return JSONResponse(out)


@app.get("/weather/radar")
def radar(lat: float = Query(...), lon: float = Query(...)) -> JSONResponse:
    """Radar ist bewusst Metadaten-only: echte RADOLAN-Auswertung braucht
    wradlib/xradar (Extras radarplus) + viel RAM. Liefert Quellen + CLI-Hinweis."""
    return JSONResponse(
        {
            "source": "dwd",
            "location": {"lat": lat, "lon": lon},
            "note": "Kein Bildproxy in der Leichtbau-Variante. Optionen:",
            "options": {
                "cli_im_container": "wetterdienst values --provider=dwd --network=radar --help",
                "radolan_opendata": "https://opendata.dwd.de/weather/radar/radolan/",
                "vollausbau": "WITH_RADAR_EXTRA=1 ./setup.sh (installiert radarplus: wradlib, xradar)",
            },
        }
    )


# ------------------------------------------------- statische Archivseite
STATIC_DIR = Path(__file__).parent / "static"
STATIC_DIR.mkdir(parents=True, exist_ok=True)
try:
    app.mount("/static", StaticFiles(directory=str(STATIC_DIR)), name="static")
except Exception as exc:
    log.warning("static mount failed: %s", exc)


@app.get("/archiv", response_class=HTMLResponse)
def archiv_page() -> HTMLResponse:
    html = STATIC_DIR / "archive.html"
    if html.exists():
        return HTMLResponse(html.read_text(encoding="utf-8"))
    return HTMLResponse("<h1>archive.html fehlt</h1><p>static/archive.html deployen.</p>", status_code=500)
