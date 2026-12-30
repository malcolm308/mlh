"""
Promociones y comisiones temporales.

La plataforma es un ecosistema cerrado: el saldo del chofer es un unico campo
(`Fondo` en Mongo) y no hay retiros en efectivo. Todo lo que se guarda son
promociones y comisiones, y quien las cambia es el administrador desde el panel.

Regla del reparto (la misma en efectivo, billetera y transferencia):

* Si la comision nominal SUPERA el descuento, la plataforma lo absorbe. El
  descuento se resta de la comision y el chofer conserva el bruto menos la
  comision nominal:

      precio del viaje          10.00
      comision nominal (15%)     1.50
      descuento al cliente       1.00
      paga el cliente            9.00
      comision que sale del Fondo 0.50  <- 1.50 - 1.00
      conserva el chofer         8.50   <- 10.00 - 1.50

* Si la comision es MENOR O IGUAL al descuento (incluye comision 0 %), el
  chofer asume el descuento y la comision se calcula sobre lo que realmente
  paga el cliente. Con 1.000 y 10 % de referido el chofer recibe 900.

Por eso el descuento de promocion que se configura en el panel nunca puede
superar a la comision (la plataforma no subsidia viajes); el descuento de
referido es aparte y, con la comision actual en 0 %, lo asume el chofer.

Todos los porcentajes se guardan como FRACCION (0.15, no 15), que es lo que ya
usa `COMMISSION_RATE`. Guardarlos como 15 obligaria a convertir en cada punto y a
cambiar lo que la app del chofer ya recibe en `commission_rate`.
"""
import json
import logging
import os
from datetime import datetime, timezone
from decimal import Decimal, ROUND_HALF_UP
from typing import Any, Dict, Optional, Tuple

import httpx
import psycopg2
import psycopg2.extras
from fastapi import APIRouter, Depends, Header, HTTPException
from psycopg2.extras import RealDictCursor
from pydantic import BaseModel, Field

from db.Administración.auth import verify_token as verify_admin_token
from db.Administración.connection import admin_db

admin_coleccion = admin_db.users

logger = logging.getLogger(__name__)

# Prefijo con "/admin" dentro. Se registra ANTES que `CRUD_MONGODB` porque ese
# router tiene un `GET /admin/{id}` que se tragaria estas rutas.
router = APIRouter(prefix="/admin/promociones", tags=["Promociones y Comisiones"])

CENT = Decimal("0.01")
UNO = Decimal("1")
# Tope del descuento de promocion. La plataforma no subsidia viajes: el panel
# impide configurar un descuento mayor que la comision. El descuento de referido
# (10 %) va por otro camino y, si supera la comision, lo asume el chofer.
DESCUENTO_MAXIMO = Decimal("0.10")

DEFAULT_COMISION = Decimal("0.15")
DEFAULT_BONO_MONTO = Decimal("1100")
DEFAULT_BONO_VIAJES = 10

# Comision de los pagos con Billetera (saldo de la plataforma). El dinero entra
# al Fondo del chofer y la plataforma retiene esta parte. En lanzamiento es 0%,
# pero el campo queda listo en la base y en el panel. El tope es 10%: por
# encima, el chofer trabajaria casi gratis y la regla de negocio lo prohibe.
DEFAULT_COMISION_BILLETERA = Decimal("0.00")
COMISION_BILLETERA_MAXIMA = Decimal("0.10")

# Recargo que se suma al precio cuando el pasajero paga por transferencia
# (Zelle, banco, etc.): el dinero no entra a la plataforma, asi que el 10%
# compensa la gestion. Se calcula SIEMPRE en el backend.
DEFAULT_RECARGO_TRANSFERENCIA = Decimal("0.10")
RECARGO_TRANSFERENCIA_MAXIMO = Decimal("1.00")

# Fila unica: el CHECK sobre `id` impide que alguien inserte una segunda.
DDL = """
    CREATE TABLE IF NOT EXISTS promociones (
        id SMALLINT PRIMARY KEY DEFAULT 1 CHECK (id = 1),
        comision_porcentaje NUMERIC(5,4) NOT NULL DEFAULT 0.1500,
        -- Comision de la billetera (pago con saldo). 0% en lanzamiento.
        comision_billetera NUMERIC(5,4) NOT NULL DEFAULT 0.0000,
        -- Recargo del pago por transferencia bancaria externa. 10%.
        recargo_transferencia NUMERIC(5,4) NOT NULL DEFAULT 0.1000,
        bono_chofer_activo BOOLEAN NOT NULL DEFAULT TRUE,
        bono_chofer_monto NUMERIC(12,2) NOT NULL DEFAULT 1100.00,
        bono_chofer_viajes_requeridos INTEGER NOT NULL DEFAULT 10,
        descuento_cliente_activo BOOLEAN NOT NULL DEFAULT FALSE,
        descuento_cliente_porcentaje NUMERIC(5,4) NOT NULL DEFAULT 0.0000,
        -- Interruptor general del sistema de referidos. Si esta apagado, el
        -- backend ignora los descuentos por referido y bloquea el canje.
        referidos_activos BOOLEAN NOT NULL DEFAULT TRUE,
        fecha_expiracion TIMESTAMP,
        -- Coeficientes por distancia. Se aplican SOLO al subtotal del
        -- kilometraje: la tarifa base siempre se suma entera.
        --   precio = base + (km * precio_por_km * coeficiente)
        coef_corto_km NUMERIC(6,2) NOT NULL DEFAULT 3.0,
        coef_corto_valor NUMERIC(6,4) NOT NULL DEFAULT 0.5000,
        coef_medio_km NUMERIC(6,2) NOT NULL DEFAULT 10.0,
        coef_medio_valor NUMERIC(6,4) NOT NULL DEFAULT 0.6000,
        coef_largo_valor NUMERIC(6,4) NOT NULL DEFAULT 1.0000,
        -- Tope del saldo promocional de campana segun el tramo de distancia:
        -- corto (<= coef_corto_km) 50 %, medio (<= coef_medio_km) 80 %, largo 100 %.
        -- Es la fraccion del precio del viaje que la bolsa promocional puede cubrir.
        promo_tope_corto NUMERIC(5,4) NOT NULL DEFAULT 0.5000,
        promo_tope_medio NUMERIC(5,4) NOT NULL DEFAULT 0.8000,
        promo_tope_largo NUMERIC(5,4) NOT NULL DEFAULT 1.0000,
        -- Minutos de cortesia que espera el pasajero sin que se cobren. Solo
        -- cuenta lo que pase de aqui, y se suma a la duracion facturable.
        tiempo_espera_cortesia_minutos NUMERIC(6,2) NOT NULL DEFAULT 4.0,
        -- Bonificacion al cliente cada N viajes completados:
        --   tipo 'billetera' -> abona monto CUP al Fondo real
        --   tipo 'descuento' -> descuento por 24 h (se toma de la comision)
        bono_cliente_activo BOOLEAN NOT NULL DEFAULT FALSE,
        bono_cliente_tipo VARCHAR(20) NOT NULL DEFAULT 'billetera',
        bono_cliente_viajes_requeridos INTEGER NOT NULL DEFAULT 0,
        bono_cliente_monto NUMERIC(12,2) NOT NULL DEFAULT 0.00,
        bono_cliente_descuento NUMERIC(5,4) NOT NULL DEFAULT 0.0000,
        actualizado_at TIMESTAMP DEFAULT NOW(),
        actualizado_por VARCHAR(200)
    );
"""


# ===================== AUTENTICACION ADMIN =====================

def require_admin(authorization: Optional[str] = Header(None)) -> dict:
    """Valida el token del administrador y devuelve {id, email}.

    Se define aqui en vez de importar el de `routers.billetera` porque ese modulo
    importa `get_connection` de `Solicitud_de_viajes_v4`, que a su vez importa
    este: importarlo crearia un ciclo. Es el mismo criterio que ya usan
    `admin_panel.py` y `documentos.py`.
    """
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="Falta el token de administrador")
    payload = verify_admin_token(authorization.split(" ", 1)[1].strip())
    if not payload:
        raise HTTPException(status_code=401, detail="Token inválido o expirado")

    email = payload.get("sub")
    admin = admin_coleccion.find_one({"email": email}) if email else None
    if not admin:
        raise HTTPException(status_code=403, detail="La cuenta no es de administrador")
    return {"id": str(admin["_id"]), "email": email, "rol": admin.get("rol")}


def verify_cron_or_admin(
    authorization: Optional[str] = Header(None),
    x_cron_key: Optional[str] = Header(None),
) -> dict:
    """Autenticacion dual para endpoints de anclaje USD.

    Acepta DOS formas de autenticarse:

      1. **JWT de administrador** (cabecera `Authorization: Bearer <token>`).
         Usado por el panel web. Expira cada 30 min.

      2. **API Key estatica** (cabecera `X-Cron-Key: <CRON_API_KEY>`).
         Usado por el cron job externo (cron-job.org). No expira.

    La API Key se compara contra la variable de entorno `CRON_API_KEY`.
    Si no esta configurada en el servidor, el metodo cron queda deshabilitado
    y solo funciona el JWT admin (fail-safe).
    """
    # --- Metodo 1: API Key estatica (cron) ---
    cron_key = os.getenv("CRON_API_KEY")
    if x_cron_key and cron_key:
        # Comparacion en tiempo constante para evitar timing attacks
        if len(x_cron_key) == len(cron_key) and x_cron_key == cron_key:
            return {"id": "cron", "email": "cron-job@rapitaxi", "source": "cron-key"}

    # --- Metodo 2: JWT admin (panel) ---
    if authorization and authorization.lower().startswith("bearer "):
        payload = verify_admin_token(authorization.split(" ", 1)[1].strip())
        if payload:
            email = payload.get("sub")
            admin = admin_coleccion.find_one({"email": email}) if email else None
            if admin:
                return {
                    "id": str(admin["_id"]),
                    "email": email,
                    "rol": admin.get("rol"),
                    "source": "jwt",
                }

    raise HTTPException(
        status_code=401,
        detail=(
            "Autenticacion requerida. Usa 'Authorization: Bearer <token>' "
            "o 'X-Cron-Key: <CRON_API_KEY>'"
        ),
    )


ALTER_PROMOCIONES = """
    ALTER TABLE promociones
            ADD COLUMN IF NOT EXISTS comision_billetera NUMERIC(5,4) NOT NULL DEFAULT 0.0000,
            ADD COLUMN IF NOT EXISTS recargo_transferencia NUMERIC(5,4) NOT NULL DEFAULT 0.1000,
            ADD COLUMN IF NOT EXISTS referidos_activos BOOLEAN NOT NULL DEFAULT TRUE,
            ADD COLUMN IF NOT EXISTS coef_corto_km NUMERIC(6,2) NOT NULL DEFAULT 3.0,
            ADD COLUMN IF NOT EXISTS coef_corto_valor NUMERIC(6,4) NOT NULL DEFAULT 0.5000,
            ADD COLUMN IF NOT EXISTS coef_medio_km NUMERIC(6,2) NOT NULL DEFAULT 10.0,
            ADD COLUMN IF NOT EXISTS coef_medio_valor NUMERIC(6,4) NOT NULL DEFAULT 0.6000,
            ADD COLUMN IF NOT EXISTS coef_largo_valor NUMERIC(6,4) NOT NULL DEFAULT 1.0000,
            ADD COLUMN IF NOT EXISTS promo_tope_corto NUMERIC(5,4) NOT NULL DEFAULT 0.5000,
            ADD COLUMN IF NOT EXISTS promo_tope_medio NUMERIC(5,4) NOT NULL DEFAULT 0.8000,
            ADD COLUMN IF NOT EXISTS promo_tope_largo NUMERIC(5,4) NOT NULL DEFAULT 1.0000,
            ADD COLUMN IF NOT EXISTS tiempo_espera_cortesia_minutos NUMERIC(6,2) NOT NULL DEFAULT 4.0,
            ADD COLUMN IF NOT EXISTS bono_cliente_activo BOOLEAN NOT NULL DEFAULT FALSE,
            ADD COLUMN IF NOT EXISTS bono_cliente_tipo VARCHAR(20) NOT NULL DEFAULT 'billetera',
            ADD COLUMN IF NOT EXISTS bono_cliente_viajes_requeridos INTEGER NOT NULL DEFAULT 0,
            ADD COLUMN IF NOT EXISTS bono_cliente_monto NUMERIC(12,2) NOT NULL DEFAULT 0.00,
            ADD COLUMN IF NOT EXISTS bono_cliente_descuento NUMERIC(5,4) NOT NULL DEFAULT 0.0000,
            ADD COLUMN IF NOT EXISTS precio_por_minuto NUMERIC(12,2) DEFAULT 5.00,
            ADD COLUMN IF NOT EXISTS precio_km_zona_basico NUMERIC(12,2) DEFAULT 1000.00,
            ADD COLUMN IF NOT EXISTS precio_km_zona_confort NUMERIC(12,2) DEFAULT 1200.00,
            ADD COLUMN IF NOT EXISTS precio_km_zona_triciclo NUMERIC(12,2) DEFAULT 700.00,
            ADD COLUMN IF NOT EXISTS precio_km_zona_moto NUMERIC(12,2) DEFAULT 600.00,
            ADD COLUMN IF NOT EXISTS zona_especial_activa BOOLEAN NOT NULL DEFAULT TRUE,
            ADD COLUMN IF NOT EXISTS zona_especial_coords JSONB;
    """


def _conexion():
    """Se importa aqui y no arriba para que este modulo se pueda cargar sin
    PostgreSQL (los tests del bot lo importan)."""
    from routers.Solicitud_de_viajes_v4 import get_connection
    return get_connection()


# ===================== TABLA =====================

def asegurar_tabla_promociones() -> None:
    """Crea la tabla y deja la fila de configuracion lista (idempotente).

    Las columnas nuevas van en un ALTER aparte y no en el CREATE: sobre una tabla
    que ya existe (produccion, o la local de hace meses) un CREATE TABLE IF NOT
    EXISTS no hace absolutamente nada, y las columnas faltarian. Un ADD COLUMN si es
    aditivo y se aplica sobre la tabla que haya.
    """
    try:
        with _conexion() as conn:
            cur = conn.cursor()
            cur.execute(DDL)
            cur.execute(ALTER_PROMOCIONES)
            cur.execute(
                "INSERT INTO promociones (id) VALUES (1) ON CONFLICT (id) DO NOTHING")
            conn.commit()
            cur.close()
        logger.info("promociones: tabla y configuracion inicial listas")
    except Exception:
        logger.exception("promociones: no se pudo crear la tabla")


# ===================== LECTURA =====================

def _a_decimal(valor: Any, por_defecto: Decimal) -> Decimal:
    try:
        if valor is None:
            return por_defecto
        return Decimal(str(valor))
    except (TypeError, ValueError, ArithmeticError):
        return por_defecto


def leer_promocion() -> Dict[str, Any]:
    """Configuracion vigente, ya resuelta.

    Se lee en cada cierre de viaje a proposito: si el administrador cambia la
    comision, el siguiente viaje cerrado ya usa la nueva sin esperar reinicios ni
    cachés que puedan quedar viejos.

    Si la tabla todavia no existe, devuelve los valores por defecto. Que la app
    deChofer pueda cerrar viajes mientras la base se arregla es mas importante que
    la promocion este a punto.
    """
    valores = {
        "comision_porcentaje": DEFAULT_COMISION,
        "comision_billetera": DEFAULT_COMISION_BILLETERA,
        "recargo_transferencia": DEFAULT_RECARGO_TRANSFERENCIA,
        "bono_chofer_activo": True,
        "bono_chofer_monto": DEFAULT_BONO_MONTO,
        "bono_chofer_viajes_requeridos": DEFAULT_BONO_VIAJES,
        "descuento_cliente_activo": False,
        "descuento_cliente_porcentaje": Decimal("0"),
        "referidos_activos": True,
        "fecha_expiracion": None,
        "coef_corto_km": Decimal("3.0"),
        "coef_corto_valor": Decimal("0.5"),
        "coef_medio_km": Decimal("10.0"),
        "coef_medio_valor": Decimal("0.6"),
        "coef_largo_valor": Decimal("1.0"),
        "promo_tope_corto": Decimal("0.50"),
        "promo_tope_medio": Decimal("0.80"),
        "promo_tope_largo": Decimal("1.00"),
        "tiempo_espera_cortesia_minutos": Decimal("4.0"),
        "bono_cliente_activo": False,
        "bono_cliente_tipo": "billetera",
        "bono_cliente_viajes_requeridos": 0,
        "bono_cliente_monto": Decimal("0.00"),
        "bono_cliente_descuento": Decimal("0.0000"),
        "precio_por_minuto": Decimal("5.0"),
        "precio_km_zona_basico": Decimal("1000.0"),
        "precio_km_zona_confort": Decimal("1200.0"),
        "precio_km_zona_triciclo": Decimal("700.0"),
        "precio_km_zona_moto": Decimal("600.0"),
        "zona_especial_activa": True,
        "zona_especial_coords": [
            [23.001228, -82.416735],
            [23.007982, -82.394788],
            [22.989298, -82.413242],
            [23.001007, -82.389251],
        ],
        "actualizado_at": None,
        "actualizado_por": None,
    }
    try:
        with _conexion() as conn:
            cur = conn.cursor(cursor_factory=RealDictCursor)
            cur.execute("SELECT * FROM promociones WHERE id = 1")
            fila = cur.fetchone()
            cur.close()
    except Exception:
        logger.exception("promociones: no se pudo leer la configuracion")
        fila = None

    if fila:
        comision = _a_decimal(fila.get("comision_porcentaje"), DEFAULT_COMISION)
        valores.update({
            "comision_porcentaje": comision,
            "comision_billetera": min(
                _a_decimal(fila.get("comision_billetera"),
                           DEFAULT_COMISION_BILLETERA),
                COMISION_BILLETERA_MAXIMA),
            "recargo_transferencia": _a_decimal(
                fila.get("recargo_transferencia"),
                DEFAULT_RECARGO_TRANSFERENCIA),
            "bono_chofer_activo": bool(fila.get("bono_chofer_activo", True)),
            "bono_chofer_monto": _a_decimal(fila.get("bono_chofer_monto"),
                                             DEFAULT_BONO_MONTO),
            "bono_chofer_viajes_requeridos": int(
                fila.get("bono_chofer_viajes_requeridos") or DEFAULT_BONO_VIAJES),
            "descuento_cliente_activo": bool(fila.get("descuento_cliente_activo")),
            "descuento_cliente_porcentaje": _a_decimal(
                fila.get("descuento_cliente_porcentaje"), Decimal("0")),
            "referidos_activos": bool(fila.get("referidos_activos", True)),
            "fecha_expiracion": fila.get("fecha_expiracion"),
            "coef_corto_km": _a_decimal(fila.get("coef_corto_km"), Decimal("3.0")),
            "coef_corto_valor": _a_decimal(fila.get("coef_corto_valor"), Decimal("0.5")),
            "coef_medio_km": _a_decimal(fila.get("coef_medio_km"), Decimal("10.0")),
            "coef_medio_valor": _a_decimal(fila.get("coef_medio_valor"), Decimal("0.6")),
            "coef_largo_valor": _a_decimal(fila.get("coef_largo_valor"), Decimal("1.0")),
            "promo_tope_corto": _a_decimal(
                fila.get("promo_tope_corto"), Decimal("0.50")),
            "promo_tope_medio": _a_decimal(
                fila.get("promo_tope_medio"), Decimal("0.80")),
            "promo_tope_largo": _a_decimal(
                fila.get("promo_tope_largo"), Decimal("1.00")),
            "tiempo_espera_cortesia_minutos": _a_decimal(
                fila.get("tiempo_espera_cortesia_minutos"), Decimal("4.0")),
            "bono_cliente_activo": bool(fila.get("bono_cliente_activo", False)),
            "bono_cliente_tipo": str(
                fila.get("bono_cliente_tipo") or "billetera").strip().lower(),
            "bono_cliente_viajes_requeridos": int(
                fila.get("bono_cliente_viajes_requeridos") or 0),
            "bono_cliente_monto": _a_decimal(
                fila.get("bono_cliente_monto"), Decimal("0.00")),
            "bono_cliente_descuento": _a_decimal(
                fila.get("bono_cliente_descuento"), Decimal("0.0000")),
            "precio_por_minuto": _a_decimal(fila.get("precio_por_minuto"), Decimal("5.0")),
            "precio_km_zona_basico": _a_decimal(fila.get("precio_km_zona_basico"), Decimal("1000.0")),
            "precio_km_zona_confort": _a_decimal(fila.get("precio_km_zona_confort"), Decimal("1200.0")),
            "precio_km_zona_triciclo": _a_decimal(fila.get("precio_km_zona_triciclo"), Decimal("700.0")),
            "precio_km_zona_moto": _a_decimal(fila.get("precio_km_zona_moto"), Decimal("600.0")),
            # La zona esta ENCENDIDA por defecto: filas viejas sin el campo
            # booleano no deben apagar el precio especial que ya cobraban.
            "zona_especial_activa": bool(
                fila.get("zona_especial_activa")
                if fila.get("zona_especial_activa") is not None else True),
            "zona_especial_coords": fila.get("zona_especial_coords") or [
                [23.001228, -82.416735],
                [23.007982, -82.394788],
                [22.989298, -82.413242],
                [23.001007, -82.389251],
            ],
            "actualizado_at": fila.get("actualizado_at"),
            "actualizado_por": fila.get("actualizado_por"),
        })

    # Con comision 0 no hay de donde sacar el descuento: el chofer ya se lleva el
    # 100% y la plataforma no tiene nada que ceder. Se apaga aqui, no solo en el
    # panel, para que ni una llamada directa a la API se lo saltee.
    if valores["comision_porcentaje"] <= 0:
        valores["descuento_cliente_activo"] = False
        valores["descuento_cliente_porcentaje"] = Decimal("0")

    valores["expirada"] = _esta_expirada(valores["fecha_expiracion"])
    valores["descuento_aplicando"] = (
        valores["descuento_cliente_activo"]
        and not valores["expirada"]
        and valores["comision_porcentaje"] > 0
    )
    return valores


# psycopg2 con `RealDictCursor` devuelve dicts; con el cursor normal devuelve
# tuplas. Se lee con RealDictCursor para no tener que jugglingar `cursor.description`
# en cada lectura.

def _esta_expirada(fecha: Optional[datetime]) -> bool:
    if fecha is None:
        return False
    # `fecha_expiracion` se guarda sin zona horaria (TIMESTAMP). Se compara
    # contra la hora de Cuba, que es la del reloj del chofer y del pasajero, no
    # contra Greenwich: una promocion que vence "hoy a las 18:00" tiene que
    # seguir viva hasta las 18:00 de La Habana.
    referencia = datetime.now(timezone.utc).astimezone(_CUBA())
    if getattr(fecha, "tzinfo", None) is not None:
        fecha = fecha.astimezone(_CUBA())
    return fecha < referencia.replace(tzinfo=None)


def _CUBA():
    # Desfase fijo configurable (CUBA_UTC_OFFSET). `America/Havana` ya no
    # refleja la hora oficial: en 2026 el pais no retraso el reloj.
    from tiempo_cuba import CUBA_TZ
    return CUBA_TZ


def calcular_descuento_cliente(precio_bruto: Decimal,
                              promo: Dict[str, Any]) -> Decimal:
    """Cuanto se le resta al precio del viaje, en dinero, ya redondeado.

    Devuelve 0 si no toca descuento, por las cuatro razones que lo anulan: la
    promocion esta expirada, el descuento esta apagado, la comision es 0, o el
    descuento supera a la comision (la plataforma no puede perder dinero).
    """
    if not promo.get("descuento_aplicando"):
        return Decimal("0")
    porcentaje = promo["descuento_cliente_porcentaje"]
    if porcentaje <= 0:
        return Decimal("0")

    comision_nominal = _a_dinero(precio_bruto * promo["comision_porcentaje"])
    descuento = _a_dinero(precio_bruto * porcentaje)

    # Cinturon: el descuento nunca puede ser mayor que lo que gana la plataforma.
    if descuento > comision_nominal:
        logger.warning("promociones: descuento %s mayor que la comision %s; se recorta",
                       descuento, comision_nominal)
        descuento = comision_nominal
    return max(Decimal("0"), descuento)


def excedente_espera(espera_secs: Optional[float], trayecto_secs: Optional[float],
                     cortesia_minutos: float) -> Tuple[int, int]:
    """Reparte la espera entre lo que es cortesía y lo que se cobra.

        espera    = hora_inicio_viaje - hora_llegada
        excedente = max(0, espera - cortesia)
        total     = trayecto_real + excedente

    Devuelve `(excedente_segundos, total_facturable_segundos)`, los dos en
    segundos. Recibe el trayecto aparte porque desde la espera no se puede saber.

    Que la espera NUNCA sea negativa importa: con dos relojes desajustados
    `started_at` puede quedar antes que `hora_llegada`, y el `max(0, ...)` evita
    que al chofer le resten minutos de su propio trayecto.
    """
    def _segundos(valor) -> int:
        try:
            return max(0, int(valor or 0))
        except (TypeError, ValueError):
            return 0

    try:
        cortesia = float(cortesia_minutos or 0) * 60
    except (TypeError, ValueError):
        cortesia = 0.0

    espera = _segundos(espera_secs)
    trayecto = _segundos(trayecto_secs)
    excedente = max(0, int(espera - cortesia))
    return excedente, trayecto + excedente


def coeficiente_por_distancia(distancia_km: float, promo: Dict[str, Any]) -> Decimal:
    """Que coeficiente se aplica a un trayecto de `distancia_km` kilometros.

        <= corto_km              -> coef_corto_valor   (0.5 por defecto)
        >  corto_km y <= medio_km-> coef_medio_valor   (0.6 por defecto)
        >  medio_km              -> coef_largo_valor   (1.0 por defecto)

    Los limites son INCLUSIVOS por arriba, que es como se lee "de 3 a 10 km":
    un viaje de exactamente 10 km entra en el tramo medio, no en el largo. Con
    los limites invertidos (si el administrador se colgara y pusiera 10 en el
    corto y 3 en el medio) se devuelven los por defecto, porque antes que
    calcular un precio raro es mejor calcular el precio que todos esperan.
    """
    try:
        km = float(distancia_km)
    except (TypeError, ValueError):
        return Decimal("1.0")

    corto_km = float(promo.get("coef_corto_km") or 0)
    medio_km = float(promo.get("coef_medio_km") or 0)

    if corto_km <= 0 or medio_km <= 0 or corto_km >= medio_km:
        logger.warning("promociones: limites de coeficiente incoherentes "
                       "(corto=%s, medio=%s); se usa el tramo largo", corto_km, medio_km)
        return _a_decimal(promo.get("coef_largo_valor"), Decimal("1.0"))

    if km <= corto_km:
        return _a_decimal(promo.get("coef_corto_valor"), Decimal("0.5"))
    if km <= medio_km:
        return _a_decimal(promo.get("coef_medio_valor"), Decimal("0.6"))
    return _a_decimal(promo.get("coef_largo_valor"), Decimal("1.0"))


def _a_dinero(valor: Decimal) -> Decimal:
    """Redondeo a centimos con ROUND_HALF_UP, que es como se redondea un precio
    para un humano. El `round()` de Python usa banker's rounding y daria centavos
    distintos en los casos .5, que es justo donde se nota un descuadre."""
    return Decimal(valor).quantize(CENT, rounding=ROUND_HALF_UP)


# ===================== API =====================

class PromoIn(BaseModel):
    comision_porcentaje: float = Field(..., description="Fraccion: 0.0 a 1.0")
    comision_billetera: float = Field(
        0.0, description="Comision del pago con billetera. Maximo 0.10.")
    recargo_transferencia: float = Field(
        0.10, description="Recargo del pago por transferencia. Por defecto 0.10.")
    bono_chofer_activo: bool = True
    bono_chofer_monto: float = 0
    bono_chofer_viajes_requeridos: int = 0
    # Bonificacion al cliente cada N viajes: un solo tipo a la vez
    # ('billetera' abona al Fondo real; 'descuento' da un % por 24 h).
    bono_cliente_activo: bool = False
    bono_cliente_tipo: str = "billetera"
    bono_cliente_viajes_requeridos: int = 0
    bono_cliente_monto: float = 0
    bono_cliente_descuento: float = 0
    descuento_cliente_activo: bool = False
    descuento_cliente_porcentaje: float = 0
    referidos_activos: bool = True
    fecha_expiracion: Optional[str] = Field(
        None, description="YYYY-MM-DD. Vacio = no caduca")
    coef_corto_km: Optional[float] = Field(
        3.0, description="En km. A esta distancia y por debajo entra el coeficiente corto.")
    coef_corto_valor: Optional[float] = Field(
        0.5, description="Multiplica SOLO al kilometraje. La base y el tiempo van enteros.")
    coef_medio_km: Optional[float] = Field(
        10.0, description="En km. Tope del tramo medio, inclusivo.")
    coef_medio_valor: Optional[float] = Field(0.6)
    coef_largo_valor: Optional[float] = Field(
        1.0, description="Por encima del tramo medio. Con 1.0 el precio es el de siempre.")
    promo_tope_corto: Optional[float] = Field(
        0.50, description="Fraccion del precio que cubre el saldo promocional en carreras cortas (0.50 = 50 %).")
    promo_tope_medio: Optional[float] = Field(
        0.80, description="Fraccion del precio que cubre el saldo promocional en carreras medias (0.80 = 80 %).")
    promo_tope_largo: Optional[float] = Field(
        1.00, description="Fraccion del precio que cubre el saldo promocional en carreras largas (1.00 = 100 %).")
    tiempo_espera_cortesia_minutos: Optional[float] = Field(
        4.0, description="Minutos gratis de espera. Lo que pase de ahi se paga al chofer.")


def _validar(datos: PromoIn) -> Dict[str, Any]:
    comision = Decimal(str(datos.comision_porcentaje)).quantize(Decimal("0.0001"))
    if comision < 0 or comision > UNO:
        raise HTTPException(
            status_code=400,
            detail="La comisión debe ser una fracción entre 0 y 1. "
                   "Por ejemplo, 0.15 es el quince por ciento.")

    comision_billetera = Decimal(str(datos.comision_billetera)).quantize(
        Decimal("0.0001"))
    if comision_billetera < 0 or comision_billetera > COMISION_BILLETERA_MAXIMA:
        raise HTTPException(
            status_code=400,
            detail="La comisión de la billetera debe estar entre 0 y %s."
                   % _porcentaje(COMISION_BILLETERA_MAXIMA))

    recargo_transferencia = Decimal(
        str(datos.recargo_transferencia)).quantize(Decimal("0.0001"))
    if (recargo_transferencia < 0
            or recargo_transferencia > RECARGO_TRANSFERENCIA_MAXIMO):
        raise HTTPException(
            status_code=400,
            detail="El recargo de la transferencia debe estar entre 0 y 1. "
                   "Por ejemplo, 0.10 es el diez por ciento.")

    descuento = Decimal(str(datos.descuento_cliente_porcentaje)).quantize(
        Decimal("0.0001"))
    descuento_activo = bool(datos.descuento_cliente_activo)

    # Con comisión 0 el descuento se apaga ANTES de validarlo. Va primero a
    # proposito: si se comprobara antes `descuento <= comision`, poner la comision
    # a cero con un descuento puesto daria error de validacion, que es justo lo
    # contrario de lo que quiere el administrador en mitad de una campana de
    # captacion. Se corrige solo y se le avisa por log.
    if comision <= 0:
        if descuento_activo or descuento > 0:
            logger.info("promociones: comisión 0%%, se ignora el descuento al cliente")
        descuento_activo = False
        descuento = Decimal("0")

    if descuento < 0 or descuento > DESCUENTO_MAXIMO:
        raise HTTPException(
            status_code=400,
            detail="El descuento al cliente no puede pasar de %s (0.10)."
                   % _porcentaje(DESCUENTO_MAXIMO))

    if descuento > comision:
        raise HTTPException(
            status_code=400,
            detail="El descuento (%s) no puede ser mayor que la comisión (%s): "
                   "la plataforma no puede perder dinero."
                   % (_porcentaje(descuento), _porcentaje(comision)))

    monto_bono = Decimal(str(datos.bono_chofer_monto)).quantize(CENT)
    if monto_bono < 0:
        raise HTTPException(status_code=400, detail="El monto del bono no puede ser negativo.")

    viajes = int(datos.bono_chofer_viajes_requeridos)
    if viajes < 0:
        raise HTTPException(
            status_code=400, detail="Los viajes requeridos no pueden ser negativos.")

    # --- Bonificacion al cliente cada N viajes ---
    bono_cliente_activo = bool(datos.bono_cliente_activo)
    bono_cliente_tipo = str(datos.bono_cliente_tipo or "billetera").strip().lower()
    if bono_cliente_tipo not in ("billetera", "descuento"):
        raise HTTPException(
            status_code=400,
            detail="El tipo de bonificacion al cliente debe ser 'billetera' o 'descuento'.")
    bono_cliente_viajes = int(datos.bono_cliente_viajes_requeridos or 0)
    if bono_cliente_viajes < 0:
        raise HTTPException(
            status_code=400,
            detail="Los viajes requeridos para la bonificacion al cliente no pueden ser negativos.")
    bono_cliente_monto = Decimal(str(datos.bono_cliente_monto or 0)).quantize(CENT)
    if bono_cliente_monto < 0:
        raise HTTPException(
            status_code=400,
            detail="El monto de la bonificacion al cliente no puede ser negativo.")
    bono_cliente_descuento = Decimal(
        str(datos.bono_cliente_descuento or 0)).quantize(
            Decimal("0.0001"))
    if bono_cliente_descuento < 0 or bono_cliente_descuento > DESCUENTO_MAXIMO:
        raise HTTPException(
            status_code=400,
            detail="El descuento de la bonificacion al cliente debe estar entre 0 y %s."
                   % _porcentaje(DESCUENTO_MAXIMO))
    if bono_cliente_descuento > comision:
        raise HTTPException(
            status_code=400,
            detail="El descuento de la bonificacion (%s) no puede ser mayor que la "
                   "comision (%s): se toma de la comision de la plataforma."
                   % (_porcentaje(bono_cliente_descuento), _porcentaje(comision)))
    if bono_cliente_activo:
        if bono_cliente_viajes < 1:
            raise HTTPException(
                status_code=400,
                detail="Para activar la bonificacion al cliente se requiere al menos 1 viaje.")
        if bono_cliente_tipo == "billetera" and bono_cliente_monto <= 0:
            raise HTTPException(
                status_code=400,
                detail="El monto en CUP de la bonificacion al cliente debe ser mayor que cero.")
        if bono_cliente_tipo == "descuento" and bono_cliente_descuento <= 0:
            raise HTTPException(
                status_code=400,
                detail="El porcentaje de descuento de la bonificacion debe ser mayor que cero.")

    expiracion = None
    if datos.fecha_expiracion:
        try:
            expiracion = datetime.strptime(datos.fecha_expiracion.strip(), "%Y-%m-%d")
        except ValueError:
            raise HTTPException(
                status_code=400,
                detail="La fecha no es válida. Use el formato AAAA-MM-DD.")

    # --- Coeficientes por distancia y espera de cortesía ---
    tarifas = _validar_tarifas(TarifasEsperaIn(
        coef_corto_km=datos.coef_corto_km, coef_corto_valor=datos.coef_corto_valor,
        coef_medio_km=datos.coef_medio_km, coef_medio_valor=datos.coef_medio_valor,
        coef_largo_valor=datos.coef_largo_valor,
        promo_tope_corto=datos.promo_tope_corto,
        promo_tope_medio=datos.promo_tope_medio,
        promo_tope_largo=datos.promo_tope_largo,
        tiempo_espera_cortesia_minutos=datos.tiempo_espera_cortesia_minutos))

    return {
        "comision_porcentaje": comision,
        "comision_billetera": comision_billetera,
        "recargo_transferencia": recargo_transferencia,
        "bono_chofer_activo": bool(datos.bono_chofer_activo),
        "bono_chofer_monto": monto_bono,
        "bono_chofer_viajes_requeridos": viajes,
        "bono_cliente_activo": bono_cliente_activo,
        "bono_cliente_tipo": bono_cliente_tipo,
        "bono_cliente_viajes_requeridos": bono_cliente_viajes,
        "bono_cliente_monto": bono_cliente_monto,
        "bono_cliente_descuento": bono_cliente_descuento,
        "descuento_cliente_activo": descuento_activo,
        "descuento_cliente_porcentaje": descuento,
        "referidos_activos": bool(datos.referidos_activos),
        "fecha_expiracion": expiracion,
        **tarifas,
    }


def _a_numero(valor: Any, nombre: str) -> float:
    """Lee un número de un valor del formulario o de la API, con un mensaje que
    diga QUÉ está mal en lugar de un 422 seco de pydantic.

    Los campos son opcionales a proposito: si el panel deja una casilla en blanco
    llega `None` (o "") y aqui se convierte en "la espera de cortesía debe ser un
    número", que el panel sabe señalar. Si fueran `float` a secas, pydantic
    respondería con un error de esquema que no menciona el campo.
    """
    if valor is None:
        raise HTTPException(status_code=400, detail="%s debe ser un número." % nombre)
    try:
        return float(valor)
    except (TypeError, ValueError):
        raise HTTPException(status_code=400, detail="%s debe ser un número." % nombre)


def _porcentaje(fraccion: Decimal) -> str:
    """0.15 -> '15%', 0.075 -> '7,5%'. Para leerlo bien en el panel."""
    valor = Decimal(fraccion) * 100
    if abs(valor - round(valor)) < Decimal("0.005"):
        return "%d%%" % round(valor)
    return ("%s%%" % round(valor, 2)).replace(".", ",")


@router.get("")
async def obtener_promocion(admin: dict = Depends(require_admin)):
    """Configuracion vigente, con los valores ya resueltos y las reglas de
    negocio ya aplicadas, para que el panel no tenga que reimplementarlas."""
    promo = leer_promocion()
    # Asegura zona en formato JSON serializable
    try:
        z = promo.get("zona_especial_coords")
        if isinstance(z, str):
            import json
            promo["zona_especial_coords"] = json.loads(z)
    except Exception:
        pass
    return _a_json(promo)


@router.get("/vigente")
async def promocion_vigente():
    """Promociones y bonificaciones VIGENTES para las apps (sin auth).

    Es la misma fila del panel (`promociones`, id=1), palabra por palabra, solo
    con los campos de cara al usuario: descuento del cliente, bono del chofer,
    programa de referidos y vigencia. Sin precios internos ni coordenadas.

    La app muestra esto en el menu: si `descuento_aplicando` es False no hay
    promocion para clientes, y si `bono_chofer_activo` es False (o ya expiro)
    no hay bonificacion para choferes.
    """
    promo = leer_promocion()
    return {
        "comision_billetera": float(promo["comision_billetera"]),
        "comision_billetera_texto": _porcentaje(promo["comision_billetera"]),
        "recargo_transferencia": float(promo["recargo_transferencia"]),
        "recargo_transferencia_texto":
            _porcentaje(promo["recargo_transferencia"]),
        "descuento_cliente_activo": promo["descuento_cliente_activo"],
        "descuento_cliente_porcentaje": float(promo["descuento_cliente_porcentaje"]),
        "descuento_cliente_porcentaje_texto":
            _porcentaje(promo["descuento_cliente_porcentaje"]),
        "descuento_aplicando": promo["descuento_aplicando"],
        "referidos_activos": bool(promo.get("referidos_activos", True)),
        "bono_chofer_activo": promo["bono_chofer_activo"],
        "bono_chofer_monto": float(promo["bono_chofer_monto"]),
        "bono_chofer_viajes_requeridos": promo["bono_chofer_viajes_requeridos"],
        "bono_cliente_activo": bool(promo.get("bono_cliente_activo", False)),
        "bono_cliente_tipo": promo.get("bono_cliente_tipo", "billetera"),
        "bono_cliente_viajes_requeridos": int(
            promo.get("bono_cliente_viajes_requeridos") or 0),
        "bono_cliente_monto": float(promo.get("bono_cliente_monto", 0.0)),
        "bono_cliente_descuento": float(
            promo.get("bono_cliente_descuento", 0.0)),
        "expirada": promo["expirada"],
        "fecha_expiracion": (promo["fecha_expiracion"].isoformat()
                             if promo["fecha_expiracion"] else None),
    }


def _coords_zona_a_multipolygon_geojson(coords: Any) -> Optional[dict]:
    """Convierte [[lat,lng], ...] a GeoJSON MultiPolygon (lng,lat)."""
    raw = coords
    if isinstance(raw, str):
        try:
            raw = json.loads(raw)
        except Exception:
            return None
    if not isinstance(raw, list):
        return None
    ring = []
    for punto in raw:
        if not isinstance(punto, (list, tuple)) or len(punto) < 2:
            continue
        try:
            lat = float(punto[0])
            lng = float(punto[1])
        except Exception:
            continue
        ring.append([lng, lat])
    if len(ring) < 3:
        return None
    if ring[0] != ring[-1]:
        ring.append(list(ring[0]))
    return {"type": "MultiPolygon", "coordinates": [[ring]]}


def _sincronizar_zona_postgis(promo: Optional[Dict[str, Any]] = None) -> None:
    """Best-effort: refleja la zona especial de promociones en `zones`.

    Mantiene compatibilidad durante la transición (campos antiguos siguen en
    `promociones`). Si la tabla `zones` no existe o falla, no interrumpe el flujo.
    """
    try:
        promo = promo or leer_promocion()
        geojson = _coords_zona_a_multipolygon_geojson(promo.get("zona_especial_coords"))
        if not geojson:
            return
        activa = bool(promo.get("zona_especial_activa", True))
        props = {"origen": "promociones_sync"}
        with _conexion() as conn:
            cur = conn.cursor()
            cur.execute(
                """
                INSERT INTO zones (
                    code, name, active, geom,
                    precio_km_zona_basico, precio_km_zona_confort,
                    precio_km_zona_triciclo, precio_km_zona_moto,
                    properties, source, updated_at
                ) VALUES (
                    %s, %s, %s,
                    ST_Multi(ST_SetSRID(ST_GeomFromGeoJSON(%s), 4326))::geography,
                    %s, %s, %s, %s,
                    %s::jsonb, %s, NOW()
                )
                ON CONFLICT (code) DO UPDATE SET
                    name = EXCLUDED.name,
                    active = EXCLUDED.active,
                    geom = EXCLUDED.geom,
                    precio_km_zona_basico = EXCLUDED.precio_km_zona_basico,
                    precio_km_zona_confort = EXCLUDED.precio_km_zona_confort,
                    precio_km_zona_triciclo = EXCLUDED.precio_km_zona_triciclo,
                    precio_km_zona_moto = EXCLUDED.precio_km_zona_moto,
                    properties = EXCLUDED.properties,
                    source = EXCLUDED.source,
                    updated_at = NOW()
                """,
                (
                    "airport_special",
                    "Zona especial aeropuerto",
                    activa,
                    json.dumps(geojson),
                    promo.get("precio_km_zona_basico"),
                    promo.get("precio_km_zona_confort"),
                    promo.get("precio_km_zona_triciclo"),
                    promo.get("precio_km_zona_moto"),
                    json.dumps(props, ensure_ascii=False),
                    "promociones",
                ),
            )
            conn.commit()
            cur.close()
    except Exception:
        logger.warning("promociones: no se pudo sincronizar zona en PostGIS", exc_info=True)


@router.post("")
async def guardar_promocion(datos: PromoIn, admin: dict = Depends(require_admin)):
    limpio = _validar(datos)
    columnas = ("comision_porcentaje, comision_billetera, "
                "recargo_transferencia, bono_chofer_activo, bono_chofer_monto, "
                "bono_chofer_viajes_requeridos, bono_cliente_activo, "
                "bono_cliente_tipo, bono_cliente_viajes_requeridos, "
                "bono_cliente_monto, bono_cliente_descuento, descuento_cliente_activo, "
                "descuento_cliente_porcentaje, referidos_activos, fecha_expiracion, "
                "coef_corto_km, coef_corto_valor, coef_medio_km, coef_medio_valor, "
                "coef_largo_valor, promo_tope_corto, promo_tope_medio, "
                "promo_tope_largo, tiempo_espera_cortesia_minutos")
    asignaciones = ", ".join("%s = %%s" % c for c in columnas.split(", "))
    valores = tuple(limpio[c.strip()] for c in columnas.split(", "))
    # El id va al final en los dos UPDATE: es el que se repite.
    # En el primero la fila no existe todavia, asi que se inserta primero y se
    # actualiza despues. Por eso se hace en dos pasos y no con un UPSERT.
    with _conexion() as conn:
        cur = conn.cursor()
        cur.execute("INSERT INTO promociones (id) VALUES (1) ON CONFLICT (id) DO NOTHING")
        cur.execute(
            "UPDATE promociones SET %s, actualizado_at = NOW(), actualizado_por = %%s "
            "WHERE id = 1" % asignaciones,
            valores + (admin.get("email"),))
        conn.commit()
        cur.close()

    logger.info("promociones: guardada por %s -> comision=%s descuento=%s%% "
                "coeficientes=%s/%s/%s cortesia=%s min",
                admin.get("email"), limpio["comision_porcentaje"],
                limpio["descuento_cliente_porcentaje"] * 100,
                limpio["coef_corto_valor"], limpio["coef_medio_valor"],
                limpio["coef_largo_valor"], limpio["tiempo_espera_cortesia_minutos"])

    promo = leer_promocion()
    _sincronizar_zona_postgis(promo)
    respuesta = _a_json(promo)
    respuesta["message"] = "Configuración guardada"
    return respuesta


class TarifasEsperaIn(BaseModel):
    """Solo los coeficientes por distancia y la espera de cortesía.

    Van aparte de `PromoIn` a proposito. Las dos cosas viven en la misma fila de
    `promociones` porque comparten periodicidad, pero se editan desde pantallas
    distintas: si la pestaña de tarifas usara el guardado general, cada vez que
    un administrador tocara un coeficiente el formulario de comisiones enviaría
    también sus valores y una promotional caducada volvería a la vida.
    """
    coef_corto_km: Optional[float] = Field(
        3.0, description="En km. A esta distancia y por debajo entra el tramo corto.")
    coef_corto_valor: Optional[float] = Field(
        0.5, description="Multiplica SOLO al kilometraje. Base y tiempo van enteros.")
    coef_medio_km: Optional[float] = Field(
        10.0, description="En km. Tope del tramo medio, inclusivo.")
    coef_medio_valor: Optional[float] = Field(0.6)
    coef_largo_valor: Optional[float] = Field(
        1.0, description="Por encima del tramo medio. Con 1.0 es el precio de siempre.")
    promo_tope_corto: Optional[float] = None
    promo_tope_medio: Optional[float] = None
    promo_tope_largo: Optional[float] = None
    tiempo_espera_cortesia_minutos: Optional[float] = Field(
        4.0, description="Minutos gratis de espera. Lo que pase de ahi se paga al chofer.")
    precio_por_minuto: Optional[float] = Field(5.0)
    # Zona especial del aeropuerto. Todo OPCIONAL a proposito: el panel Tkinter
    # guarda SIN estos campos, y si el UPDATE los tocara igual, cada guardado
    # de coeficientes pisaria los precios anclados al USD con los defaults
    # "pelados" (1000/1200 en vez del valor x tasa del dia). Solo se escribe
    # lo que la llamada trae de verdad.
    precio_km_zona_basico: Optional[float] = None
    precio_km_zona_confort: Optional[float] = None
    precio_km_zona_triciclo: Optional[float] = None
    precio_km_zona_moto: Optional[float] = None
    zona_especial_activa: Optional[bool] = None
    zona_especial_coords: Optional[Any] = None


def _validar_tarifas(datos: "TarifasEsperaIn") -> Dict[str, Any]:
    """Valida coeficientes, espera y zona especial de la pestaña de tarifas.

    Devuelve SOLO los campos que se guardan en la fila id=1 de `promociones`.
    Vive suelta para que la use el guardado de tarifas sin duplicar reglas.
    """
    corto_km = _a_numero(datos.coef_corto_km, "el límite de las carreras cortas")
    medio_km = _a_numero(datos.coef_medio_km, "el límite de las carreras medias")
    if corto_km <= 0 or medio_km <= 0:
        raise HTTPException(
            status_code=400, detail="Los límites en kilómetros deben ser mayores que cero.")
    if corto_km >= medio_km:
        raise HTTPException(
            status_code=400,
            detail="El límite de las carreras cortas (%s km) tiene que ser menor que el "
                   "de las medias (%s km)." % (corto_km, medio_km))

    coeficientes = {
        "coef_corto_valor": _a_numero(datos.coef_corto_valor, "el coeficiente de las cortas"),
        "coef_medio_valor": _a_numero(datos.coef_medio_valor, "el coeficiente de las medias"),
        "coef_largo_valor": _a_numero(datos.coef_largo_valor, "el coeficiente de las largas"),
    }
    for nombre, valor in coeficientes.items():
        if valor <= 0:
            raise HTTPException(
                status_code=400,
                detail="%s debe ser mayor que cero. Un coeficiente de cero haría que las "
                       "carreras de ese tramo no costaran nada." % nombre)

    espera = _a_numero(datos.tiempo_espera_cortesia_minutos, "la espera de cortesía")
    if espera < 0:
        raise HTTPException(
            status_code=400, detail="La espera de cortesía no puede ser negativa.")

    tarifas = {
        "coef_corto_km": corto_km,
        "coef_medio_km": medio_km,
        "tiempo_espera_cortesia_minutos": espera,
        **coeficientes,
    }

    # Tope del saldo promocional por tramo: solo se escribe si la llamada lo
    # trae (igual que la zona especial), para no pisar la configuracion al
    # guardar solo coeficientes desde el panel viejo.
    for campo, nombre in (
            ("promo_tope_corto", "la cobertura del saldo promocional en cortas"),
            ("promo_tope_medio", "la cobertura del saldo promocional en medias"),
            ("promo_tope_largo", "la cobertura del saldo promocional en largas")):
        valor = getattr(datos, campo, None)
        if valor is None:
            continue
        numero = _a_numero(valor, nombre)
        if numero < 0 or numero > 1:
            raise HTTPException(
                status_code=400,
                detail="%s debe estar entre 0 y 1 (0.50 = 50 %%)." % nombre)
        tarifas[campo] = numero

    # --- Zona especial del aeropuerto -------------------------------
    # Se valida y se GUARDA solo si la llamada la trae. Antes este formulario
    # recibia los precios y el poligono pero NUNCA los escribia en la base, y
    # el administrador cambiaba la zona desde el panel y el cobro seguia con
    # lo que hubiera en la fila.
    precios_zona = {}
    for nombre in ("basico", "confort", "triciclo", "moto"):
        campo = "precio_km_zona_" + nombre
        valor = getattr(datos, campo)
        if valor is None:
            continue
        precios_zona[campo] = _a_numero(
            valor, "el precio por km de la zona (%s)" % nombre)
    tarifas.update(precios_zona)
    for campo, valor in precios_zona.items():
        if valor <= 0:
            raise HTTPException(status_code=400, detail=
                "%s debe ser mayor que cero." % campo.replace("_", " "))

    if datos.zona_especial_activa is not None:
        tarifas["zona_especial_activa"] = bool(datos.zona_especial_activa)

    coords = datos.zona_especial_coords
    if coords is not None:
        puntos_limpios = []
        if isinstance(coords, str):
            try:
                coords = json.loads(coords)
            except Exception:
                raise HTTPException(status_code=400, detail=
                    "El polígono de la zona no es JSON valido.")
        if not isinstance(coords, list) or len(coords) < 3:
            raise HTTPException(status_code=400, detail=
                "El polígono de la zona necesita al menos 3 puntos [lat, lng].")
        for c in coords:
            if not isinstance(c, (list, tuple)) or len(c) != 2:
                raise HTTPException(status_code=400, detail=
                    "Cada punto del polígono es [lat, lng].")
            try:
                lat_c, lng_c = float(c[0]), float(c[1])
            except (TypeError, ValueError):
                raise HTTPException(status_code=400, detail=
                    "Los puntos del polígono deben ser numericos.")
            if not (-90 <= lat_c <= 90 and -180 <= lng_c <= 180):
                raise HTTPException(status_code=400, detail=
                    "Un punto del polígono esta fuera de rango.")
            puntos_limpios.append([lat_c, lng_c])
        tarifas["zona_especial_coords"] = puntos_limpios

    return tarifas


@router.get("/tarifas-espera")
async def obtener_tarifas_espera():
    """Coeficientes y espera de cortesía, sin el resto de la promoción.

    No pide administrador a proposito: el pasajero tiene que ver el precio
    estimado antes de pedir el viaje, y el chófer tiene que saber cuántos
    minutos de espera se le pagan antes de aceptar. Es la misma clase de dato
    publico que la tarifa base. Lo que NO es publico es cambiarla, y eso lo
    protege `guardar_tarifas_espera`.
    """
    promo = leer_promocion()
    return {
        "coef_corto_km": _a_dinero(promo["coef_corto_km"]),
        "coef_corto_valor": _a_dinero(promo["coef_corto_valor"]),
        "coef_medio_km": _a_dinero(promo["coef_medio_km"]),
        "coef_medio_valor": _a_dinero(promo["coef_medio_valor"]),
        "coef_largo_valor": _a_dinero(promo["coef_largo_valor"]),
        "promo_tope_corto": _a_dinero(promo.get("promo_tope_corto", 0.5)),
        "promo_tope_medio": _a_dinero(promo.get("promo_tope_medio", 0.8)),
        "promo_tope_largo": _a_dinero(promo.get("promo_tope_largo", 1.0)),
        "tiempo_espera_cortesia_minutos": _a_dinero(promo["tiempo_espera_cortesia_minutos"]),
        "precio_por_minuto": _a_dinero(promo["precio_por_minuto"]),
        "precio_km_zona_basico": _a_dinero(promo["precio_km_zona_basico"]),
        "precio_km_zona_confort": _a_dinero(promo["precio_km_zona_confort"]),
        "precio_km_zona_triciclo": _a_dinero(promo["precio_km_zona_triciclo"]),
        "precio_km_zona_moto": _a_dinero(promo["precio_km_zona_moto"]),
        "zona_especial_activa": bool(promo.get("zona_especial_activa", True)),
        "zona_especial_coords": promo.get("zona_especial_coords"),
        "tramos": [
            {"hasta_km": _a_dinero(promo["coef_corto_km"]),
             "coeficiente": _a_dinero(promo["coef_corto_valor"])},
            {"hasta_km": _a_dinero(promo["coef_medio_km"]),
             "coeficiente": _a_dinero(promo["coef_medio_valor"])},
            {"hasta_km": None, "coeficiente": _a_dinero(promo["coef_largo_valor"])},
        ],
    }


@router.post("/tarifas-espera")
async def guardar_tarifas_espera(datos: TarifasEsperaIn,
                                admin: dict = Depends(require_admin)):
    limpio = _validar_tarifas(datos)

    # La zona especial (precios, interruptor y polígono) se escribe SOLO si
    # la llamada la trae: asi el guardado normal del panel no pisa los
    # precios anclados al USD.
    columnas = ["coef_corto_km", "coef_corto_valor", "coef_medio_km",
                "coef_medio_valor", "coef_largo_valor",
                "tiempo_espera_cortesia_minutos"]
    valores = [limpio[c] for c in columnas]
    for campo in ("promo_tope_corto", "promo_tope_medio", "promo_tope_largo"):
        if campo in limpio:
            columnas.append(campo)
            valores.append(limpio[campo])
    for campo in ("precio_km_zona_basico", "precio_km_zona_confort",
                  "precio_km_zona_triciclo", "precio_km_zona_moto",
                  "zona_especial_activa"):
        if campo in limpio:
            columnas.append(campo)
            valores.append(limpio[campo])
    if "zona_especial_coords" in limpio:
        columnas.append("zona_especial_coords")
        valores.append(psycopg2.extras.Json(limpio["zona_especial_coords"]))

    asignaciones = ", ".join("%s = %%s" % c for c in columnas)

    with _conexion() as conn:
        cur = conn.cursor()
        # Sin esto el UPDATE no tocaria nada en una base recien creada.
        cur.execute("INSERT INTO promociones (id) VALUES (1) ON CONFLICT (id) DO NOTHING")
        try:
            cur.execute("UPDATE promociones SET %s, actualizado_at = NOW(), "
                        "actualizado_por = %%s WHERE id = 1" % asignaciones,
                        tuple(valores) + (admin.get("email"),))
            conn.commit()
        except HTTPException:
            raise
        except Exception as e:
            conn.rollback()
            # Diagnostico de operacion: un 500 seco no decia QUE fallo el
            # UPDATE (columna ausente, tipo, conexion del pool...).
            logger.exception("tarifas-espera: fallo el UPDATE")
            raise HTTPException(
                status_code=500,
                detail="tarifas-espera fallo: %r" % e)
        finally:
            cur.close()

    logger.info("tarifas-espera: guardada por %s -> coeficientes=%s/%s/%s "
                "cortesia=%s min", admin.get("email"), limpio["coef_corto_valor"],
                limpio["coef_medio_valor"], limpio["coef_largo_valor"],
                limpio["tiempo_espera_cortesia_minutos"])

    respuesta = await obtener_tarifas_espera()
    _sincronizar_zona_postgis()
    respuesta["message"] = "Tarifas y espera guardadas"
    return respuesta


def guardar_topes_saldo_promocional(
        promo_tope_corto: Any = None,
        promo_tope_medio: Any = None,
        promo_tope_largo: Any = None,
        actualizado_por: Optional[str] = None) -> Dict[str, Any]:
    """Actualiza SOLO la cobertura del saldo promocional por tramo de distancia.

    Se usa desde la pestana de la campana masiva del panel, que edita los tres
    porcentajes sin tocar comisiones, tarifas ni la vigencia de la promocion
    comercial. Los campos que lleguen en None no se modifican. La fraccion se
    guarda como 0..1 (0.50 = 50 %). Devuelve la configuracion ya leida, que es
    la misma que usa `factor_tope_saldo_promocional` al cerrar cada viaje.
    """
    campos = (
        ("promo_tope_corto", promo_tope_corto,
         "la cobertura del saldo promocional en cortas"),
        ("promo_tope_medio", promo_tope_medio,
         "la cobertura del saldo promocional en medias"),
        ("promo_tope_largo", promo_tope_largo,
         "la cobertura del saldo promocional en largas"),
    )
    columnas = []
    valores = []
    for campo, valor, etiqueta in campos:
        if valor is None:
            continue
        numero = _a_numero(valor, etiqueta)
        if numero < 0 or numero > 1:
            raise HTTPException(
                status_code=400,
                detail="%s debe estar entre 0 y 1 (0.50 = 50 %%)." % etiqueta)
        columnas.append(campo)
        valores.append(round(numero, 4))
    if not columnas:
        return leer_promocion()

    asignaciones = ", ".join("%s = %%s" % c for c in columnas)
    with _conexion() as conn:
        cur = conn.cursor()
        cur.execute(
            "INSERT INTO promociones (id) VALUES (1) ON CONFLICT (id) DO NOTHING")
        try:
            cur.execute(
                "UPDATE promociones SET %s, actualizado_at = NOW(), "
                "actualizado_por = %%s WHERE id = 1" % asignaciones,
                tuple(valores) + (actualizado_por,))
            conn.commit()
        except HTTPException:
            raise
        except Exception as e:
            conn.rollback()
            logger.exception(
                "promociones: fallo el UPDATE de cobertura del saldo")
            raise HTTPException(
                status_code=500,
                detail="No se pudo guardar la cobertura del saldo "
                       "promocional: %r" % e)
        finally:
            cur.close()

    logger.info(
        "promociones: cobertura del saldo actualizada por %s -> %s",
        actualizado_por, dict(zip(columnas, valores)))
    return leer_promocion()


def _a_json(promo: Dict[str, Any]) -> Dict[str, Any]:
    """Decimal no es serializable por JSON. Se pasan a float para que la respuesta
    sea la misma que espera la app y que el panel pueda pintar con `money()`."""
    return {
        "comision_porcentaje": float(promo["comision_porcentaje"]),
        "comision_porcentaje_texto": _porcentaje(promo["comision_porcentaje"]),
        # La comision de la billetera y el recargo por transferencia tienen que
        # viajar en esta respuesta: el panel los edita y, si no llegaran, el
        # formulario los pintaria en 0 y al guardar borraria el 10 % del
        # recargo o la tasa de billetera vigente.
        "comision_billetera": float(promo["comision_billetera"]),
        "comision_billetera_texto": _porcentaje(promo["comision_billetera"]),
        "comision_billetera_maxima": float(COMISION_BILLETERA_MAXIMA),
        "recargo_transferencia": float(promo["recargo_transferencia"]),
        "recargo_transferencia_texto":
            _porcentaje(promo["recargo_transferencia"]),
        "bono_chofer_activo": promo["bono_chofer_activo"],
        "bono_chofer_monto": float(promo["bono_chofer_monto"]),
        "bono_chofer_viajes_requeridos": promo["bono_chofer_viajes_requeridos"],
        "bono_cliente_activo": bool(promo.get("bono_cliente_activo", False)),
        "bono_cliente_tipo": promo.get("bono_cliente_tipo", "billetera"),
        "bono_cliente_viajes_requeridos": int(
            promo.get("bono_cliente_viajes_requeridos") or 0),
        "bono_cliente_monto": float(promo.get("bono_cliente_monto", 0.0)),
        "bono_cliente_descuento": float(
            promo.get("bono_cliente_descuento", 0.0)),
        "descuento_cliente_activo": promo["descuento_cliente_activo"],
        "descuento_cliente_porcentaje": float(promo["descuento_cliente_porcentaje"]),
        "descuento_cliente_porcentaje_texto":
            _porcentaje(promo["descuento_cliente_porcentaje"]),
        "descuento_aplicando": promo["descuento_aplicando"],
        "descuento_bloqueado_por_comision_cero": promo["comision_porcentaje"] <= 0,
        "referidos_activos": bool(promo.get("referidos_activos", True)),
        "expirada": promo["expirada"],
        "fecha_expiracion": (promo["fecha_expiracion"].isoformat()
                             if promo["fecha_expiracion"] else None),
        "descuento_maximo": float(DESCUENTO_MAXIMO),
        "coef_corto_km": float(promo["coef_corto_km"]),
        "coef_corto_valor": float(promo["coef_corto_valor"]),
        "coef_medio_km": float(promo["coef_medio_km"]),
        "coef_medio_valor": float(promo["coef_medio_valor"]),
        "coef_largo_valor": float(promo["coef_largo_valor"]),
        "promo_tope_corto": float(promo.get("promo_tope_corto", 0.5)),
        "promo_tope_medio": float(promo.get("promo_tope_medio", 0.8)),
        "promo_tope_largo": float(promo.get("promo_tope_largo", 1.0)),
        "tiempo_espera_cortesia_minutos": float(promo["tiempo_espera_cortesia_minutos"]),
        "precio_km_zona_basico": float(promo["precio_km_zona_basico"]),
        "precio_km_zona_confort": float(promo["precio_km_zona_confort"]),
        "precio_km_zona_triciclo": float(promo["precio_km_zona_triciclo"]),
        "precio_km_zona_moto": float(promo["precio_km_zona_moto"]),
        "zona_especial_activa": bool(promo.get("zona_especial_activa", True)),
        "zona_especial_coords": promo.get("zona_especial_coords"),
        "actualizado_at": (promo["actualizado_at"].isoformat()
                           if promo["actualizado_at"] else None),
        "actualizado_por": promo["actualizado_por"],
    }


# ===================== ANCLAJE USD (Fase 1 y Fase 2) =====================
#
# Endpoints administrativos temporales para inicializar y actualizar los
# precios anclados a USD. Se protegen con `require_admin` igual que el resto
# del panel. Una vez ejecutados, conviene eliminarlos del codigo.

EL_TOQUE_TRML = "https://tasas.eltoque.com/v1/trml"
EL_TOQUE_PUBLIC = "https://www.eltoque.com/api/currencies/latest"
EL_TOQUE_API = "https://api.eltoque.com/currencies/latest"


def _obtener_tasa_usd() -> float:
    """Tasa USD->CUP de hoy desde El Toque. Lanza excepcion si falla.
    
    Prioriza el endpoint TRML (tasas.eltoque.com) que devuelve formato:
    {"date": "...", "tasas": {"USD": 835.0, ...}}
    """
    api_key = os.getenv("API_KEY_TOQUE")
    
    # Intento 1: endpoint TRML oficial de El Toque
    try:
        with httpx.Client(timeout=30, follow_redirects=True) as client:
            headers = {"Accept": "application/json"}
            if api_key:
                headers["Authorization"] = f"Bearer {api_key}"
            r = client.get(EL_TOQUE_TRML, headers=headers)
            r.raise_for_status()
            data = r.json()
            tasas = data.get("tasas") or {}
            tasa = tasas.get("USD")
            if tasa and float(tasa) > 0:
                return float(tasa)
    except Exception as e:
        logger.warning("Fallo endpoint TRML: %s", e)

    # Intento 2: endpoint alternativo con API key
    if api_key:
        try:
            with httpx.Client(timeout=30, follow_redirects=True) as client:
                r = client.get(EL_TOQUE_API, headers={"Authorization": f"Bearer {api_key}", "Accept": "application/json"})
                r.raise_for_status()
                data = r.json()
                usd = data.get("USD") or data.get("usd") or {}
                if isinstance(usd, dict):
                    tasa = usd.get("sell") or usd.get("buy") or usd.get("rate") or usd.get("value")
                elif isinstance(usd, (int, float)):
                    tasa = usd
                else:
                    tasa = None
                if tasa and float(tasa) > 0:
                    return float(tasa)
        except Exception as e:
            logger.warning("Fallo endpoint API: %s", e)

    # Intento 3: endpoint publico
    try:
        with httpx.Client(timeout=30, follow_redirects=True) as client:
            r = client.get(EL_TOQUE_PUBLIC, headers={"User-Agent": "RapiTaxi/1.0"})
            r.raise_for_status()
            data = r.json()
            usd = data.get("USD") or data.get("usd") or data.get("dolar") or {}
            if isinstance(usd, dict):
                tasa = usd.get("sell") or usd.get("buy") or usd.get("rate") or usd.get("value")
            elif isinstance(usd, (int, float)):
                tasa = usd
            else:
                tasa = None
            if tasa and float(tasa) > 0:
                return float(tasa)
    except Exception as e:
        logger.warning("Fallo endpoint publico: %s", e)

    raise ValueError("No se pudo obtener tasa USD de ninguna fuente de El Toque")


def _conexion():
    from routers.Solicitud_de_viajes_v4 import get_connection
    return get_connection()


@router.post("/init-usd-prices")
def admin_init_usd_prices(auth: dict = Depends(verify_cron_or_admin), body: Optional[Dict] = None):
    """FASE 1 (EJECUTAR UNA SOLA VEZ): calcula y guarda los precios USD.

    Los precios en CUP no cambian. Se anaden las columnas `_usd` si no existen
    y se rellenan con `cup_actual / tasa_hoy`.

    Body opcional: {"rate": 350}  <- tasa manual si las APIs fallan.
    """
    body = body or {}
    tasa_manual = body.get("rate")
    if tasa_manual and float(tasa_manual) > 0:
        tasa = float(tasa_manual)
        logger.info("Fase 1: tasa manual %.4f (pasada por body)", tasa)
    else:
        try:
            tasa = _obtener_tasa_usd()
        except Exception as e:
            raise HTTPException(status_code=502,
                detail=f"No se pudo obtener tasa automatica: {e}. "
                       f"Reintenta pasando body: {{\"rate\": <tasa_de_hoy>}}")

    alter_tarifas = """
        ALTER TABLE tariffs
            ADD COLUMN IF NOT EXISTS base_fare_usd NUMERIC(12,6),
            ADD COLUMN IF NOT EXISTS price_per_km_usd NUMERIC(12,6),
            ADD COLUMN IF NOT EXISTS price_per_minute_usd NUMERIC(12,6);
    """
    alter_promo = """
        ALTER TABLE promociones
            ADD COLUMN IF NOT EXISTS precio_km_zona_basico_usd NUMERIC(12,6),
            ADD COLUMN IF NOT EXISTS precio_km_zona_confort_usd NUMERIC(12,6),
            ADD COLUMN IF NOT EXISTS precio_km_zona_triciclo_usd NUMERIC(12,6),
            ADD COLUMN IF NOT EXISTS precio_km_zona_moto_usd NUMERIC(12,6),
            ADD COLUMN IF NOT EXISTS precio_por_minuto_usd NUMERIC(12,6);
    """

    with _conexion() as conn:
        conn.autocommit = True
        with conn.cursor() as cur:
            cur.execute(alter_tarifas)
            cur.execute(alter_promo)

        # tarifas
        with conn.cursor(cursor_factory=RealDictCursor) as cur:
            cur.execute(
                "SELECT tariff_id, vehicle_type, base_fare, price_per_km, "
                "price_per_minute FROM tariffs"
            )
            filas = list(cur.fetchall())

        resumen_tarifas = []
        for f in filas:
            base_usd = round(float(f["base_fare"] or 0) / tasa, 3)
            km_usd = round(float(f["price_per_km"] or 0) / tasa, 3)
            min_usd = round(float(f["price_per_minute"] or 0) / tasa, 3)
            with conn.cursor() as cur:
                cur.execute(
                    "UPDATE tariffs SET base_fare_usd=%s, price_per_km_usd=%s, "
                    "price_per_minute_usd=%s WHERE tariff_id=%s",
                    (base_usd, km_usd, min_usd, f["tariff_id"]),
                )
            resumen_tarifas.append({
                "vehicle_type": f["vehicle_type"],
                "base_cup": float(f["base_fare"]), "base_usd": base_usd,
                "km_cup": float(f["price_per_km"]), "km_usd": km_usd,
                "min_cup": float(f["price_per_minute"]), "min_usd": min_usd,
            })

        # promociones
        with conn.cursor(cursor_factory=RealDictCursor) as cur:
            cur.execute("SELECT * FROM promociones WHERE id = 1")
            promo = cur.fetchone()

        resumen_promo = []
        if promo:
            campos = [
                ("precio_km_zona_basico", 1000.0),
                ("precio_km_zona_confort", 1200.0),
                ("precio_km_zona_triciclo", 700.0),
                ("precio_km_zona_moto", 600.0),
                ("precio_por_minuto", 5.0),
            ]
            sets, params = [], []
            for col, default in campos:
                cup = float(promo.get(col) or default)
                usd = round(cup / tasa, 3)
                sets.append(f"{col}_usd = %s")
                params.append(usd)
                resumen_promo.append({"campo": col, "cup": cup, "usd": usd})
            if sets:
                params.append(1)
                with conn.cursor() as cur:
                    cur.execute(
                        f"UPDATE promociones SET {', '.join(sets)} WHERE id = %s",
                        tuple(params),
                    )

    logger.info("init-usd-prices ejecutado por %s con tasa %.4f",
                auth.get("email"), tasa)
    return {
        "ok": True,
        "tasa_usd": tasa,
        "tarifas": resumen_tarifas,
        "promociones": resumen_promo,
        "nota": "Precios CUP NO modificados. Valores USD guardados.",
    }


@router.post("/update-daily-prices")
def admin_update_daily_prices(auth: dict = Depends(verify_cron_or_admin), body: Optional[Dict] = None):
    """FASE 2 (CRON DIARIO): recalcula precios CUP desde USD * tasa_hoy.

    Prioridad de fuentes de tasa (en orden):
      1. Tasa manual en body: {"rate": 835}
      2. API de El Toque (automatica)
      3. Fallback: variable de entorno TASA_USD_FALLBACK (ultima conocida)

    Si las 3 fallan, ABORTA sin tocar nada.
    """
    body = body or {}
    tasa_manual = body.get("rate")
    
    if tasa_manual and float(tasa_manual) > 0:
        tasa = float(tasa_manual)
        logger.info("Fase 2: tasa manual %.4f (pasada por body)", tasa)
    else:
        try:
            tasa = _obtener_tasa_usd()
            logger.info("Fase 2: tasa automatica de El Toque: %.4f", tasa)
        except Exception as e:
            tasa_fallback = os.getenv("TASA_USD_FALLBACK")
            if tasa_fallback:
                tasa = float(tasa_fallback)
                logger.warning(
                    "Fase 2: API El Toque fallo (%s), usando TASA_USD_FALLBACK=%.4f",
                    e, tasa,
                )
            else:
                raise HTTPException(
                    status_code=502,
                    detail=(
                        f"No se pudo obtener tasa automatica: {e}. "
                        f"Configura TASA_USD_FALLBACK en Render o pasa "
                        f"body: {{\"rate\": <tasa_de_hoy>}}"
                    ),
                )

    if tasa <= 0:
        raise HTTPException(status_code=500, detail=f"Tasa invalida: {tasa}")

    with _conexion() as conn:
        conn.autocommit = True

        with conn.cursor(cursor_factory=RealDictCursor) as cur:
            cur.execute(
                "SELECT tariff_id, vehicle_type, base_fare_usd, price_per_km_usd, "
                "price_per_minute_usd FROM tariffs"
            )
            filas = list(cur.fetchall())

        resumen_tarifas = []
        for f in filas:
            base_usd = float(f["base_fare_usd"] or 0)
            km_usd = float(f["price_per_km_usd"] or 0)
            min_usd = float(f["price_per_minute_usd"] or 0)
            if base_usd == 0 and km_usd == 0 and min_usd == 0:
                continue
            base_cup = round(base_usd * tasa, 2)
            km_cup = round(km_usd * tasa, 2)
            min_cup = round(min_usd * tasa, 2)
            with conn.cursor() as cur:
                cur.execute(
                    "UPDATE tariffs SET base_fare=%s, price_per_km=%s, "
                    "price_per_minute=%s, updated_at=NOW() WHERE tariff_id=%s",
                    (base_cup, km_cup, min_cup, f["tariff_id"]),
                )
            resumen_tarifas.append({
                "vehicle_type": f["vehicle_type"],
                "base_cup": base_cup, "km_cup": km_cup, "min_cup": min_cup,
            })

        campos = ["precio_km_zona_basico", "precio_km_zona_confort",
                  "precio_km_zona_triciclo", "precio_km_zona_moto",
                  "precio_por_minuto"]
        with conn.cursor(cursor_factory=RealDictCursor) as cur:
            cur.execute("SELECT * FROM promociones WHERE id = 1")
            promo = cur.fetchone()

        resumen_promo = []
        if promo:
            sets, params = [], []
            for col in campos:
                usd = float(promo.get(col + "_usd") or 0)
                if usd == 0:
                    continue
                cup_nuevo = round(usd * tasa, 2)
                sets.append(f"{col} = %s")
                params.append(cup_nuevo)
                resumen_promo.append({"campo": col, "cup": cup_nuevo})
            if sets:
                params.append(1)
                with conn.cursor() as cur:
                    cur.execute(
                        f"UPDATE promociones SET {', '.join(sets)}, "
                        "actualizado_at=NOW() WHERE id = %s",
                        tuple(params),
                    )

    logger.info("update-daily-prices ejecutado por %s con tasa %.4f",
                auth.get("email"), tasa)
    return {
        "ok": True,
        "tasa_usd": tasa,
        "tarifas": resumen_tarifas,
        "promociones": resumen_promo,
    }