"""Endpoints de verificacion del telefono del pasajero (bot de Telegram)."""
from __future__ import annotations

from typing import Optional

from fastapi import APIRouter, Depends, Header, HTTPException
from pydantic import BaseModel, ConfigDict

from db.Cliente.auth import verify_token as verify_token_cliente
from db.Cliente.connection import cliente_db
from services import verificacion_cliente as servicio

router = APIRouter(prefix="/cliente/verificacion",
                   tags=["Verificacion de cliente"])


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
            from bson import ObjectId
            user = cliente_db["users"].find_one(
                {"_id": ObjectId(str(payload["id"]))})
        except Exception:  # noqa: BLE001
            user = None
    if not user:
        raise HTTPException(status_code=403, detail="Cliente no encontrado")
    return {"id": str(user["_id"]), "email": user.get("email")}


class ConfirmarCodigoIn(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    codigo: str


@router.post("/iniciar")
async def iniciar_verificacion(
    admin: dict = Depends(_cliente_actual),
):
    """Crea la sesion y devuelve el enlace profundo al bot de Telegram."""
    client_id = admin["id"]
    if servicio.telefono_verificado(client_id):
        return {"telefono_verificado": True, "telegram_url": None,
                "sesion": None}
    datos = servicio.crear_sesion(client_id)
    url = await servicio.url_telegram(datos["sesion"])
    if not url:
        raise HTTPException(
            status_code=503,
            detail="La verificación por Telegram no está configurada ahora mismo.")
    return {
        "telefono_verificado": False,
        "sesion": datos["sesion"],
        "telegram_url": url,
        "expira_en_secs": servicio.TTL_SESION_S,
    }


@router.get("/estado")
async def estado_verificacion(
    admin: dict = Depends(_cliente_actual),
):
    return servicio.estado(admin["id"])


@router.post("/confirmar")
async def confirmar_verificacion(
    body: ConfirmarCodigoIn,
    admin: dict = Depends(_cliente_actual),
):
    resultado = servicio.confirmar_codigo(admin["id"], body.codigo)
    if resultado.get("ok"):
        return resultado
    motivos = {
        "formato": "Escribe el código de 6 dígitos.",
        "sin_codigo": "Primero solicita el código en Telegram.",
        "expirado": "El código venció. Solicita uno nuevo en Telegram.",
        "bloqueado": "Demasiados intentos. Solicita un código nuevo en Telegram.",
        "incorrecto": "Código incorrecto.",
    }
    motivo = resultado.get("motivo") or "incorrecto"
    detalle = motivos.get(motivo, "Código incorrecto.")
    if motivo == "incorrecto" and resultado.get("intentos_restantes") is not None:
        detalle += " Intentos restantes: %d." % resultado["intentos_restantes"]
    raise HTTPException(status_code=400, detail=detalle)
