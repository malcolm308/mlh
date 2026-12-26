"""Demanda dinamica: multiplicadores por municipio (La Habana).

Endpoints para la app de chofer de prueba (CHOFER_PRUEBA=true) y para el
panel de administracion:

    GET  /demand/zones                              (app chofer test)
    GET  /admin/surge/zones                          (panel)
    PUT  /admin/surge/zones/{code}/multiplier        (panel)
    PUT  /admin/surge/zones/{code}/mode              (panel)
    POST /admin/surge/recalculate                   (panel)
    GET  /admin/surge/zones/{code}/history           (panel)

El multiplicador NO toca el precio final de la formula: solo entra en la
tarifa base del tipo de vehiculo, dentro de `_price_breakdown`. Rango
0.50-1.50 (paso 0.01). Los viajes ya solicitados llevan su valor
congelado (`surge_multiplier_applied`, `surge_zone_id`,
`surge_locked_at` en `trips`).
"""
from __future__ import annotations

import json
import logging
from typing import Optional

from fastapi import APIRouter, Header, HTTPException

from routers.Solicitud_de_viajes_v4 import (  # noqa: E402
    chofer_coleccion,
    get_connection,
    garnet,
)
from routers.Solicitud_de_viajes_v4 import verify_token_chofer  # noqa: E402
from services.surge_zonas import (  # noqa: E402
    CODIGOS_HABANA,
    ZONAS_HABANA,
    metricas_por_zona,
    nivel_demanda,
    recalcular_automatico,
    invalidar_cache,
)
from db.Administración.auth import verify_token as verify_admin_token

logger = logging.getLogger(__name__)

router = APIRouter(tags=["Demanda"])


# ===================== AUTENTICACION =====================

def _token_de_chofer(authorization: Optional[str]) -> dict:
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="Token requerido")
    payload = verify_token_chofer(authorization.split(" ", 1)[1].strip())
    if not payload:
        raise HTTPException(status_code=401, detail="Token invalido")
    return payload


def _token_de_admin(authorization: Optional[str]) -> dict:
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="Token requerido")
    payload = verify_admin_token(authorization.split(" ", 1)[1].strip())
    if not payload:
        raise HTTPException(status_code=401, detail="Token invalido")
    return payload


# ===================== ZONAS PARA LA APP =====================

@router.get("/demand/zones")
async def zonas_demanda(authorization: Optional[str] = Header(default=None)):
    """Zonas de La Habana con multiplicador y demanda, para la capa de calor
    de la app de chofer de prueba.

    Devuelve los 15 municipios con su geometria GeoJSON, el multiplicador
    vigente (0.00-1.50), el modo, el nivel de demanda [0..1] y las metricas
    de los 2 criterios del modo automatico. Si Postgres falla se responde
    con una lista vacia: la app no pinta la capa y el mapa queda intacto.
    """
    _token_de_chofer(authorization)

    metricas = await metricas_por_zona()
    features: list[dict] = []
    try:
        with get_connection() as conn:
            import psycopg2.extras
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            cur.execute(
                """
                SELECT code, name,
                       ST_AsGeoJSON(geom::geometry, 5)::jsonb AS geometry,
                       ST_Y(ST_Centroid(geom::geometry)) AS centro_lat,
                       ST_X(ST_Centroid(geom::geometry)) AS centro_lng,
                       updated_at
                  FROM zones
                 WHERE active = TRUE AND code LIKE 'habana_%'
                 ORDER BY id
                """
            )
            filas = cur.fetchall()
            cur.close()
    except Exception:
        logger.exception("demand/zones: no se pudo leer `zones`")
        filas = []

    for fila in filas:
        code = str(fila["code"])
        if code not in CODIGOS_HABANA:
            continue
        mult, modo, activo = 1.0, "manual", True
        try:
            from services.surge_zonas import _fila_multiplicador
            mult, modo, activo = _fila_multiplicador(code)
        except Exception:
            logger.exception("demand/zones: multiplicador de %s", code)
        datos = metricas.get(code) or {"choferes": 0, "carreras": 0}
        nombre = None
        for c, n in ZONAS_HABANA:
            if c == code:
                nombre = n
                break
        updated = fila.get("updated_at")
        features.append({
            "zone_id": code,
            "name": nombre or fila.get("name") or code,
            "geometry": fila.get("geometry"),
            "center": [fila.get("centro_lat"), fila.get("centro_lng")],
            "demand_level": await nivel_demanda(code, metricas),
            "multiplier": float(mult),
            "mode": modo,
            "active": activo,
            "drivers_in_zone": int(datos.get("choferes", 0)),
            "rides_last_hour": int(datos.get("carreras", 0)),
            "updated_at": updated.isoformat() if updated else None,
        })

    return {"zones": features}


# ===================== PANEL =====================

def _nombre_de(code: str) -> str:
    for c, n in ZONAS_HABANA:
        if c == code:
            return n
    return code


async def _listar_zonas() -> list[dict]:
    """Estado de las 15 zonas: multiplicador, modo, metricas, historial."""
    metricas = await metricas_por_zona()
    filas: dict[str, dict] = {}
    try:
        import psycopg2.extras
        with get_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            cur.execute(
                """
                SELECT zone_code, multiplier, mode, active, weights,
                       updated_at, updated_by
                  FROM zone_surges
                 WHERE zone_code LIKE 'habana_%'
                """
            )
            for fila in cur.fetchall():
                filas[str(fila["zone_code"])] = dict(fila)
            cur.close()
    except Exception:
        logger.exception("admin/surge: no se pudo leer zone_surges")

    zonas = []
    for code, nombre in ZONAS_HABANA:
        fila = filas.get(code)
        datos = metricas.get(code) or {"choferes": 0, "carreras": 0}
        zonas.append({
            "zone_id": code,
            "name": nombre,
            "multiplier": float(fila["multiplier"]) if fila else 1.00,
            "mode": str(fila["mode"]) if fila else "manual",
            "active": bool(fila["active"]) if fila else True,
            "weights": fila.get("weights") if fila else None,
            "drivers_in_zone": int(datos.get("choferes", 0)),
            "rides_last_hour": int(datos.get("carreras", 0)),
            "updated_at": (fila["updated_at"].isoformat()
                           if fila and fila.get("updated_at") else None),
            "updated_by": fila.get("updated_by") if fila else None,
        })
    return zonas


@router.get("/admin/surge/zones")
async def admin_listar_zonas(authorization: Optional[str] = Header(default=None)):
    _token_de_admin(authorization)
    return {"zones": await _listar_zonas()}


@router.put("/admin/surge/zones/{zone_code}/multiplier")
async def admin_fijar_multiplicador(
        zone_code: str,
        cuerpo: dict,
        authorization: Optional[str] = Header(default=None)):
    """Fija el multiplicador manual de una zona (0.50-1.50, paso 0.01).

    Al guardar la zona pasa a modo manual. Los viajes ya solicitados NO
    cambian: su multiplicador quedo congelado al pedirse.
    """
    token = _token_de_admin(authorization)
    code = zone_code.strip()
    if code not in CODIGOS_HABANA:
        raise HTTPException(status_code=404, detail="Zona desconocida")
    try:
        valor = float(cuerpo.get("multiplier"))
    except (TypeError, ValueError):
        raise HTTPException(status_code=422, detail="multipplier debe ser un numero")
    if valor < 0.5 or valor > 1.5:
        raise HTTPException(status_code=422,
                            detail="El multiplicador debe estar entre 0.50 y 1.50")
    valor = round(valor, 2)

    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            """
            INSERT INTO zone_surges (zone_code, multiplier, mode, active,
                                     updated_at, updated_by)
            VALUES (%s, %s, 'manual', TRUE, NOW(), %s)
            ON CONFLICT (zone_code) DO UPDATE
                SET multiplier = EXCLUDED.multiplier,
                    mode = 'manual',
                    updated_at = NOW(),
                    updated_by = EXCLUDED.updated_by
            """,
            (code, valor, str(token.get("sub") or "panel")),
        )
        cur.execute(
            """
            INSERT INTO zone_surge_history
                (zone_code, multiplier, mode, reason, created_by)
            VALUES (%s, %s, 'manual', %s, %s)
            """,
            (code, valor, "Fijado desde el panel", str(token.get("sub") or "panel")),
        )
        conn.commit()
        cur.close()

    invalidar_cache()
    return {"zone_id": code, "multiplier": valor, "mode": "manual"}


@router.put("/admin/surge/zones/{zone_code}/weights")
async def admin_fijar_pesos(
        zone_code: str,
        cuerpo: dict,
        authorization: Optional[str] = Header(default=None)):
    """Pesos del modo automatico de una zona: carreras y choferes (0-1).

    Se normalizan entre si al recalcular; subir `carreras` hace que la zona
    suba mas agresivo con la demanda, subir `choferes` la baja mas rapido
    con sobreoferta.
    """
    token = _token_de_admin(authorization)
    code = zone_code.strip()
    if code not in CODIGOS_HABANA:
        raise HTTPException(status_code=404, detail="Zona desconocida")
    try:
        w_carreras = float(cuerpo.get("carreras"))
        w_choferes = float(cuerpo.get("choferes"))
    except (TypeError, ValueError):
        raise HTTPException(status_code=422,
                            detail="carreras/choferes deben ser numeros")
    if w_carreras < 0 or w_choferes < 0 or (w_carreras + w_choferes) <= 0:
        raise HTTPException(
            status_code=422,
            detail="Los pesos deben ser >= 0 y su suma mayor que 0")

    pesos = {"carreras": round(w_carreras, 3), "choferes": round(w_choferes, 3)}
    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            """
            INSERT INTO zone_surges (zone_code, multiplier, mode, active,
                                     weights, updated_at, updated_by)
            VALUES (%s, 1.00, 'manual', TRUE, %s::jsonb, NOW(), %s)
            ON CONFLICT (zone_code) DO UPDATE
                SET weights = EXCLUDED.weights,
                    updated_at = NOW(),
                    updated_by = EXCLUDED.updated_by
            """,
            (code, json.dumps(pesos), str(token.get("sub") or "panel")),
        )
        cur.execute(
            """
            INSERT INTO zone_surge_history
                (zone_code, multiplier, mode, reason, created_by)
            VALUES (%s, 1.00, 'automatic', %s, %s)
            """,
            (code,
             "Pesos automatico: carreras=%s choferes=%s"
             % (pesos["carreras"], pesos["choferes"]),
             str(token.get("sub") or "panel")),
        )
        conn.commit()
        cur.close()

    invalidar_cache()
    return {"zone_id": code, "weights": pesos}


@router.put("/admin/surge/zones/{zone_code}/mode")
async def admin_fijar_modo(
        zone_code: str,
        cuerpo: dict,
        authorization: Optional[str] = Header(default=None)):
    """Cambia el modo de una zona: manual o automatic.

    Al pasar a automatic el multiplicador se recalcula en el siguiente
    ciclo (o con /admin/surge/recalculate). Al pasar a manual conserva el
    valor vigente y deja de recalcularse.
    """
    token = _token_de_admin(authorization)
    code = zone_code.strip()
    if code not in CODIGOS_HABANA:
        raise HTTPException(status_code=404, detail="Zona desconocida")
    modo = str(cuerpo.get("mode") or "").strip().lower()
    if modo not in ("manual", "automatic"):
        raise HTTPException(status_code=422, detail="mode debe ser manual|automatic")

    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            """
            INSERT INTO zone_surges (zone_code, multiplier, mode, active,
                                     updated_at, updated_by)
            VALUES (%s, 1.00, %s, TRUE, NOW(), %s)
            ON CONFLICT (zone_code) DO UPDATE
                SET mode = EXCLUDED.mode,
                    updated_at = NOW(),
                    updated_by = EXCLUDED.updated_by
            """,
            (code, modo, str(token.get("sub") or "panel")),
        )
        cur.execute(
            """
            INSERT INTO zone_surge_history
                (zone_code, multiplier, mode, reason, created_by)
            VALUES (%s, %s, %s, %s, %s)
            """,
            (code, 1.00, modo, "Modo cambiado desde el panel",
             str(token.get("sub") or "panel")),
        )
        conn.commit()
        cur.close()

    invalidar_cache()
    return {"zone_id": code, "mode": modo}


@router.put("/admin/surge/zones/{zone_code}/active")
async def admin_fijar_activa(
        zone_code: str,
        cuerpo: dict,
        authorization: Optional[str] = Header(default=None)):
    """Activa/desactiva la politica en una zona. Inactiva => 1.00."""
    token = _token_de_admin(authorization)
    code = zone_code.strip()
    if code not in CODIGOS_HABANA:
        raise HTTPException(status_code=404, detail="Zona desconocida")
    activa = cuerpo.get("active") is not False
    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            """
            INSERT INTO zone_surges (zone_code, multiplier, mode, active,
                                     updated_at, updated_by)
            VALUES (%s, 1.00, 'manual', %s, NOW(), %s)
            ON CONFLICT (zone_code) DO UPDATE
                SET active = EXCLUDED.active,
                    updated_at = NOW(),
                    updated_by = EXCLUDED.updated_by
            """,
            (code, activa, str(token.get("sub") or "panel")),
        )
        conn.commit()
        cur.close()
    invalidar_cache()
    return {"zone_id": code, "active": activa}


@router.post("/admin/surge/reset")
async def admin_reset_todos(authorization: Optional[str] = Header(default=None)):
    """Desactiva la demanda: TODAS las zonas vuelven a 1.00 (manual).

    Es el interruptor global de apagado. Los viajes ya solicitados NO
    cambian: su multiplicador quedo congelado al pedirse.
    """
    token = _token_de_admin(authorization)
    by = str(token.get("sub") or "panel")
    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            """
            UPDATE zone_surges
               SET multiplier = 1.00, mode = 'manual',
                   updated_at = NOW(), updated_by = %s
             WHERE zone_code LIKE 'habana_%%'
            """,
            (by,),
        )
        afectadas = cur.rowcount
        cur.execute(
            """
            INSERT INTO zone_surge_history
                (zone_code, multiplier, mode, reason, created_by)
            SELECT zone_code, 1.00, 'manual',
                   'Reset global: demanda apagada', %s
              FROM zone_surges
             WHERE zone_code LIKE 'habana_%%'
            """,
            (by,),
        )
        conn.commit()
        cur.close()

    invalidar_cache()
    return {"ok": True, "zonas": afectadas, "multiplier": 1.00, "mode": "manual"}


@router.post("/admin/surge/recalculate")
async def admin_recalcular(authorization: Optional[str] = Header(default=None)):
    """Fuerza el recalculo de las zonas en modo automatico AHORA."""
    _token_de_admin(authorization)
    resultado = await recalcular_automatico()
    return {
        "ok": True,
        "ventana_min": resultado["ventana_min"],
        "actualizados": [
            {"zone_id": code, "multiplier": mult,
             "name": _nombre_de(code)}
            for code, mult in sorted(resultado["actualizados"].items())
        ],
    }


@router.get("/admin/surge/zones/{zone_code}/history")
async def admin_historial(
        zone_code: str,
        authorization: Optional[str] = Header(default=None)):
    _token_de_admin(authorization)
    code = zone_code.strip()
    if code not in CODIGOS_HABANA:
        raise HTTPException(status_code=404, detail="Zona desconocida")
    try:
        import psycopg2.extras
        with get_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            cur.execute(
                """
                SELECT multiplier, mode, reason, created_at, created_by
                  FROM zone_surge_history
                 WHERE zone_code = %s
                 ORDER BY created_at DESC
                 LIMIT 50
                """,
                (code,),
            )
            filas = cur.fetchall()
            cur.close()
    except Exception:
        logger.exception("admin/surge: historial de %s", code)
        filas = []
    return {"zone_id": code, "name": _nombre_de(code),
            "historial": [dict(f) for f in filas]}
