"""Carga los 15 municipios de La Habana como zonas PostGIS + zone_surges.

Fuente: `static/zonas_habana_raw.geojson` (limites municipales de La Habana,
DPA). Cada municipio se guarda en la tabla `zones` con codigo canonico
`habana_*` y en `zone_surges` con multiplicador 1.00 (si ya existe, se
conserva el multiplicador vigente).

Uso:
  python scripts/cargar_zonas_habana.py
  python scripts/cargar_zonas_habana.py --dry-run

Variables de entorno: `POSTGRES_URL` o `DB_*` (misma convencion del backend).
"""
from __future__ import annotations

import argparse
import json
import logging
import os
import sys
from pathlib import Path

RAIZ = Path(__file__).resolve().parents[1]
if str(RAIZ) not in sys.path:
    sys.path.insert(0, str(RAIZ))

import psycopg2  # noqa: E402

log = logging.getLogger("cargar_zonas_habana")

FUENTE = RAIZ / "static" / "zonas_habana_raw.geojson"

# Nombre del municipio en el GeoJSON -> (codigo, nombre oficial).
_MAPA = {
    "Playa": ("habana_playa", "Playa"),
    "Plaza de la Revolución": ("habana_plaza_rev", "Plaza de la Revolución"),
    "Centro Habana": ("habana_centro", "Centro Habana"),
    "La Habana Vieja": ("habana_vieja", "La Habana Vieja"),
    "Regla": ("habana_regla", "Regla"),
    "Habana del Este": ("habana_este", "Habana del Este"),
    "Guanabacoa": ("habana_guanabacoa", "Guanabacoa"),
    "San Miguel del Padrón": ("habana_san_miguel", "San Miguel del Padrón"),
    "Diez de Octubre": ("habana_diez_octubre", "Diez de Octubre"),
    "Cerro": ("habana_cerro", "Cerro"),
    "Marianao": ("habana_marianao", "Marianao"),
    "La Lisa": ("habana_la_lisa", "La Lisa"),
    "Boyeros": ("habana_boyeros", "Boyeros"),
    "Arroyo Naranjo": ("habana_arroyo_naranjo", "Arroyo Naranjo"),
    "Cotorro": ("habana_cotorro", "Cotorro"),
}


def conectar_pg():
    url = os.getenv("POSTGRES_URL", "").strip()
    if url:
        return psycopg2.connect(url, connect_timeout=10)
    return psycopg2.connect(
        dbname=os.getenv("DB_NAME", "taxi_db"),
        user=os.getenv("DB_USER", "postgres"),
        password=os.getenv("DB_PASSWORD", ""),
        host=os.getenv("DB_HOST", "localhost"),
        port=int(os.getenv("DB_PORT", "5432")),
        connect_timeout=10,
    )


def _centro(feature: dict) -> tuple[float, float]:
    """Centroide barato del primer anillo, para el `center` de la app."""
    coords = feature["geometry"]["coordinates"][0]
    xs = [c[0] for c in coords]
    ys = [c[1] for c in coords]
    return sum(xs) / len(xs), sum(ys) / len(ys)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    logging.basicConfig(level=logging.INFO,
                        format="%(levelname)s %(message)s")

    data = json.loads(FUENTE.read_text(encoding="utf-8"))
    features = data.get("features") or []
    if not features:
        log.error("El GeoJSON no trae features: %s", FUENTE)
        return 1

    cargados: list[tuple[str, str, int]] = []
    sin_mapa: list[str] = []
    for feature in features:
        props = feature.get("properties") or {}
        nombre_geo = str(props.get("municipality") or "").strip()
        mapeo = _MAPA.get(nombre_geo)
        if not mapeo:
            sin_mapa.append(nombre_geo)
            continue
        cargados.append((*mapeo, len(feature["geometry"]["coordinates"][0])))

    if sin_mapa:
        log.error("Municipios sin mapeo conocido: %s", sin_mapa)
        return 1
    if len(cargados) != 15:
        log.error("Se esperaban 15 municipios y se resolvieron %d", len(cargados))
        return 1

    log.info("Municipios a cargar: %s", [c[0] for c in cargados])
    if args.dry_run:
        log.info("dry-run: no se toco la base")
        return 0

    conn = conectar_pg()
    cur = conn.cursor()
    try:
        for feature in features:
            props = feature.get("properties") or {}
            nombre_geo = str(props.get("municipality") or "").strip()
            code, nombre_oficial = _MAPA[nombre_geo]
            anillo = feature["geometry"]["coordinates"]
            # Polygon -> MultiPolygon para respetar el tipo de la columna.
            if feature["geometry"]["type"] == "Polygon":
                coordenadas = [anillo]
            else:
                coordenadas = anillo
            geometria = json.dumps({
                "type": "MultiPolygon",
                "coordinates": coordenadas,
            })
            cur.execute(
                """
                INSERT INTO zones (code, name, geom, active, source)
                VALUES (%s, %s,
                        ST_SetSRID(ST_GeomFromGeoJSON(%s), 4326)::geography,
                        TRUE, 'municipios_habana')
                ON CONFLICT (code) DO UPDATE
                    SET geom = EXCLUDED.geom,
                        name = EXCLUDED.name,
                        active = TRUE,
                        updated_at = NOW()
                """,
                (code, nombre_oficial, geometria),
            )
            cur.execute(
                """
                INSERT INTO zone_surges (zone_code, multiplier, mode, active)
                VALUES (%s, 1.00, 'manual', TRUE)
                ON CONFLICT (zone_code) DO NOTHING
                """,
                (code,),
            )
            log.info("%s (%s) cargado", code, nombre_oficial)
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        cur.close()
        conn.close()

    log.info("Listo: %d municipios en `zones` y `zone_surges`.", len(cargados))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
