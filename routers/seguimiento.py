"""Seguimiento publico de un viaje compartido por el pasajero.

El cliente crea un enlace desde la app (autenticado); quien lo recibe abre
`/seguir/<token>` sin login y la pagina consulta `/api/seguimiento/<token>`.
El token es aleatorio, revocable, caduca solo (TTL en Mongo) y solo expone
estado, vehiculo (modelo+matricula) y posicion; nunca telefonos ni el nombre
completo del pasajero.
"""
from __future__ import annotations

import json
import logging
import re
import secrets
from datetime import datetime, timedelta
from pathlib import Path
from typing import Optional

from fastapi import APIRouter, Depends, Header, HTTPException, Request
from fastapi.responses import HTMLResponse
from pydantic import BaseModel, ConfigDict
from bson import ObjectId

from db.Cliente.auth import verify_token as verify_token_cliente
from db.Cliente.connection import cliente_db
from db.Chofer.connection import chofer_db
from routers.Solicitud_de_viajes_v4 import (
    api_get_trip,
    garnet,
    get_trip,
)
from routers.app_updates import _base_publica

logger = logging.getLogger(__name__)

router = APIRouter(tags=["Seguimiento de viaje"])

COLECCION = "seguimientos_viaje"
TTL_SESION_S = 6 * 3600
INDICE_TTL = "ttl_seguimientos_viaje"
STATIC_DIR = Path(__file__).resolve().parent.parent / "static"

_ESTADOS_ACTIVOS = ("requested", "accepted", "driver_on_the_way",
                    "driver_arrived", "in_progress")
_ESTADOS_TEXTO = {
    "requested": "Buscando chófer",
    "accepted": "Chófer asignado",
    "driver_on_the_way": "El chófer va en camino",
    "driver_arrived": "El chófer llegó al punto",
    "in_progress": "Viaje en curso",
    "completed": "Viaje completado",
    "cancelled": "Viaje cancelado",
    "expired": "Viaje expirado",
}

_indice_listo = False


def _ahora() -> datetime:
    return datetime.utcnow()


def _coleccion():
    global _indice_listo
    col = cliente_db[COLECCION]
    if not _indice_listo:
        try:
            col.create_index("expira_at", expireAfterSeconds=0,
                             name=INDICE_TTL)
            _indice_listo = True
        except Exception:  # noqa: BLE001
            logger.warning("No se pudo crear el indice TTL de %s",
                           COLECCION, exc_info=True)
    return col


def _cliente_actual(authorization: Optional[str] = Header(None)) -> dict:
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="Token requerido")
    payload = verify_token_cliente(authorization.split(" ", 1)[1].strip())
    if not payload:
        raise HTTPException(status_code=401, detail="Token inválido")
    email = payload.get("sub")
    user = cliente_db["users"].find_one({"email": email}) if email else None
    if not user and payload.get("id"):
        try:
            user = cliente_db["users"].find_one(
                {"_id": ObjectId(str(payload["id"]))})
        except Exception:  # noqa: BLE001
            user = None
    if not user:
        raise HTTPException(status_code=403, detail="Cliente no encontrado")
    return {"id": str(user["_id"]), "email": user.get("email")}


def _viaje_del_cliente(trip_id: str, client_id: str) -> dict:
    trip = get_trip(trip_id)
    if not trip:
        raise HTTPException(status_code=404, detail="Viaje no encontrado")
    if str(trip.get("client_id") or "") != str(client_id):
        raise HTTPException(status_code=403,
                            detail="Ese viaje no pertenece a tu cuenta")
    return trip


def _url_publica(request: Request, token: str) -> str:
    return "%s/seguir/%s" % (_base_publica(request), token)


def _punto_wkt(valor) -> Optional[dict]:
    if not isinstance(valor, str):
        return None
    m = re.search(r"POINT\s*\(\s*([-0-9.]+)\s+([-0-9.]+)\s*\)", valor)
    if not m:
        return None
    try:
        return {"lng": float(m.group(1)), "lat": float(m.group(2))}
    except ValueError:
        return None


class PosicionClienteIn(BaseModel):
    model_config = ConfigDict(extra="forbid")

    lat: float
    lng: float
    bearing: Optional[float] = None
    accuracy: Optional[float] = None


@router.post("/trips/{trip_id}/seguimiento")
async def crear_seguimiento(
    trip_id: str,
    request: Request,
    admin: dict = Depends(_cliente_actual),
):
    """Crea (o reutiliza) el enlace publico de seguimiento del viaje."""
    trip = _viaje_del_cliente(trip_id, admin["id"])
    if str(trip.get("status") or "") not in _ESTADOS_ACTIVOS:
        raise HTTPException(
            status_code=400,
            detail="El viaje no está activo; no se puede compartir.")
    col = _coleccion()
    ahora = _ahora()
    existente = None
    try:
        existente = col.find_one({
            "trip_id": trip_id,
            "client_id": admin["id"],
            "revocado": {"$ne": True},
            "expira_at": {"$gt": ahora},
        })
    except Exception:  # noqa: BLE001
        logger.exception("No se pudo buscar seguimiento existente de %s", trip_id)
    if existente:
        token = str(existente["_id"])
    else:
        token = secrets.token_urlsafe(24)
        col.insert_one({
            "_id": token,
            "trip_id": trip_id,
            "client_id": admin["id"],
            "creado": ahora,
            "expira_at": ahora + timedelta(seconds=TTL_SESION_S),
            "revocado": False,
            "cliente_pos": None,
        })
    return {
        "ok": True,
        "token": token,
        "url": _url_publica(request, token),
        "expira_en_secs": TTL_SESION_S,
    }


@router.delete("/trips/{trip_id}/seguimiento")
async def revocar_seguimiento(
    trip_id: str,
    admin: dict = Depends(_cliente_actual),
):
    """Detiene el seguimiento: el enlace deja de servir de inmediato."""
    _viaje_del_cliente(trip_id, admin["id"])
    try:
        _coleccion().update_many(
            {"trip_id": trip_id, "client_id": admin["id"]},
            {"$set": {"revocado": True}},
        )
    except Exception:  # noqa: BLE001
        logger.exception("No se pudo revocar el seguimiento de %s", trip_id)
        raise HTTPException(status_code=500,
                            detail="No se pudo detener el seguimiento")
    return {"ok": True}


@router.post("/trips/{trip_id}/seguimiento/posicion")
async def posicion_cliente_seguimiento(
    trip_id: str,
    body: PosicionClienteIn,
    admin: dict = Depends(_cliente_actual),
):
    """Respaldo opcional: el cliente envia su GPS si el chofer no reporta."""
    if not (-90 <= body.lat <= 90 and -180 <= body.lng <= 180):
        raise HTTPException(status_code=400, detail="Coordenadas inválidas")
    _viaje_del_cliente(trip_id, admin["id"])
    pos = {
        "lat": float(body.lat),
        "lng": float(body.lng),
        "bearing": body.bearing,
        "ts": _ahora(),
    }
    try:
        _coleccion().update_many(
            {"trip_id": trip_id, "client_id": admin["id"],
             "revocado": {"$ne": True}},
            {"$set": {"cliente_pos": pos}},
        )
    except Exception:  # noqa: BLE001
        logger.exception("No se pudo guardar la posicion del cliente de %s",
                         trip_id)
    return {"ok": True}


def _vehiculo_de(trip: dict, enriched: dict) -> dict:
    modelo = enriched.get("driver_vehicle_model")
    matricula = enriched.get("driver_vehicle_plate")
    if not modelo or not matricula:
        driver_id = trip.get("driver_id")
        try:
            if driver_id and ObjectId.is_valid(str(driver_id)):
                chofer = chofer_db.users.find_one(
                    {"_id": ObjectId(str(driver_id))},
                    {"vehicle": 1}) or {}
                veh = chofer.get("vehicle") or {}
                marca = str(veh.get("Marca") or "").strip()
                mod = str(veh.get("model") or "").strip()
                modelo = modelo or (" ".join(filter(None, [marca, mod])) or None)
                matricula = matricula or str(veh.get("chapa") or "").strip() or None
        except Exception:  # noqa: BLE001
            logger.warning("No se pudo leer el vehiculo del chofer de %s",
                           trip.get("trip_id"), exc_info=True)
    return {"modelo": modelo, "matricula": matricula}


async def _ruta_guardada(trip_id: str) -> list:
    try:
        crudo = await garnet.get("trip:ruta:%s" % trip_id)
        if not crudo:
            return []
        datos = json.loads(crudo) if isinstance(crudo, str) else crudo
        coords = ((datos or {}).get("geometry") or {}).get("coordinates") or []
        salida = []
        for c in coords[:1500]:
            if isinstance(c, (list, tuple)) and len(c) >= 2:
                salida.append([float(c[1]), float(c[0])])  # [lat, lng]
        return salida
    except Exception:  # noqa: BLE001
        return []


@router.get("/api/seguimiento/{token}")
async def datos_seguimiento(token: str):
    """Datos publicos minimos del viaje compartido (sin datos personales)."""
    doc = None
    try:
        doc = _coleccion().find_one({"_id": token})
    except Exception:  # noqa: BLE001
        logger.exception("No se pudo leer el seguimiento")
    if not doc or doc.get("revocado") is True:
        raise HTTPException(status_code=404, detail="Seguimiento no disponible")
    expira = doc.get("expira_at")
    if isinstance(expira, datetime) and expira < _ahora():
        raise HTTPException(status_code=410, detail="El seguimiento expiró")

    trip_id = str(doc.get("trip_id") or "")
    trip = get_trip(trip_id)
    if not trip:
        raise HTTPException(status_code=404, detail="Viaje no encontrado")
    try:
        enriched = await api_get_trip(trip_id)
    except Exception:  # noqa: BLE001
        enriched = dict(trip)
    estado = str(enriched.get("status") or trip.get("status") or "")
    vehiculo = _vehiculo_de(trip, enriched)

    chofer_lat = enriched.get("driver_lat")
    chofer_lng = enriched.get("driver_lng")
    chofer = None
    if isinstance(chofer_lat, (int, float)) and isinstance(chofer_lng, (int, float)):
        chofer = {
            "lat": float(chofer_lat),
            "lng": float(chofer_lng),
            "bearing": enriched.get("driver_bearing"),
            "speed": enriched.get("driver_speed"),
        }
    cliente = None
    cpos = doc.get("cliente_pos") or {}
    if isinstance(cpos, dict) and cpos.get("lat") is not None:
        cliente = {
            "lat": float(cpos.get("lat")),
            "lng": float(cpos.get("lng")),
            "bearing": cpos.get("bearing"),
        }
    origen = _punto_wkt(trip.get("pickup_location")) or _punto_wkt(
        trip.get("request_location"))
    destino = _punto_wkt(trip.get("dropoff_location"))
    ruta = await _ruta_guardada(trip_id) if estado in _ESTADOS_ACTIVOS else []
    return {
        "estado": estado,
        "estado_texto": _ESTADOS_TEXTO.get(estado, estado),
        "vehiculo": vehiculo,
        "chofer": chofer,
        "cliente": cliente,
        "origen": origen,
        "destino": destino,
        "ruta": ruta,
        "actualizado": _ahora().isoformat() + "Z",
    }


@router.get("/seguir/{token}", response_class=HTMLResponse, include_in_schema=False)
async def pagina_seguimiento(token: str):
    """Pagina publica movil para el enlace compartido por WhatsApp."""
    pagina = STATIC_DIR / "seguimiento.html"
    if not pagina.is_file():
        raise HTTPException(status_code=404, detail="Página no disponible")
    html = pagina.read_text(encoding="utf-8")
    return HTMLResponse(
        content=html,
        headers={"Cache-Control": "no-store",
                 "X-Robots-Tag": "noindex, nofollow"},
    )
