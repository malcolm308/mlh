"""Verificacion del telefono de un pasajero mediante el bot de Telegram.

Flujo:
  1. La app pide una sesion (`crear_sesion`) y recibe un enlace profundo
     `https://t.me/<bot>?start=verif_<sesion>`.
  2. El pasajero abre el bot y comparte su contacto (Telegram garantiza que el
     telefono es suyo). El bot comprueba que coincide con el registrado y envia
     un codigo de 6 digitos.
  3. La app manda el codigo (`confirmar_codigo`); la cuenta queda
     `telefono_verificado = True`.

Las sesiones viven en Mongo con indice TTL; el codigo se guarda hasheado con
sal y tiene vencimiento e intentos limitados.
"""
from __future__ import annotations

import hashlib
import hmac
import logging
import os
import secrets
from datetime import datetime, timedelta, timezone
from typing import Optional

import httpx
from bson import ObjectId

from db.Cliente.connection import cliente_db
from services.telefono import normalizar_telefono

logger = logging.getLogger(__name__)

COLECCION = "verificacion_telefono"
TTL_SESION_S = 15 * 60
TTL_CODIGO_S = 10 * 60
MAX_INTENTOS = 5
INDICE_TTL = "ttl_verificacion_telefono"

_indice_listo = False
_bot_username_cache: Optional[str] = None


def _ahora() -> datetime:
    """UTC naive, como el resto de documentos de cliente/telegram."""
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


def _hash_codigo(codigo: str, sal: str) -> str:
    return hashlib.sha256(("%s:%s" % (sal, codigo)).encode("utf-8")).hexdigest()


def _users():
    return cliente_db["users"]


def _cliente_por_id(client_id: str) -> Optional[dict]:
    try:
        oid = ObjectId(client_id)
    except Exception:  # noqa: BLE001
        return None
    return _users().find_one({"_id": oid})


def telefono_verificado(client_id: str) -> bool:
    doc = _cliente_por_id(client_id) or {}
    return doc.get("telefono_verificado") is True


def crear_sesion(client_id: str) -> dict:
    """Crea una sesion nueva (invalidando las anteriores del cliente)."""
    col = _coleccion()
    ahora = _ahora()
    try:
        col.delete_many({"client_id": client_id})
    except Exception:  # noqa: BLE001
        logger.warning("No se pudieron limpiar sesiones viejas de %s",
                       client_id, exc_info=True)
    sesion = secrets.token_urlsafe(24)
    expira = ahora + timedelta(seconds=TTL_SESION_S)
    col.insert_one({
        "_id": sesion,
        "client_id": client_id,
        "creada": ahora,
        "expira_at": expira,
        "codigo_enviado": False,
        "intentos": 0,
    })
    return {"sesion": sesion, "expira_at": expira}


def sesion_por_token(sesion: str) -> Optional[dict]:
    if not sesion:
        return None
    doc = _coleccion().find_one({"_id": sesion})
    if not doc:
        return None
    expira = doc.get("expira_at")
    if isinstance(expira, datetime) and expira < _ahora():
        return None
    return doc


def registrar_chat(sesion: str, chat_id: int) -> Optional[dict]:
    col = _coleccion()
    doc = sesion_por_token(sesion)
    if not doc:
        return None
    col.update_one({"_id": sesion}, {"$set": {"chat_id": int(chat_id)}})
    doc["chat_id"] = int(chat_id)
    return doc


def sesion_por_chat(chat_id: int) -> Optional[dict]:
    ahora = _ahora()
    try:
        cursor = (_coleccion()
                  .find({"chat_id": int(chat_id), "expira_at": {"$gt": ahora}})
                  .sort("creada", -1).limit(1))
        docs = list(cursor)
        return docs[0] if docs else None
    except Exception:  # noqa: BLE001
        logger.exception("No se pudo buscar la sesion de verificacion del chat %s",
                         chat_id)
        return None


def generar_codigo_para_chat(chat_id: int, telefono: str) -> dict:
    """Valida el contacto compartido y genera el codigo de 6 digitos."""
    digitos = normalizar_telefono(telefono)
    if len(digitos) < 7:
        return {"ok": False, "motivo": "telefono_invalido"}
    doc = sesion_por_chat(chat_id)
    if not doc:
        return {"ok": False, "motivo": "sin_sesion"}
    cliente = _cliente_por_id(str(doc.get("client_id") or ""))
    if not cliente:
        return {"ok": False, "motivo": "cliente_no_encontrado"}
    registrado = normalizar_telefono(
        cliente.get("numero_de_telefono") or cliente.get("phone"))
    if registrado != digitos:
        return {"ok": False, "motivo": "telefono_no_coincide"}
    codigo = "%06d" % secrets.randbelow(1000000)
    sal = secrets.token_hex(8)
    ahora = _ahora()
    _coleccion().update_one(
        {"_id": doc["_id"]},
        {"$set": {
            "codigo_hash": _hash_codigo(codigo, sal),
            "codigo_sal": sal,
            "codigo_enviado": True,
            "codigo_expira_at": ahora + timedelta(seconds=TTL_CODIGO_S),
            "codigo_enviado_at": ahora,
            "intentos": 0,
        }},
    )
    return {"ok": True, "codigo": codigo, "client_id": str(doc["client_id"])}


def estado(client_id: str) -> dict:
    doc = sesion_por_chat_cliente(client_id)
    ahora = _ahora()
    enviado = bool(doc and doc.get("codigo_enviado"))
    expira = doc.get("codigo_expira_at") if doc else None
    restantes = None
    if isinstance(expira, datetime):
        restantes = max(0, int((expira - ahora).total_seconds()))
    return {
        "telefono_verificado": telefono_verificado(client_id),
        "codigo_enviado": enviado and (restantes is None or restantes > 0),
        "expira_en_secs": restantes if enviado else None,
    }


def sesion_por_chat_cliente(client_id: str) -> Optional[dict]:
    ahora = _ahora()
    try:
        cursor = (_coleccion()
                  .find({"client_id": client_id, "expira_at": {"$gt": ahora}})
                  .sort("creada", -1).limit(1))
        docs = list(cursor)
        return docs[0] if docs else None
    except Exception:  # noqa: BLE001
        logger.exception("No se pudo leer la sesion de verificacion de %s",
                         client_id)
        return None


def confirmar_codigo(client_id: str, codigo: str) -> dict:
    """Valida el codigo de 6 digitos contra la sesion activa del cliente."""
    limpio = "".join(ch for ch in str(codigo or "") if ch.isdigit())
    if len(limpio) != 6:
        return {"ok": False, "motivo": "formato", "intentos_restantes": None}
    doc = sesion_por_chat_cliente(client_id)
    if not doc or not doc.get("codigo_enviado"):
        return {"ok": False, "motivo": "sin_codigo", "intentos_restantes": None}
    ahora = _ahora()
    expira = doc.get("codigo_expira_at")
    if isinstance(expira, datetime) and expira < ahora:
        return {"ok": False, "motivo": "expirado", "intentos_restantes": 0}
    intentos = int(doc.get("intentos") or 0)
    if intentos >= MAX_INTENTOS:
        return {"ok": False, "motivo": "bloqueado", "intentos_restantes": 0}
    esperado = _hash_codigo(limpio, str(doc.get("codigo_sal") or ""))
    if not hmac.compare_digest(esperado, str(doc.get("codigo_hash") or "")):
        intentos += 1
        _coleccion().update_one({"_id": doc["_id"]},
                                {"$set": {"intentos": intentos}})
        return {
            "ok": False,
            "motivo": "incorrecto",
            "intentos_restantes": max(0, MAX_INTENTOS - intentos),
        }
    _marcar_verificado(client_id)
    try:
        _coleccion().delete_many({"client_id": client_id})
    except Exception:  # noqa: BLE001
        logger.warning("No se pudieron borrar las sesiones de %s", client_id,
                       exc_info=True)
    return {"ok": True, "telefono_verificado": True}


def _marcar_verificado(client_id: str) -> None:
    try:
        oid = ObjectId(client_id)
    except Exception:  # noqa: BLE001
        return
    _users().update_one(
        {"_id": oid},
        {"$set": {"telefono_verificado": True,
                  "telefono_verificado_at": _ahora()}},
    )


async def nombre_bot() -> Optional[str]:
    """Usuario del bot (sin @) para armar el enlace profundo `t.me/<bot>`."""
    global _bot_username_cache
    if _bot_username_cache:
        return _bot_username_cache
    directo = (os.getenv("TELEGRAM_BOT_USERNAME") or "").strip().lstrip("@")
    if directo:
        _bot_username_cache = directo
        return directo
    token = (os.getenv("TELEGRAM_BOT_TOKEN") or "").strip()
    if not token:
        return None
    try:
        async with httpx.AsyncClient(timeout=8.0) as cliente:
            respuesta = await cliente.get(
                "https://api.telegram.org/bot%s/getMe" % token)
        cuerpo = respuesta.json()
        username = ((cuerpo.get("result") or {}).get("username") or "").strip()
        if username:
            _bot_username_cache = username
            return username
    except Exception:  # noqa: BLE001
        logger.warning("No se pudo consultar getMe del bot de Telegram",
                       exc_info=True)
    return None


async def url_telegram(sesion: str) -> Optional[str]:
    username = await nombre_bot()
    if not username:
        return None
    return "https://t.me/%s?start=verif_%s" % (username, sesion)
