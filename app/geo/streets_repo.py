"""Lectura de la malla de calles desde PostGIS (`streets`, Tarea 5).

`routers/geo.py` usa este módulo cuando `GEO_READ_SOURCE=postgres`. Mongo sigue
siendo la fuente por defecto durante la transición. Este adaptador es
*read-only* y reproduce las consultas que el buscador hacía contra Mongo:
búsqueda por tokens de nombre, calles que intersectan una geometría y calles
cercanas a un punto.

Los documentos devueltos tienen la misma forma que los de Mongo que consume
`geo.py`: `nombre`, `tipo`, `geom` ([[lat,lon],...]), `punto` (GeoJSON) y
`geom_geojson` (GeoJSON). El scoring/orden final lo sigue haciendo `geo.py`.
"""
from __future__ import annotations

import json
import logging
import os
import re
from contextlib import contextmanager
from typing import Iterable, Optional

import psycopg2
import psycopg2.extras

log = logging.getLogger(__name__)

_VARIANTES = {
    "a": "aáàäâã", "e": "eéèëê", "i": "iíìïî", "o": "oóòöôõ",
    "u": "uúùüû", "n": "nñ", "c": "cç", "y": "yý",
}

_SELECT_BASE = """
    SELECT s.mongo_id, s.nombre, s.properties,
           ST_AsGeoJSON(s.geom::geometry) AS geom_geojson,
           ST_X(ST_Centroid(s.geom::geometry)) AS _lon,
           ST_Y(ST_Centroid(s.geom::geometry)) AS _lat
      FROM streets s
"""


@contextmanager
def _conexion():
    url = os.getenv("POSTGRES_URL", "").strip()
    if url:
        conn = psycopg2.connect(url, connect_timeout=10)
    else:
        conn = psycopg2.connect(
            dbname=os.getenv("DB_NAME", "taxi_db"),
            user=os.getenv("DB_USER", "postgres"),
            password=os.getenv("DB_PASSWORD", ""),
            host=os.getenv("DB_HOST", "localhost"),
            port=int(os.getenv("DB_PORT", "5432")),
            connect_timeout=10,
        )
    try:
        yield conn
    finally:
        conn.close()


def _regex_palabra(token: str) -> str:
    """Versión PostgreSQL (ARE) del patrón con acentos de geo.py."""
    partes = []
    for ch in token:
        if ch in _VARIANTES:
            partes.append("[%s]" % _VARIANTES[ch])
        else:
            partes.append(re.escape(ch))
    return "".join(partes)


def patron_token(token: str, alias: Optional[str] = None) -> str:
    """Prefijo regex para `~*`; los límites de palabra los valida geo.py."""
    if token.isdigit():
        base = re.escape(token)
        if alias and token != alias:
            base = "(?:%s|%s)" % (base, re.escape(alias))
    else:
        base = _regex_palabra(token)
    return ".*" + base + ".*"


def _doc(fila: dict, *, con_dist: bool = False) -> dict:
    geojson = fila.get("geom_geojson")
    if isinstance(geojson, str):
        try:
            geojson = json.loads(geojson)
        except ValueError:
            geojson = None
    coords = (geojson or {}).get("coordinates") or []
    latlon = []
    for par in coords:
        if isinstance(par, (list, tuple)) and len(par) >= 2:
            try:
                latlon.append([float(par[1]), float(par[0])])
            except (TypeError, ValueError):
                continue
    props = fila.get("properties") or {}
    if isinstance(props, str):
        try:
            props = json.loads(props)
        except ValueError:
            props = {}
    # Sentido de circulacion. `streets.properties` guarda el `oneway` de OSM tal
    # cual; se normaliza aqui para que el grafo local y el cliente no tengan que
    # interpretar "yes"/"1"/"-1"/True de cinco formas distintas.
    oneway_osm = props.get("oneway")
    oneway = False
    invertida = False
    if isinstance(oneway_osm, bool):
        oneway = oneway_osm
    elif isinstance(oneway_osm, (int, float)):
        oneway = int(oneway_osm) in (1, -1)
        invertida = int(oneway_osm) == -1
    elif isinstance(oneway_osm, str):
        valor = oneway_osm.strip().lower()
        oneway = valor in ("yes", "true", "1", "-1")
        invertida = valor == "-1"
    doc = {
        "_id": fila.get("mongo_id"),
        "nombre": fila.get("nombre"),
        "tipo": props.get("tipo"),
        "osm_id": props.get("osm_id"),
        "oneway": oneway,
        "oneway_invertida": invertida,
        "geom": latlon,
        "geom_geojson": geojson or {"type": "LineString", "coordinates": []},
        "punto": {
            "type": "Point",
            "coordinates": [float(fila.get("_lon") or 0), float(fila.get("_lat") or 0)],
        },
    }
    if con_dist:
        doc["dist_m"] = float(fila.get("dist_m") or 0)
    return doc


def hay_calles() -> bool:
    try:
        with _conexion() as conn, conn.cursor() as cur:
            cur.execute("SELECT 1 FROM streets LIMIT 1")
            return cur.fetchone() is not None
    except Exception:
        return False


def buscar_por_nombre(tokens: list[str], alias: Optional[str] = None,
                      limite: int = 400) -> list[dict]:
    """Precandidatas por nombre; el scoring exacto lo hace `geo.py`."""
    if not tokens:
        return []
    patrones = [patron_token(t, alias) for t in tokens]
    conds = " AND ".join(["s.nombre ~* %s"] * len(patrones))
    sql = _SELECT_BASE + f" WHERE {conds} LIMIT %s"
    try:
        with _conexion() as conn, conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            cur.execute(sql, patrones + [int(limite)])
            filas: Iterable[dict] = cur.fetchall()
    except Exception:
        log.exception("streets_repo.buscar_por_nombre falló")
        return []
    return [_doc(f) for f in filas]


def calles_cerca(lat: float, lon: float, radio_m: float) -> list[dict]:
    """Calles con geometría dentro de `radio_m` metros del punto."""
    try:
        with _conexion() as conn, conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            cur.execute(
                """
                SELECT s.mongo_id, s.nombre, s.properties,
                       ST_AsGeoJSON(s.geom::geometry) AS geom_geojson,
                       ST_X(ST_Centroid(s.geom::geometry)) AS _lon,
                       ST_Y(ST_Centroid(s.geom::geometry)) AS _lat,
                       ST_Distance(s.geom,
                                   ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography) AS dist_m
                  FROM streets s
                 WHERE ST_DWithin(s.geom,
                                  ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography, %s)
                 ORDER BY dist_m
                 LIMIT 800
                """,
                (float(lon), float(lat), float(lon), float(lat), float(radio_m)),
            )
            filas: Iterable[dict] = cur.fetchall()
    except Exception:
        log.exception("streets_repo.calles_cerca falló")
        return []
    return [_doc(f, con_dist=True) for f in filas]


def _distancia_m(a: list, b: list) -> float:
    """Distancia en metros entre dos pares [lat, lon] a escala urbana."""
    import math

    dlat = (float(b[0]) - float(a[0])) * 111320.0
    cos_lat = math.cos(math.radians((float(a[0]) + float(b[0])) / 2.0))
    dlon = (float(b[1]) - float(a[1])) * 111320.0 * cos_lat
    return math.hypot(dlat, dlon)


def grafo_local(lat: float, lon: float, radio_m: float = 120.0,
                max_aristas: int = 800) -> Optional[dict]:
    """Grafo vial local con nodos, aristas dirigidas, adyacencia y `oneway`.

    Es el sustituto de "la calle mas cercana" para el modo SIN VIAJE: el
    matcher necesita saber por que aristas puede continuar el coche, no solo
    cual esta mas cerca. Los nodos se cuantizan a 5 decimales (~1,1 m), que es
    como OSM comparte los extremos de dos ways que se tocan.

    Devuelve `None` si no hay malla suficiente. El formato es aditivo respecto
    a `/geo/calle-cercana`: un cliente viejo ignora el campo `grafo`.
    """
    calles = calles_cerca(lat, lon, radio_m)
    if not calles:
        return None

    nodos: dict = {}
    lista_nodos: list = []
    aristas: list = []
    adyacencia: dict = {}

    def nodo(punto) -> int:
        # ID determinista por coordenada (5 decimales ~1,1 m). Antes el id era
        # el indice de llegada y, al cambiar que calle quedaba mas cerca del
        # punto de consulta, TODOS los nodos se renumeraban: el cliente perdia
        # la arista actual en cada refresco del grafo justo al entrar a un
        # cruce. Con el id derivado de la coordenada el mismo cruce conserva
        # su id entre consultas.
        lat5 = int(round(float(punto[0]) * 100000))
        lon5 = int(round(float(punto[1]) * 100000))
        clave = (lat5, lon5)
        idx = nodos.get(clave)
        if idx is None:
            idx = lat5 * 20000000 + (lon5 + 10000000)
            nodos[clave] = idx
            lista_nodos.append({"id": idx, "lat": lat5 / 100000.0,
                                "lon": lon5 / 100000.0})
            adyacencia[idx] = []
        return idx

    def agregar(calle: dict, nodo_a: int, nodo_b: int,
                geom: list, sentido: int) -> None:
        if len(aristas) >= max_aristas:
            return
        largo = _distancia_m(geom[0], geom[-1])
        if largo < 1.0:
            return
        eid = len(aristas)
        aristas.append({
            "id": eid,
            "calle_id": calle.get("_id"),
            "nombre": calle.get("nombre"),
            "tipo": calle.get("tipo"),
            "oneway": bool(calle.get("oneway")),
            "sentido": sentido,
            "nodo_inicio": nodo_a,
            "nodo_fin": nodo_b,
            "geometria": [[float(p[0]), float(p[1])] for p in geom],
            "largo_m": round(largo, 1),
        })
        adyacencia[nodo_a].append(eid)

    for calle in calles:
        geom = calle.get("geom") or []
        if len(geom) < 2:
            continue
        oneway = bool(calle.get("oneway"))
        invertida = bool(calle.get("oneway_invertida"))
        ida = (not oneway) or not invertida
        vuelta = (not oneway) or invertida
        for i in range(len(geom) - 1):
            a, b = geom[i], geom[i + 1]
            if _distancia_m(a, b) < 0.5:
                continue
            na, nb = nodo(a), nodo(b)
            if ida:
                agregar(calle, na, nb, [a, b], 1)
            if vuelta:
                agregar(calle, nb, na, [b, a], -1)

    if not aristas:
        return None
    return {
        "version": 1,
        "radio_m": float(radio_m),
        "nodos": sorted(lista_nodos, key=lambda n: n["id"]),
        "aristas": aristas,
        "adyacencia": adyacencia,
    }


def calle_mas_cercana(lat: float, lon: float, radio_m: float) -> Optional[dict]:
    """Vía más cercana a un punto, con el punto proyectado sobre ella.

    Se usa para anclar el vehículo del chofer a la calle cuando no hay ruta de
    viaje. Consulta SIEMPRE `public.streets` (Supabase/Postgres), sin pasar por
    Mongo ni por el flag `GEO_READ_SOURCE`: la malla vial ya vive ahí.

    Devuelve `nombre`, `tipo`, `dist_m`, `punto` (lat, lon) y `geom`
    ([[lat, lon], ...]) recortado a ~150 m a cada lado del punto, suficiente
    para extrapolar el marcador por encima de la vía entre dos fixes GPS.
    """
    try:
        with _conexion() as conn, conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            cur.execute(
                """
                WITH p AS (
                    SELECT ST_SetSRID(ST_MakePoint(%s, %s), 4326) AS pt
                ), mas_cerca AS (
                    SELECT s.mongo_id, s.nombre, s.properties, s.geom,
                           ST_Distance(s.geom, p.pt::geography) AS dist_m,
                           ST_LineLocatePoint(s.geom::geometry, p.pt) AS frac,
                           ST_Length(s.geom) AS largo_m
                      FROM streets s, p
                     WHERE ST_DWithin(s.geom, p.pt::geography, %s)
                     ORDER BY ST_Distance(s.geom, p.pt::geography)
                     LIMIT 1
                )
                SELECT mongo_id, nombre,
                       COALESCE(properties->>'tipo', '') AS tipo,
                       dist_m,
                       ST_Y(ST_ClosestPoint(geom::geometry,
                                            (SELECT pt FROM p))) AS punto_lat,
                       ST_X(ST_ClosestPoint(geom::geometry,
                                            (SELECT pt FROM p))) AS punto_lon,
                       ST_AsGeoJSON(
                           COALESCE(
                               ST_LineSubstring(
                                   geom::geometry,
                                   GREATEST(0.0, frac - 150.0 / NULLIF(largo_m, 0.0)),
                                   LEAST(1.0, frac + 150.0 / NULLIF(largo_m, 0.0))
                               ),
                               geom::geometry
                           )
                       ) AS geom_geojson
                  FROM mas_cerca
                """,
                (float(lon), float(lat), float(radio_m)),
            )
            fila = cur.fetchone()
    except Exception:
        log.exception("streets_repo.calle_mas_cercana falló")
        return None
    if not fila:
        return None

    geojson = fila.get("geom_geojson")
    if isinstance(geojson, str):
        try:
            geojson = json.loads(geojson)
        except ValueError:
            geojson = None
    latlon = []
    for par in (geojson or {}).get("coordinates") or []:
        if isinstance(par, (list, tuple)) and len(par) >= 2:
            try:
                latlon.append([float(par[1]), float(par[0])])
            except (TypeError, ValueError):
                continue
    if len(latlon) < 2:
        return None

    try:
        punto_lat = float(fila["punto_lat"])
        punto_lon = float(fila["punto_lon"])
        dist_m = float(fila["dist_m"])
    except (TypeError, ValueError, KeyError):
        return None

    return {
        "nombre": fila.get("nombre"),
        "tipo": fila.get("tipo") or None,
        "dist_m": dist_m,
        "punto": (punto_lat, punto_lon),
        "geom": latlon,
    }


def cruza_con(geom_geojson: dict | str, nombres: list[str],
              limite: int = 600) -> list[dict]:
    """Calles de `nombres` que intersectan de verdad la geometría dada."""
    if not nombres or geom_geojson is None:
        return []
    if isinstance(geom_geojson, dict):
        geom_geojson = json.dumps(geom_geojson)
    try:
        with _conexion() as conn, conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            cur.execute(
                _SELECT_BASE +
                " WHERE s.nombre = ANY(%s)"
                "   AND ST_Intersects(s.geom::geometry,"
                "                     ST_SetSRID(ST_GeomFromGeoJSON(%s), 4326))"
                " LIMIT %s",
                (list(nombres), geom_geojson, int(limite)),
            )
            filas: Iterable[dict] = cur.fetchall()
    except Exception:
        log.exception("streets_repo.cruza_con falló")
        return []
    return [_doc(f) for f in filas]
