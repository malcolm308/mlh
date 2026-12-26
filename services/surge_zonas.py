"""Multiplicadores de demanda por municipio (La Habana).

La politica de demanda dinamica define, para cada uno de los 15 municipios
de La Habana, un multiplicador entre 0.50 y 1.50 (paso 0.01) que se aplica
SOLO a la tarifa base del tipo de vehiculo dentro de la formula de siempre:

    tarifa_base_ajustada = tarifa_base(tipo) x multiplicador_horario
                           x multiplicador_zona

Fuera de los 15 municipios el multiplicador efectivo es 1.00, es decir, la
formula queda exactamente igual que antes.

Este modulo es solo logica + acceso a datos. Las conexiones (Postgres,
Garnet, Mongo) se importan DENTRO de las funciones para no crear una
dependencia circular con `routers.Solicitud_de_viajes_v4`, que es quien
consume `multiplicador_zona_origen` en `_price_breakdown`.
"""
from __future__ import annotations

import logging
import time
from typing import Optional

logger = logging.getLogger(__name__)

# Ventana del criterio de carreras del modo automatico: 1 hora fija.
VENTANA_CARRERAS_MIN = 60

# Refresco del modo automatico: si han pasado >= 20 s desde el ultimo
# reciclaje y hay zonas en modo automatico, la PROXIMA consulta de zonas
# (`GET /demand/zones` del app test o el listado del panel) dispara el
# recalculo solo. Sin cron ni workers: Render free no los tiene, y la
# lectura regular de la capa de calor hace de reloj. Las zonas manuales
# nunca se tocan y los viajes congelados tampoco.
INTERVALO_RECALCULO_AUTO = 20.0

# TTL de las cachas locales. El panel cambia multiplicadores en caliente y el
# recuento de choferes/carreras cambia por si solo: 30 s es un buen compromiso
# entre frescura y no martillar Postgres en cada cotizacion.
_TTL_SEG = 30.0

# Codigo y nombre canonico de los 15 municipios. El orden es el oficial.
ZONAS_HABANA: list[tuple[str, str]] = [
    ("habana_playa", "Playa"),
    ("habana_plaza_rev", "Plaza de la Revolución"),
    ("habana_centro", "Centro Habana"),
    ("habana_vieja", "La Habana Vieja"),
    ("habana_regla", "Regla"),
    ("habana_este", "Habana del Este"),
    ("habana_guanabacoa", "Guanabacoa"),
    ("habana_san_miguel", "San Miguel del Padrón"),
    ("habana_diez_octubre", "Diez de Octubre"),
    ("habana_cerro", "Cerro"),
    ("habana_marianao", "Marianao"),
    ("habana_la_lisa", "La Lisa"),
    ("habana_boyeros", "Boyeros"),
    ("habana_arroyo_naranjo", "Arroyo Naranjo"),
    ("habana_cotorro", "Cotorro"),
]

CODIGOS_HABANA = {code for code, _ in ZONAS_HABANA}

# Nombre del municipio (como viene en el GeoJSON de DPA) -> codigo canonico.
_NOMBRE_A_CODIGO: dict[str, str] = {
    "Playa": "habana_playa",
    "Plaza de la Revolución": "habana_plaza_rev",
    "Centro Habana": "habana_centro",
    "La Habana Vieja": "habana_vieja",
    "Habana Vieja": "habana_vieja",
    "Regla": "habana_regla",
    "Habana del Este": "habana_este",
    "Guanabacoa": "habana_guanabacoa",
    "San Miguel del Padrón": "habana_san_miguel",
    "Diez de Octubre": "habana_diez_octubre",
    "Cerro": "habana_cerro",
    "Marianao": "habana_marianao",
    "La Lisa": "habana_la_lisa",
    "Boyeros": "habana_boyeros",
    "Arroyo Naranjo": "habana_arroyo_naranjo",
    "Cotorro": "habana_cotorro",
}

# Caches locales en proceso: punto->zona, zona->multiplicador y metricas.
_cache_zona: dict[tuple[float, float], tuple[float, Optional[str]]] = {}
_cache_mult: dict[str, tuple[float, float, str, bool]] = {}
_cache_metricas: dict[str, tuple[float, dict]] = {}

# Pesos por defecto del modo automatico (configurables por zona en weights).
PESOS_DEFECTO = {"carreras": 0.6, "choferes": 0.4}

# Estado del refresco automatico (ver INTERVALO_RECALCULO_AUTO).
_ultimo_recalculo = 0.0
_en_recalculo = False


def _redondear(valor: float) -> float:
    """Redondeo a paso 0.01 dentro de [0.50, 1.50].

    El suelo es 0.50: por abajo de eso el multiplicador dejaria cobrando
    la mitad de la tarifa base, mas de lo que la plataforma esta dispuesta
    a regalar por demanda baja.
    """
    try:
        v = round(float(valor), 2)
    except (TypeError, ValueError):
        return 1.0
    if v < 0.5:
        return 0.5
    if v > 1.5:
        return 1.5
    return v


# ---------------------------------------------------------------------
# Zona de un punto (PostGIS, determinista)
# ---------------------------------------------------------------------

def zona_de_punto(lat: float, lng: float) -> Optional[str]:
    """Municipio de La Habana que contiene el punto, o None si no cae en
    ninguno (o si la tabla `zones` no esta disponible)."""
    from routers.Solicitud_de_viajes_v4 import get_connection  # noqa: circulo roto en caliente
    import psycopg2.extras

    clave = (round(float(lat), 5), round(float(lng), 5))
    en_cache = _cache_zona.get(clave)
    ahora = time.monotonic()
    if en_cache is not None and ahora - en_cache[0] < _TTL_SEG:
        return en_cache[1]

    codigo: Optional[str] = None
    try:
        with get_connection() as conn:
            cur = conn.cursor()
            cur.execute(
                """
                SELECT code
                  FROM zones
                 WHERE active = TRUE
                   AND code LIKE 'habana_%%'
                   AND ST_Contains(geom::geometry,
                                   ST_SetSRID(ST_MakePoint(%s, %s), 4326))
                 ORDER BY id
                 LIMIT 1
                """,
                (float(lng), float(lat)),
            )
            fila = cur.fetchone()
            if not fila:
                # Franja costera: el limite municipal de OSM se detiene antes
                # del mar (p.ej. Playa, cuyo poligono llega a lat 23.1346 y el
                # Malecon/Marina Hemingway estan a 23.14-23.156). Un punto que
                # no cae en ningun municipio se asigna al MAS CERCANO si esta
                # a menos de 3 km: determinista y correcto para la costa.
                cur.execute(
                    """
                    SELECT code,
                           ST_Distance(geom::geometry,
                                       ST_SetSRID(ST_MakePoint(%s, %s),
                                                  4326)::geography) AS d
                      FROM zones
                     WHERE active = TRUE
                       AND code LIKE 'habana_%%'
                     ORDER BY d
                     LIMIT 1
                    """,
                    (float(lng), float(lat)),
                )
                fila_cercana = cur.fetchone()
                if fila_cercana and float(fila_cercana[1]) <= 3000.0:
                    fila = (fila_cercana[0],)
            cur.close()
        if fila:
            codigo = str(fila[0])
    except Exception:
        # Tabla ausente o fallo transitorio: multiplicador 1.00, el viaje
        # se cobra como siempre. Nunca se tumba un viaje por la capa nueva.
        logger.exception("surge: no se pudo resolver la zona de %s,%s", lat, lng)
        codigo = None

    _cache_zona[clave] = (ahora, codigo)
    if len(_cache_zona) > 5000:
        _cache_zona.clear()
    return codigo


# ---------------------------------------------------------------------
# Multiplicador vigente de una zona
# ---------------------------------------------------------------------

def _fila_multiplicador(code: str) -> tuple[float, str, bool]:
    """(multiplicador, modo, activo) de `zone_surges`. Faltas -> 1.00."""
    from routers.Solicitud_de_viajes_v4 import get_connection  # noqa: circulo roto en caliente
    import psycopg2.extras

    ahora = time.monotonic()
    en_cache = _cache_mult.get(code)
    if en_cache is not None and ahora - en_cache[0] < _TTL_SEG:
        return en_cache[1], en_cache[2], en_cache[3]

    mult, modo, activo = 1.0, "manual", True
    try:
        with get_connection() as conn:
            cur = conn.cursor()
            cur.execute(
                """
                SELECT multiplier, mode, active
                  FROM zone_surges
                 WHERE zone_code = %s
                """,
                (code,),
            )
            fila = cur.fetchone()
            cur.close()
        if fila:
            mult = _redondear(fila[0])
            modo = str(fila[1] or "manual")
            activo = bool(fila[2])
    except Exception:
        logger.exception("surge: no se pudo leer zone_surges de %s", code)

    _cache_mult[code] = (ahora, mult, modo, activo)
    return mult, modo, activo


def invalidar_cache() -> None:
    """El panel cambia valores/recalcula: hay que refrescar en caliente."""
    _cache_zona.clear()
    _cache_mult.clear()
    _cache_metricas.clear()


def multiplicador_zona_origen(lat: float, lng: float) -> tuple[float, Optional[str]]:
    """(multiplicador, zone_code) del origen del viaje.

    Devuelve (1.00, None) cuando el origen no cae en ningun municipio de
    La Habana, cuando la zona esta inactiva o cuando algo falla.
    """
    try:
        code = zona_de_punto(lat, lng)
    except Exception:
        logger.exception("surge: fallo resolviendo zona de origen")
        return 1.0, None
    if not code:
        return 1.0, None
    mult, _modo, activo = _fila_multiplicador(code)
    if not activo:
        return 1.0, code
    return mult, code


# ---------------------------------------------------------------------
# Metricas de los 2 criterios del modo automatico
# ---------------------------------------------------------------------

async def metricas_por_zona() -> dict[str, dict]:
    """Choferes en la zona y carreras en la ultima hora, por municipio.

    Choferes: posiciones vivas en Garnet (`driver:pos:{id}`, TTL 120 s) de
    los choferes habilitados, clasificadas con PostGIS contra `zones`.
    Carreras: viajes activos/pedidos cuyo `request_location` cae en el
    municipio dentro de la ventana de 1 hora.

    ASYNC: `garnet` es el cliente redis ASINCRONO del modulo de viajes.
    Llamar `pipe.execute()` sin `await` dejaba un coroutine sin consumir y
    los "choferes en zona" quedaban en 0 para siempre (el except tragaba el
    TypeError de iterar el coroutine).
    """
    from routers.Solicitud_de_viajes_v4 import (get_connection, garnet,
                                                chofer_coleccion)

    ahora = time.monotonic()
    en_cache = _cache_metricas.get("todas")
    if en_cache is not None and ahora - en_cache[0] < _TTL_SEG:
        return en_cache[1]

    metricas = {code: {"choferes": 0, "carreras": 0} for code, _ in ZONAS_HABANA}

    posiciones: list[tuple[float, float]] = []
    try:
        docs = chofer_coleccion.find(
            {"$or": [{"estado_habilitacion": {"$exists": False}},
                     {"estado_habilitacion": "aprobado"}]},
            {"_id": 1},
        ).limit(500)
        ids = [str(d["_id"]) for d in docs]
        if ids:
            pipe = garnet.pipeline(transaction=False)
            for did in ids:
                pipe.get("driver:pos:%s" % did)
            crudo = await pipe.execute() or []
            for valor in crudo:
                if not valor:
                    continue
                partes = str(valor).split(",")
                if len(partes) != 2:
                    continue
                try:
                    lat, lng = float(partes[0]), float(partes[1])
                except ValueError:
                    continue
                posiciones.append((lat, lng))
    except Exception:
        logger.exception("surge: no se pudieron leer posiciones de choferes")

    try:
        from routers.Solicitud_de_viajes_v4 import ESTADOS_VIAJE_ACTIVO
    except Exception:
        ESTADOS_VIAJE_ACTIVO = ("requested", "accepted", "driver_on_the_way",
                                "driver_arrived", "in_progress")

    try:
        with get_connection() as conn:
            cur = conn.cursor()

            # Choferes por zona: una sola pasada PostGIS con los puntos vivos.
            if posiciones:
                valores = ", ".join(
                    "(ST_SetSRID(ST_MakePoint(%s, %s), 4326))" % (lng, lat)
                    for lat, lng in posiciones)
                cur.execute(
                    f"""
                    SELECT z.code, COUNT(*)::int
                      FROM (VALUES {valores}) AS p(geom)
                      JOIN zones z
                        ON z.active = TRUE
                       AND z.code LIKE 'habana_%'
                       AND ST_Contains(z.geom::geometry, p.geom::geometry)
                     GROUP BY z.code
                    """
                )
                for code, n in cur.fetchall():
                    if code in metricas:
                        metricas[code]["choferes"] = int(n)

            # Carreras en la ventana de 1 hora (criterio 2).
            #
            # CUIDADO con el escape: esta query va con parametros, asi que
            # psycopg2 pide `habana_%%` (el `%` simple lo interpreta como
            # placeholder y reventaba con IndexError — por eso el panel veia
            # 0 choferes y 0 carreras).
            estados = ", ".join(["%s"] * len(ESTADOS_VIAJE_ACTIVO))
            cur.execute(
                f"""
                SELECT z.code, COUNT(*)::int
                  FROM trips t
                  JOIN zones z
                    ON z.active = TRUE
                   AND z.code LIKE 'habana_%%'
                   AND ST_Contains(z.geom::geometry,
                                   t.request_location::geometry)
                 WHERE t.requested_at > NOW() - (%s * INTERVAL '1 minute')
                   AND t.status IN ({estados})
                 GROUP BY z.code
                """,
                (VENTANA_CARRERAS_MIN, *ESTADOS_VIAJE_ACTIVO),
            )
            for code, n in cur.fetchall():
                if code in metricas:
                    metricas[code]["carreras"] = int(n)
            cur.close()
    except Exception:
        logger.exception("surge: no se pudieron calcular las metricas")

    _cache_metricas["todas"] = (ahora, metricas)

    # Refresco automatico: si toca, recalcula las zonas en modo automatic
    # ANTES de devolver. Se hace aqui (y no en un cron) porque la lectura
    # regular de zonas es el reloj natural del sistema; el guard de
    # `_en_recalculo` evita la recursion (el recalculo vuelve a leer
    # metricas) y `_ultimo_recalculo` evita recalculos en cada llamada.
    global _ultimo_recalculo, _en_recalculo
    if not _en_recalculo and (
            time.monotonic() - _ultimo_recalculo) >= INTERVALO_RECALCULO_AUTO:
        _ultimo_recalculo = time.monotonic()
        try:
            with get_connection() as conn:
                cur = conn.cursor()
                cur.execute(
                    """
                    SELECT COUNT(*) FROM zone_surges
                     WHERE zone_code LIKE 'habana_%%'
                       AND mode = 'automatic' AND active = TRUE
                    """
                )
                automaticas = int(cur.fetchone()[0])
                cur.close()
            if automaticas:
                _en_recalculo = True
                try:
                    await recalcular_automatico()
                finally:
                    _en_recalculo = False
        except Exception:
            logger.exception("surge: fallo el refresco automatico")

    return metricas


async def nivel_demanda(code: str, metricas: Optional[dict] = None) -> float:
    """Nivel de demanda [0..1] que pinta la capa de calor.

    Es el mismo score del modo automatico (carreras directo, choferes
    inverso): la capa y el precio cuentan la misma historia.
    """
    if metricas is None:
        metricas = await metricas_por_zona()
    datos = metricas.get(code) or {"choferes": 0, "carreras": 0}
    carreras = [z["carreras"] for z in metricas.values()]
    choferes = [z["choferes"] for z in metricas.values()]
    ref_carreras = max(max(carreras) if carreras else 0, 5)
    ref_choferes = max(max(choferes) if choferes else 0, 1)
    carreras_norm = min(1.0, datos["carreras"] / float(ref_carreras))
    choferes_norm = min(1.0, datos["choferes"] / float(ref_choferes))
    score = (PESOS_DEFECTO["carreras"] * carreras_norm
             + PESOS_DEFECTO["choferes"] * (1.0 - choferes_norm))
    if score < 0.0:
        return 0.0
    if score > 1.0:
        return 1.0
    return round(score, 3)


async def recalcular_automatico() -> dict:
    """Recalcula y persiste el multiplicador de las zonas en modo automatico.

    Formula: normalizar cada criterio a [0,1] y combinarlo con los pesos
    configurables de la zona:

        score = w_carreras x carreras_norm + w_choferes x (1 - choferes_norm)
        multiplicador = 0.50 + 1.00 x score   (paso 0.01, tope [0.50, 1.50])

    Con demanda nula el multiplicador queda en el suelo de 0.50 (no baja
    mas, por politica comercial); con demanda maxima llega a 1.50. Las
    zonas en modo manual NO se tocan y los viajes ya solicitados
    tampoco: ellos llevaron su multiplicador congelado al crearse.
    """
    from routers.Solicitud_de_viajes_v4 import get_connection

    metricas = await metricas_por_zona()
    carreras = [z["carreras"] for z in metricas.values()]
    choferes = [z["choferes"] for z in metricas.values()]
    ref_carreras = max(max(carreras) if carreras else 0, 5)
    ref_choferes = max(max(choferes) if choferes else 0, 1)

    actualizados: dict[str, float] = {}
    try:
        with get_connection() as conn:
            cur = conn.cursor()
            cur.execute(
                """
                SELECT zone_code, mode, active, weights
                  FROM zone_surges
                 WHERE zone_code LIKE 'habana_%'
                """
            )
            filas = cur.fetchall()
            for code, modo, activo, pesos in filas:
                if not activo or str(modo) != "automatic":
                    continue
                datos = metricas.get(code) or {"choferes": 0, "carreras": 0}
                carreras_norm = min(1.0, datos["carreras"] / float(ref_carreras))
                choferes_norm = min(1.0, datos["choferes"] / float(ref_choferes))
                pesos = pesos if isinstance(pesos, dict) else {}
                w_carreras = float(pesos.get("carreras", PESOS_DEFECTO["carreras"]))
                w_choferes = float(pesos.get("choferes", PESOS_DEFECTO["choferes"]))
                total = w_carreras + w_choferes
                if total <= 0:
                    w_carreras, w_choferes, total = 0.6, 0.4, 1.0
                score = (w_carreras * carreras_norm
                         + w_choferes * (1.0 - choferes_norm)) / total
                nuevo = _redondear(0.50 + 1.00 * score)
                cur.execute(
                    """
                    UPDATE zone_surges
                       SET multiplier = %s, updated_at = NOW(), updated_by = 'automatico'
                     WHERE zone_code = %s
                    """,
                    (nuevo, code),
                )
                cur.execute(
                    """
                    INSERT INTO zone_surge_history
                        (zone_code, multiplier, mode, reason, created_by)
                    VALUES (%s, %s, 'automatic', %s, 'automatico')
                    """,
                    (code, nuevo,
                     "choferes=%d carreras=%d" % (datos["choferes"],
                                                  datos["carreras"])),
                )
                actualizados[code] = nuevo
            conn.commit()
            cur.close()
    except Exception:
        logger.exception("surge: fallo el recalculo automatico")
        raise

    global _ultimo_recalculo
    _ultimo_recalculo = time.monotonic()
    invalidar_cache()
    return {"actualizados": actualizados, "metricas": metricas,
            "ventana_min": VENTANA_CARRERAS_MIN}
