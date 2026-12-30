"""Campana "Sabado de RapiTaxi": saldo promocional por cliente.

La campana NO es el descuento comercial de siempre (`routers/promociones.py`).
Aqui cada cliente recibe una bolsa virtual (`saldo_promocional`) con fecha de
vencimiento. Al cerrar un viaje se cobra primero esa bolsa y lo que falte se
paga en efectivo al chofer. El `Fondo` del cliente no se toca nunca.

El chofer recibe en su billetera el saldo promocional usado mas el bono de la
campana; el efectivo lo cobra en mano. El bono solo se paga si la campana esta
vigente y el cliente uso saldo promocional.

La expiracion es perezosa: si `ahora > fecha_expiracion_promocional`, el saldo
se trata como 0 y, al consultar el perfil, se deja guardado en 0. No hace falta
un cron.

Endpoints:
    POST /admin/promos/lanzar     lanza la campana a TODOS los clientes
    GET  /admin/promos/estado     estado vigente para el panel
    PUT  /admin/promos/topes      edita la cobertura (%) del saldo por tramo
    PUT  /admin/promos/editar     montos, caducidad y suspension de la campana
    POST /admin/promos/cancelar   cancela la campana y borra su saldo promocional

Las funciones de calculo (`saldo_promocional_vigente`, `bono_promocional`) las
usa `routers/Solicitud_de_viajes_v4.py` al crear y cerrar viajes.
"""

from __future__ import annotations

import logging
from datetime import datetime, timedelta, timezone
from decimal import Decimal, ROUND_HALF_UP
from typing import Any, Optional

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field

from db.Cliente.connection import cliente_db
from routers.promociones import (guardar_topes_saldo_promocional,
                                 leer_promocion, require_admin)

logger = logging.getLogger(__name__)

CENT = Decimal("0.01")

# Nombre interno de la campana. El panel puede lanzarla otra vez: el documento
# se actualiza (upsert) y todos los clientes reciben el saldo nuevo.
CAMPANA_ID = "sabado_rapitaxi"

# Titulo/mensaje que la app del cliente muestra en el dialogo de la campana.
# Es editable desde el panel y se guarda junto al saldo de cada cliente, para
# que la app no tenga que recompilarse para cambiar el texto de la campana.
TITULO_PROMO_POR_DEFECTO = "¡Hoy es sábado y el cuerpo lo sabe!"

router = APIRouter(prefix="/admin/promos", tags=["Campana promocional"])

_clientes = cliente_db["users"]
_campanas = cliente_db["campanas"]


# --------------------------------------------------------------------------
# Utilidades de fecha y dinero
# --------------------------------------------------------------------------

def _ahora_utc() -> datetime:
    """Ahora en UTC **naive**, que es como Mongo guarda las fechas."""
    return datetime.now(timezone.utc).replace(tzinfo=None)


def a_utc_naive(valor: Any) -> Optional[datetime]:
    """Normaliza una fecha de Mongo a UTC naive.

    Acepta datetime (aware o naive), ISO 8601 en texto y valores raros. Un
    datetime naive se asume UTC, igual que el resto de los timestamps del
    sistema.
    """
    if valor is None:
        return None
    if isinstance(valor, datetime):
        if valor.tzinfo is not None:
            return valor.astimezone(timezone.utc).replace(tzinfo=None)
        return valor
    if isinstance(valor, str):
        texto = valor.strip().replace("Z", "+00:00")
        try:
            return a_utc_naive(datetime.fromisoformat(texto))
        except ValueError:
            return None
    return None


def _dinero(valor: Any) -> Decimal:
    try:
        return Decimal(str(valor)).quantize(CENT, rounding=ROUND_HALF_UP)
    except (TypeError, ValueError, ArithmeticError):
        return Decimal("0.00")


def _numero_config(valor: Any, defecto: float) -> float:
    """Numero de la configuracion con respaldo, sin confundir 0 con ausente."""
    if valor is None:
        return defecto
    try:
        return float(valor)
    except (TypeError, ValueError):
        return defecto


# --------------------------------------------------------------------------
# Reglas de la campana
# --------------------------------------------------------------------------

def campana_no_expirada(doc: Optional[dict],
                        ahora: Optional[datetime] = None) -> bool:
    """True si la campana del cliente aun no ha vencido.

    NO mira la suspension: sirve para no borrar el saldo guardado mientras la
    campana esta suspendida (ver `expirar_saldo_si_vencido`).
    """
    if not doc:
        return False
    expira = a_utc_naive(doc.get("fecha_expiracion_promocional"))
    if expira is None:
        return False
    return (ahora or _ahora_utc()) <= expira


def campana_vigente(doc: Optional[dict],
                    ahora: Optional[datetime] = None) -> bool:
    """True si el cliente tiene campana, no ha vencido y no esta suspendida.

    La campana masiva se puede SUSPENDER desde el panel: mientras dure la
    suspension el saldo no se gasta, el bono no se paga y la app no la
    muestra, pero el saldo guardado se conserva para cuando se reanude.
    """
    if not doc:
        return False
    if doc.get("campana_suspendida"):
        return False
    return campana_no_expirada(doc, ahora)


def saldo_promocional_vigente(doc: Optional[dict],
                              ahora: Optional[datetime] = None) -> Decimal:
    """Saldo promocional disponible, con expiracion perezosa.

    Si `fecha_expiracion_promocional` ya paso, devuelve 0 sin importar lo que
    diga `saldo_promocional`.
    """
    if not doc:
        return Decimal("0.00")
    if not campana_vigente(doc, ahora):
        return Decimal("0.00")
    try:
        saldo = Decimal(str(doc.get("saldo_promocional") or 0))
    except (TypeError, ValueError, ArithmeticError):
        saldo = Decimal("0")
    return _dinero(max(Decimal("0"), saldo))


def bono_promocional(doc: Optional[dict],
                     ahora: Optional[datetime] = None) -> Decimal:
    """Bono que paga la campana al chofer, si sigue vigente.

    El llamador decide si se paga o no: solo cuando el cliente uso saldo
    promocional en el viaje (ver `complete_trip`).
    """
    if not campana_vigente(doc, ahora):
        return Decimal("0.00")
    try:
        return _dinero(max(Decimal("0"), Decimal(
            str(doc.get("monto_bono_chofer_campana") or 0))))
    except (TypeError, ValueError, ArithmeticError):
        return Decimal("0.00")


def factor_tope_saldo_promocional(distancia_km: Optional[float],
                                  promo: Optional[dict] = None) -> Decimal:
    """Fraccion maxima del precio que puede cubrir el saldo promocional.

    Regla por distancia de la carrera (mismos tramos que los coeficientes):
      * corta  (km <= coef_corto_km)  -> promo_tope_corto (0.50 = 50 %)
      * media  (km <= coef_medio_km)  -> promo_tope_medio (0.80 = 80 %)
      * larga  (km >  coef_medio_km)  -> promo_tope_largo (1.00 = 100 %)

    Sin distancia (p. ej. llamadas antiguas que no la pasan) devuelve 1.00:
    no se aplica tope. El resultado se acota a [0, 1].
    """
    if distancia_km is None:
        return Decimal("1.00")
    try:
        km = float(distancia_km)
    except (TypeError, ValueError):
        return Decimal("1.00")
    if km < 0:
        km = 0.0
    promo = promo or leer_promocion()
    try:
        corto_km = float(promo.get("coef_corto_km", 3.0))
        medio_km = float(promo.get("coef_medio_km", 10.0))
    except (TypeError, ValueError):
        corto_km, medio_km = 3.0, 10.0
    if corto_km <= 0 or medio_km <= corto_km:
        # Tramos incoherentes: no se limita el saldo.
        return Decimal("1.00")

    def _pct(valor: Any, defecto: str) -> Decimal:
        try:
            v = Decimal(str(valor)) if valor is not None else Decimal(defecto)
        except (TypeError, ValueError, ArithmeticError):
            v = Decimal(defecto)
        return max(Decimal("0"), min(Decimal("1"), v))

    if km <= corto_km:
        return _pct(promo.get("promo_tope_corto"), "0.50")
    if km <= medio_km:
        return _pct(promo.get("promo_tope_medio"), "0.80")
    return _pct(promo.get("promo_tope_largo"), "1.00")


def expirar_saldo_si_vencido(doc: Optional[dict]) -> Decimal:
    """Aplica la expiracion perezosa y deja el saldo guardado en 0.

    Se llama al consultar el perfil. Si ya vencio y todavia habia saldo, se
    actualiza el documento para que el panel y las apps no sigan mostrando una
    bolsa muerta. Devuelve el saldo vigente ya resuelto.
    """
    if not doc:
        return Decimal("0.00")
    # Si aun no vencio (aunque este SUSPENDIDA), no se limpia lo guardado:
    # la suspension congela el saldo para reanudarlo despues.
    if campana_no_expirada(doc):
        try:
            guardado = Decimal(str(doc.get("saldo_promocional") or 0))
        except (TypeError, ValueError, ArithmeticError):
            guardado = Decimal("0")
        return _dinero(max(Decimal("0"), guardado))
    # Vencio (o ya estaba en 0). Si habia saldo guardado, limpiarlo.
    try:
        guardado = Decimal(str(doc.get("saldo_promocional") or 0))
    except (TypeError, ValueError, ArithmeticError):
        guardado = Decimal("0")
    if guardado > 0 and doc.get("_id") is not None:
        try:
            _clientes.update_one(
                {"_id": doc["_id"]}, {"$set": {"saldo_promocional": 0.0}})
            doc["saldo_promocional"] = 0.0
            logger.info("Campana: saldo promocional vencido del cliente %s "
                        "pasado a 0", doc["_id"])
        except Exception:
            logger.exception("Campana: no se pudo expirar el saldo de %s",
                             doc.get("_id"))
    return Decimal("0.00")


def _campos_campana(campana: dict) -> dict:
    """Campos que recibe un cliente al entrar en una campana."""
    return {
        "saldo_promocional": float(_dinero(campana.get("monto_cliente"))),
        "fecha_expiracion_promocional": a_utc_naive(
            campana.get("fecha_expiracion")),
        "monto_bono_chofer_campana": float(
            _dinero(campana.get("monto_bono_chofer"))),
        "titulo_promo": (
            (campana.get("titulo_promo") or "").strip()
            or TITULO_PROMO_POR_DEFECTO),
        "campana_suspendida": False,
    }


def campos_campana_vigente(ahora: Optional[datetime] = None
                           ) -> Optional[dict]:
    """Campos de la campana activa para un cliente NUEVO, o None.

    Antes la campana masiva solo hacia `update_many` sobre los clientes que ya
    existian: quien se registraba despues no recibia saldo, bono ni titulo.
    Con esto el alta incluye la campana vigente desde el primer documento.
    """
    ahora = ahora or _ahora_utc()
    try:
        campana = _campanas.find_one({"_id": CAMPANA_ID})
    except Exception:
        logger.exception("Campana: no se pudo leer la campana vigente")
        return None
    if not campana:
        return None
    if campana.get("suspendida"):
        return None
    expira = a_utc_naive(campana.get("fecha_expiracion"))
    if not expira or ahora > expira:
        return None
    return _campos_campana(campana)


def aplicar_campana_a_cliente(doc: Optional[dict],
                              ahora: Optional[datetime] = None
                              ) -> Optional[dict]:
    """Cubre con la campana activa a un cliente que aun no la tenga.

    Se llama al abrir el perfil para cerrar la carrera entre un lanzamiento
    y un registro simultaneo. No se reaplica si el cliente ya tiene la campana
    vigente: eso le rellenaria el saldo que ya haya gastado.
    """
    if not doc or doc.get("_id") is None:
        return doc
    if campana_vigente(doc, ahora):
        return doc
    campos = campos_campana_vigente(ahora)
    if not campos:
        return doc
    expira_campana = campos.get("fecha_expiracion_promocional")
    expira_cliente = a_utc_naive(doc.get("fecha_expiracion_promocional"))
    if (expira_cliente and expira_campana
            and abs((expira_cliente - expira_campana).total_seconds()) < 1):
        return doc
    try:
        _clientes.update_one(
            {"_id": doc["_id"]}, {"$set": campos})
    except Exception:
        logger.exception(
            "Campana: no se pudo aplicar al cliente %s", doc.get("_id"))
        return doc
    doc.update(campos)
    logger.info("Campana: aplicada al cliente %s", doc["_id"])
    return doc


def info_promocional(doc: Optional[dict]) -> dict:
    """Campos de campana listos para una respuesta JSON.

    Aplica la expiracion perezosa antes de devolver nada.
    """
    if not doc:
        return {
            "saldo_promocional": 0.0,
            "fecha_expiracion_promocional": None,
            "campana_promocional_activa": False,
            "monto_bono_chofer_campana": 0.0,
            "titulo_promo": None,
        }
    expirar_saldo_si_vencido(doc)
    expira = a_utc_naive(doc.get("fecha_expiracion_promocional"))
    vigente = campana_vigente(doc)
    saldo = saldo_promocional_vigente(doc) if vigente else Decimal("0.00")
    bono = bono_promocional(doc) if vigente else Decimal("0.00")
    titulo = ((doc.get("titulo_promo") or "").strip()
              or TITULO_PROMO_POR_DEFECTO)
    return {
        "saldo_promocional": float(saldo),
        "fecha_expiracion_promocional": (
            expira.isoformat() + "Z" if expira else None),
        "campana_promocional_activa": vigente,
        "monto_bono_chofer_campana": float(bono),
        # Solo se expone con la campana vigente: sin saldo activo no hay
        # mensaje que mostrar en la app.
        "titulo_promo": titulo if vigente else None,
    }


# --------------------------------------------------------------------------
# Endpoints del panel
# --------------------------------------------------------------------------

class LanzarPromoIn(BaseModel):
    """Datos del formulario "Lanzar Promocion Masiva"."""

    monto_cliente: float = Field(
        gt=0, description="Saldo promocional que recibe cada cliente, en CUP")
    monto_bono_chofer: float = Field(
        ge=0, description="Bono extra que recibe el chofer por viaje, en CUP")
    horas_expiracion: float = Field(
        gt=0, description="Horas que dura la campana desde que se lanza")
    titulo_promo: str = Field(
        default=TITULO_PROMO_POR_DEFECTO, max_length=200,
        description="Titulo/mensaje que muestra la app del cliente")


@router.post("/lanzar")
async def lanzar_promocion(datos: LanzarPromoIn,
                           admin: dict = Depends(require_admin)):
    """Asigna el saldo promocional a TODOS los clientes.

    No filtra por estado: la campana es masiva, tal como se aprobo. Si ya
    habia una campana anterior, el saldo y la fecha se reemplazan.
    """
    monto = _dinero(datos.monto_cliente)
    bono = _dinero(datos.monto_bono_chofer)
    titulo = (datos.titulo_promo or "").strip() or TITULO_PROMO_POR_DEFECTO
    ahora = _ahora_utc()
    expira = ahora + timedelta(hours=float(datos.horas_expiracion))

    try:
        resultado = _clientes.update_many(
            {},
            {"$set": {
                "saldo_promocional": float(monto),
                "fecha_expiracion_promocional": expira,
                "monto_bono_chofer_campana": float(bono),
                "titulo_promo": titulo,
                "campana_suspendida": False,
            }},
        )
    except Exception as exc:
        logger.exception("Campana: no se pudo lanzar la promocion masiva")
        raise HTTPException(
            status_code=500,
            detail="No se pudo lanzar la campana: %s" % exc)

    documento = {
        "_id": CAMPANA_ID,
        "nombre": "Sabado de RapiTaxi",
        "monto_cliente": float(monto),
        "monto_bono_chofer": float(bono),
        "horas_expiracion": float(datos.horas_expiracion),
        "titulo_promo": titulo,
        "lanzada_at": ahora,
        "fecha_expiracion": expira,
        "lanzada_por": admin.get("email"),
        "clientes_afectados": int(resultado.matched_count or 0),
        "suspendida": False,
    }
    try:
        _campanas.update_one(
            {"_id": CAMPANA_ID}, {"$set": documento}, upsert=True)
    except Exception:
        # El saldo de los clientes ya quedo aplicado: no se rompe la campana
        # por no poder guardar el resumen del panel.
        logger.exception("Campana: no se pudo guardar el resumen de la campana")

    logger.info(
        "Campana lanzada por %s: %.2f CUP por cliente, bono %.2f CUP, "
        "vence %s, %s clientes",
        admin.get("email"), float(monto), float(bono), expira,
        resultado.matched_count)

    return {
        "ok": True,
        "mensaje": "Promocion masiva lanzada",
        "clientes_afectados": int(resultado.matched_count or 0),
        "monto_cliente": float(monto),
        "monto_bono_chofer": float(bono),
        "titulo_promo": titulo,
        "fecha_expiracion": expira.isoformat() + "Z",
        "campana_promocional_activa": True,
    }


@router.get("/estado")
async def estado_promocion(admin: dict = Depends(require_admin)):
    """Estado de la campana para la pestana "Gestion de Promociones"."""
    ahora = _ahora_utc()
    documento = None
    try:
        documento = _campanas.find_one({"_id": CAMPANA_ID})
    except Exception:
        logger.exception("Campana: no se pudo leer el resumen de la campana")

    # Cobertura maxima del saldo promocional por tramo de distancia. Vive en
    # la fila de configuracion (PostgreSQL) porque el cierre de viaje la lee
    # de ahi; aqui solo se expone para editarla desde esta pestana.
    try:
        promo_cfg = leer_promocion()
    except Exception:
        logger.exception("Campana: no se pudo leer la cobertura del saldo")
        promo_cfg = {}

    expira = a_utc_naive((documento or {}).get("fecha_expiracion"))
    suspendida = bool((documento or {}).get("suspendida"))
    activa = bool(expira and ahora <= expira and not suspendida)

    afectados = 0
    con_saldo = 0
    saldo_total = Decimal("0.00")
    try:
        for doc in _clientes.find({}, {
            "saldo_promocional": 1,
            "fecha_expiracion_promocional": 1,
            "monto_bono_chofer_campana": 1,
            "campana_suspendida": 1,
        }):
            # Se cuentan tambien mientras esta suspendida (el saldo sigue
            # guardado, solo congelado); `campana_promocional_activa` ya
            # refleja la suspension.
            if campana_no_expirada(doc, ahora):
                afectados += 1
                saldo = expirar_saldo_si_vencido(doc)
                if saldo > 0:
                    con_saldo += 1
                    saldo_total += saldo
    except Exception:
        logger.exception("Campana: no se pudo contar el saldo de los clientes")

    if activa and not documento:
        # Sin resumen guardado (base antigua): reconstruir lo esencial.
        documento = {
            "monto_cliente": float(saldo_total / afectados) if afectados else 0,
            "fecha_expiracion": expira,
        }

    if suspendida:
        mensaje = "Promocion masiva SUSPENDIDA"
    elif activa:
        mensaje = "Promocion masiva vigente"
    elif expira:
        mensaje = "La promocion masiva ya expiro"
    else:
        mensaje = "No hay promocion masiva lanzada"

    return {
        "campana_promocional_activa": activa,
        "suspendida": suspendida,
        "mensaje": mensaje,
        "clientes_afectados": afectados,
        "clientes_con_saldo": con_saldo,
        "saldo_promocional_total": float(_dinero(saldo_total)),
        "monto_cliente": float((documento or {}).get("monto_cliente") or 0),
        "monto_bono_chofer": float(
            (documento or {}).get("monto_bono_chofer") or 0),
        "horas_expiracion": float(
            (documento or {}).get("horas_expiracion") or 0),
        "titulo_promo": (
            ((documento or {}).get("titulo_promo") or "").strip()
            or TITULO_PROMO_POR_DEFECTO),
        "lanzada_at": (
            a_utc_naive((documento or {}).get("lanzada_at")).isoformat()
            if (documento or {}).get("lanzada_at") else None),
        "fecha_expiracion": (expira.isoformat() + "Z") if expira else None,
        "lanzada_por": (documento or {}).get("lanzada_por"),
        "editada_at": (
            a_utc_naive((documento or {}).get("editada_at")).isoformat()
            if (documento or {}).get("editada_at") else None),
        "editada_por": (documento or {}).get("editada_por"),
        # Porcentajes del precio que el saldo promocional puede cubrir como
        # maximo en cada tramo (0..1) y los km que separan los tramos.
        "promo_tope_corto": _numero_config(
            promo_cfg.get("promo_tope_corto"), 0.50),
        "promo_tope_medio": _numero_config(
            promo_cfg.get("promo_tope_medio"), 0.80),
        "promo_tope_largo": _numero_config(
            promo_cfg.get("promo_tope_largo"), 1.00),
        "coef_corto_km": _numero_config(promo_cfg.get("coef_corto_km"), 3.0),
        "coef_medio_km": _numero_config(promo_cfg.get("coef_medio_km"), 10.0),
    }


# --------------------------------------------------------------------------
# Cobertura del saldo promocional segun la distancia del viaje
# --------------------------------------------------------------------------

class TopesSaldoPromoIn(BaseModel):
    """Porcentaje maximo del precio que cubre el saldo de la campana masiva.

    Fraccion 0..1 (0.50 = 50 %). Los campos que no lleguen (None) no se
    modifican.
    """
    promo_tope_corto: Optional[float] = Field(
        default=None, ge=0, le=1,
        description="Carreras cortas (<= coef_corto_km): fraccion maxima "
                    "del precio que puede cubrir el saldo promocional.")
    promo_tope_medio: Optional[float] = Field(
        default=None, ge=0, le=1,
        description="Carreras medias (<= coef_medio_km): fraccion maxima "
                    "del precio que puede cubrir el saldo promocional.")
    promo_tope_largo: Optional[float] = Field(
        default=None, ge=0, le=1,
        description="Carreras largas (> coef_medio_km): fraccion maxima "
                    "del precio que puede cubrir el saldo promocional.")


@router.put("/topes")
async def guardar_topes_promocion(datos: TopesSaldoPromoIn,
                                  admin: dict = Depends(require_admin)):
    """Edita los porcentajes de cobertura del saldo promocional en la campana.

    Se guardan en la fila de configuracion de promociones (la misma que leen
    las tarifas) para que el cierre de cada viaje los aplique sin reiniciar.
    No toca comisiones, tarifas ni la campana vigente.
    """
    try:
        guardar_topes_saldo_promocional(
            promo_tope_corto=datos.promo_tope_corto,
            promo_tope_medio=datos.promo_tope_medio,
            promo_tope_largo=datos.promo_tope_largo,
            actualizado_por=admin.get("email"))
    except HTTPException:
        raise
    except Exception:
        logger.exception("Campana: no se pudieron guardar los topes del saldo")
        raise HTTPException(
            status_code=500,
            detail="No se pudo guardar la cobertura del saldo promocional.")
    logger.info(
        "Campana: cobertura del saldo editada por %s -> corto=%s medio=%s "
        "largo=%s", admin.get("email"), datos.promo_tope_corto,
        datos.promo_tope_medio, datos.promo_tope_largo)
    return await estado_promocion(admin)


# --------------------------------------------------------------------------
# Edicion de la campana vigente: montos, caducidad y suspension
# --------------------------------------------------------------------------

class EditarPromoIn(BaseModel):
    """Cambios parciales sobre la campana masiva vigente.

    Todos los campos son opcionales: lo que no llegue no se toca.
    """
    monto_cliente: Optional[float] = Field(
        default=None, gt=0,
        description="Saldo promocional por cliente (CUP). Se ajusta a todos "
                    "los clientes por la diferencia: lo ya gastado se respeta.")
    monto_bono_chofer: Optional[float] = Field(
        default=None, ge=0,
        description="Bono extra por viaje al chofer (CUP).")
    titulo_promo: Optional[str] = Field(
        default=None, max_length=200,
        description="Titulo/mensaje que muestra la app del cliente.")
    horas_extension: Optional[float] = Field(
        default=None, gt=0,
        description="Horas a sumar a la caducidad actual (si ya vencio, "
                    "cuenta desde ahora).")
    nueva_expiracion: Optional[str] = Field(
        default=None,
        description="Fecha/hora ISO 8601 nueva de caducidad. Tiene prioridad "
                    "sobre horas_extension.")
    suspendida: Optional[bool] = Field(
        default=None,
        description="true = suspender la campana (el saldo se conserva, no "
                    "se gasta y el bono no se paga); false = reanudar.")


def _ahora_naive() -> datetime:
    return _ahora_utc()


@router.put("/editar")
async def editar_promocion(datos: EditarPromoIn,
                           admin: dict = Depends(require_admin)):
    """Edita la campana masiva vigente sin relanzarla.

    - monto_cliente: ajusta la bolsa de todos los clientes por la DIFERENCIA
      respecto al monto anterior (lo gastado se respeta; nunca baja de 0).
    - monto_bono_chofer / titulo_promo: se reemplazan en todos los clientes.
    - horas_extension / nueva_expiracion: alarga (o fija) la caducidad.
    - suspendida: congela o reanuda la campana (el saldo guardado se
      conserva; mientras esta suspendida no se gasta ni paga bono).
    """
    try:
        documento = _campanas.find_one({"_id": CAMPANA_ID})
    except Exception:
        logger.exception("Campana: no se pudo leer la campana para editarla")
        raise HTTPException(status_code=500,
                            detail="No se pudo leer la promo vigente")
    if not documento:
        raise HTTPException(
            status_code=404,
            detail="No hay promocion masiva lanzada para editar.")

    ahora = _ahora_naive()
    set_cliente: dict = {}
    set_campana: dict = {}
    unset_cliente: dict = {}

    if datos.monto_cliente is not None:
        nuevo = _dinero(datos.monto_cliente)
        viejo = _dinero(documento.get("monto_cliente") or 0)
        delta = nuevo - viejo
        if delta != 0:
            # Ajuste por diferencia: quien no ha gastado queda con `nuevo` y
            # quien ya gasto conserva su gasto. Nunca por debajo de 0.
            try:
                _clientes.update_many(
                    {},
                    [{"$set": {"saldo_promocional": {
                        "$max": [0.0, {"$add": [
                            {"$ifNull": ["$saldo_promocional", 0]},
                            float(delta),
                        ]}],
                    }}}],
                )
            except Exception as exc:
                logger.exception("Campana: no se pudo ajustar el saldo")
                raise HTTPException(
                    status_code=500,
                    detail="No se pudo ajustar el saldo de los clientes: %s"
                           % exc)
        set_campana["monto_cliente"] = float(nuevo)

    if datos.monto_bono_chofer is not None:
        bono = _dinero(datos.monto_bono_chofer)
        set_cliente["monto_bono_chofer_campana"] = float(bono)
        set_campana["monto_bono_chofer"] = float(bono)

    if datos.titulo_promo is not None:
        titulo = (datos.titulo_promo or "").strip() or TITULO_PROMO_POR_DEFECTO
        set_cliente["titulo_promo"] = titulo
        set_campana["titulo_promo"] = titulo

    nueva_expira = None
    if datos.nueva_expiracion:
        nueva_expira = a_utc_naive(datos.nueva_expiracion)
        if nueva_expira is None:
            raise HTTPException(
                status_code=422,
                detail="nueva_expiracion no es una fecha valida (ISO 8601).")
    elif datos.horas_extension is not None:
        actual = a_utc_naive(documento.get("fecha_expiracion"))
        base = actual if (actual and actual > ahora) else ahora
        nueva_expira = base + timedelta(hours=float(datos.horas_extension))
    if nueva_expira is not None:
        if nueva_expira <= ahora:
            raise HTTPException(
                status_code=422,
                detail="La nueva fecha de caducidad debe ser futura.")
        set_cliente["fecha_expiracion_promocional"] = nueva_expira
        set_campana["fecha_expiracion"] = nueva_expira
        lanzada = a_utc_naive(documento.get("lanzada_at")) or ahora
        set_campana["horas_expiracion"] = round(
            max(0.0, (nueva_expira - lanzada).total_seconds() / 3600.0), 2)

    if datos.suspendida is not None:
        if datos.suspendida:
            set_cliente["campana_suspendida"] = True
            set_campana["suspendida"] = True
        else:
            unset_cliente["campana_suspendida"] = ""
            set_campana["suspendida"] = False

    if set_cliente or unset_cliente:
        ops: dict = {}
        if set_cliente:
            ops["$set"] = set_cliente
        if unset_cliente:
            ops["$unset"] = unset_cliente
        try:
            _clientes.update_many({}, ops)
        except Exception as exc:
            logger.exception("Campana: no se pudo editar en los clientes")
            raise HTTPException(
                status_code=500,
                detail="No se pudo actualizar la campana en los clientes: %s"
                       % exc)

    if set_campana:
        set_campana["editada_at"] = ahora
        set_campana["editada_por"] = admin.get("email")
        try:
            _campanas.update_one({"_id": CAMPANA_ID}, {"$set": set_campana})
        except Exception:
            logger.exception("Campana: no se pudo guardar la edicion")

    logger.info("Campana editada por %s: %s",
                admin.get("email"), sorted(set_campana.keys()))
    return await estado_promocion(admin)


async def _fijar_suspension(admin: dict, suspendida: bool) -> dict:
    try:
        documento = _campanas.find_one({"_id": CAMPANA_ID})
    except Exception:
        logger.exception("Campana: no se pudo leer la campana")
        raise HTTPException(status_code=500,
                            detail="No se pudo leer la promo vigente")
    if not documento:
        raise HTTPException(
            status_code=404,
            detail="No hay promocion masiva lanzada.")
    try:
        if suspendida:
            _clientes.update_many({}, {"$set": {"campana_suspendida": True}})
        else:
            _clientes.update_many({}, {"$unset": {"campana_suspendida": ""}})
        _campanas.update_one(
            {"_id": CAMPANA_ID},
            {"$set": {
                "suspendida": suspendida,
                "editada_at": _ahora_naive(),
                "editada_por": admin.get("email"),
            }},
        )
    except Exception as exc:
        logger.exception("Campana: no se pudo cambiar la suspension")
        raise HTTPException(
            status_code=500,
            detail="No se pudo cambiar la suspension: %s" % exc)
    logger.info("Campana %s por %s",
                "suspendida" if suspendida else "reanudada",
                admin.get("email"))
    return await estado_promocion(admin)


@router.post("/suspender")
async def suspender_promocion(admin: dict = Depends(require_admin)):
    """Suspende la campana: el saldo se conserva pero no se gasta."""
    return await _fijar_suspension(admin, True)


@router.post("/reanudar")
async def reanudar_promocion(admin: dict = Depends(require_admin)):
    """Reanuda una campana suspendida (si aun no vencio)."""
    return await _fijar_suspension(admin, False)


@router.post("/cancelar")
async def cancelar_promocion(admin: dict = Depends(require_admin)):
    """Cancela la campana masiva vigente o suspendida y borra su saldo.

    Deja a todos los clientes sin saldo promocional de campana y elimina el
    documento de la campana. Los viajes ya cerrados conservan su historial.
    """
    try:
        _clientes.update_many(
            {},
            {"$set": {"saldo_promocional": 0.0},
             "$unset": {
                 "fecha_expiracion_promocional": "",
                 "monto_bono_chofer_campana": "",
                 "titulo_promo": "",
                 "campana_suspendida": "",
             }},
        )
        eliminada = _campanas.delete_one({"_id": CAMPANA_ID})
    except Exception as exc:
        logger.exception("Campana: no se pudo cancelar la promocion masiva")
        raise HTTPException(
            status_code=500,
            detail="No se pudo cancelar la promocion: %s" % exc)
    logger.info(
        "Campana cancelada por %s: documento eliminado=%s",
        admin.get("email"), getattr(eliminada, "deleted_count", 0))
    estado = await estado_promocion(admin)
    estado["message"] = "Promocion masiva cancelada y saldo borrado"
    return estado
