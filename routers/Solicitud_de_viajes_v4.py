import sys
sys.path.insert(0, "E:\\Taxi_Rapid")

import os
import logging
import math
import re
from contextlib import contextmanager

from fastapi import APIRouter, HTTPException, Header, Query, BackgroundTasks

from db.Chofer.auth import verify_token as verify_token_chofer
from fastapi.responses import FileResponse, RedirectResponse
from pydantic import BaseModel
from typing import Optional
import psycopg2
import psycopg2.extras
from psycopg2.pool import ThreadedConnectionPool
from datetime import datetime, timedelta, date, timezone

from tiempo_cuba import (
    CUBA_TZ,
    ahora_cuba,
    fecha_cuba,
    offset_cuba,
    rango_dia_utc,
)

try:
    from shapely.geometry import Point, Polygon
except Exception:
    Point = None
    Polygon = None
from routers.promociones import calcular_descuento_cliente, coeficiente_por_distancia, excedente_espera, leer_promocion  # noqa
from routers.campana_promocional import (  # noqa
    aplicar_campana_a_cliente, bono_promocional,
    factor_tope_saldo_promocional, saldo_promocional_vigente)
from routers.garaje import tipo_vehiculo_activo_de, vehiculo_activo_de
from services.surge_zonas import multiplicador_zona_origen
from services.telefono import formato_telefono
from decimal import Decimal, ROUND_HALF_UP
from bson import ObjectId
from pymongo import MongoClient

# Billetera Postgres (Tarea 3). Los flags se leen del modulo, no de una copia,
# para poder encenderlos por entorno sin reimportar el router.
from app import config as wallet_flags
from app.money import a_cents
from app.outbox.events import TripCompletedV2, encolar, evento_trip
from app.wallet import service as wallet_service
from app.wallet.errors import (EstadoViajeInvalido, MontoInvalido,
                               SaldoInsuficiente, ViajeNoEncontrado)
import redis.asyncio as redis
import json
import asyncio
import time
import urllib.request
import urllib.parse

logger = logging.getLogger(__name__)

# Centimo. TODO calculo de dinero de este modulo se cuantiza con esta constante
# y ROUND_HALF_UP. Antes `complete_trip` usaba `CENT` sin definirla y el chofer
# recibia un 500 (NameError) justo al pulsar "Completar viaje" en un viaje con
# descuento de referido.
CENT = Decimal("0.01")

# Promociones: comision vigente, descuento al cliente y bono diario. Se importa
# aqui y no dentro de las funciones porque `routers.promociones` no importa este
# modulo (usa `get_connection` por dentro, en tiempo de llamada), asi que no
# queda ciclo.
# ===================== ZONA ESPECIAL =====================

_ZONA_ESPECIAL_POR_DEFECTO = [
    [23.001228, -82.416735],
    [23.007982, -82.394788],
    [22.989298, -82.413242],
    [23.001007, -82.389251],
]


def _precio_km_zona_desde_fila(zona: dict, vehicle_type: str) -> Optional[float]:
    tipo = str(vehicle_type or "").lower()
    campo = "precio_km_zona_basico"
    defecto = 1000.0
    if tipo == "confort":
        campo, defecto = "precio_km_zona_confort", 1200.0
    elif tipo == "triciclo":
        campo, defecto = "precio_km_zona_triciclo", 700.0
    elif tipo == "moto":
        campo, defecto = "precio_km_zona_moto", 600.0
    try:
        valor = zona.get(campo)
        if valor is None:
            return float(defecto)
        return float(valor)
    except Exception:
        return float(defecto)


def _punto_en_zona_especial_legacy(lat: float, lng: float, promo: dict) -> bool:
    """Fallback de transición: polígono JSON en `promociones` (sin ST_Contains)."""
    if Point is None or Polygon is None:
        return False
    coords = (promo or {}).get("zona_especial_coords") or _ZONA_ESPECIAL_POR_DEFECTO
    try:
        if isinstance(coords, str):
            coords = json.loads(coords)
        if not coords or len(coords) < 3:
            return False
        pts = []
        for c in coords:
            if not c or len(c) < 2:
                continue
            pts.append((float(c[1]), float(c[0])))
        if len(pts) < 3:
            return False
        try:
            from shapely.geometry import Polygon as ShapelyPolygon, MultiPoint
            poly = ShapelyPolygon(pts)
            if not poly.is_valid:
                poly = MultiPoint(pts).convex_hull
        except Exception:
            poly = Polygon(pts)
        if not poly.is_valid:
            poly = poly.buffer(0)
        try:
            from shapely.geometry import Polygon as ShapelyPolygon
            if poly.geom_type in ('LineString', 'Point', 'MultiPoint'):
                poly = ShapelyPolygon(pts)
                poly = poly.buffer(0)
        except Exception:
            pass
        p = Point(float(lng), float(lat))
        return poly.contains(p) or poly.covers(p) or poly.intersects(p) or poly.touches(p)
    except Exception:
        return False


def _buscar_zona_postgis(lat: float, lng: float) -> Optional[dict]:
    """Resuelve la zona activa que contiene el punto usando ST_Contains (PostGIS).

    Si la tabla `zones` no existe o falla la consulta, devuelve None para
    permitir fallback de transición. Si la tabla existe pero no hay coincidencia,
    devuelve {"_miss": True} para no recalcular con la lógica legacy.
    """
    try:
        with get_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            try:
                cur.execute(
                    """
                    SELECT code,
                           precio_km_zona_basico,
                           precio_km_zona_confort,
                           precio_km_zona_triciclo,
                           precio_km_zona_moto
                      FROM zones
                     WHERE active = TRUE
                       -- SOLO zonas de negocio (p.ej. aeropuerto). Los 15
                       -- municipios de demanda dinamica viven en esta misma
                       -- tabla pero NO son zonas de precio por km: sin este
                       -- filtro, cualquier punto dentro de un municipio se
                       -- cotizaba como zona especial (precio 600/1000/1200/700
                       -- y coeficiente forzado a 1.0), pisando la tarifa real.
                       AND code NOT LIKE 'habana_%'
                       AND ST_Contains(geom::geometry,
                                       ST_SetSRID(ST_MakePoint(%s, %s), 4326))
                     ORDER BY id
                     LIMIT 1
                    """,
                    (float(lng), float(lat)),
                )
                fila = cur.fetchone()
            finally:
                cur.close()
        if fila:
            return dict(fila)
        return {"_miss": True}
    except Exception:
        # Tabla ausente/no migrada u otro fallo transitorio: fallback legacy.
        return None


def _punto_en_zona_especial(lat: float, lng: float, promo: Optional[dict] = None) -> bool:
    zona = _buscar_zona_postgis(lat, lng)
    if zona is not None:
        return not zona.get("_miss")
    if not wallet_flags.ZONAS_LEGACY_FALLBACK:
        return False
    promo = promo or {}
    if promo.get("zona_especial_activa") is False:
        return False
    return _punto_en_zona_especial_legacy(lat, lng, promo)


def _zona_especial_precio(promo: Optional[dict], vehicle_type: str,
                          dropoff_lat=None, dropoff_lng=None,
                          pickup_lat=None, pickup_lng=None):
    """Precio por km de la zona especial si el DESTINO o la RECOGIDA caen
    dentro del polígono.

    Cálculo vía PostGIS (ST_Contains sobre `zones`). Durante la transición,
    si `zones` no está disponible se usa el polígono JSON de `promociones`.
    El destino manda si ambos extremos caen dentro. Devuelve (precio_km, lado).
    """
    promo = promo or {}
    legacy_activa = promo.get("zona_especial_activa") is not False
    for lado, lat, lng in (("destino", dropoff_lat, dropoff_lng),
                           ("recogida", pickup_lat, pickup_lng)):
        if lat is None or lng is None:
            continue
        zona = _buscar_zona_postgis(lat, lng)
        if zona is not None:
            if zona.get("_miss"):
                continue
            return _precio_km_zona_desde_fila(zona, vehicle_type), lado
        # Fallback legacy (tabla zones no disponible/migración pendiente).
        # Se puede apagar con ZONAS_LEGACY_FALLBACK=0 para que solo Postgres
        # decida la zona tras validar la migración en producción.
        if not wallet_flags.ZONAS_LEGACY_FALLBACK or not legacy_activa:
            continue
        if not _punto_en_zona_especial_legacy(lat, lng, promo):
            continue
        precio = _precio_km_por_zona_legacy(promo, vehicle_type)
        if precio is not None:
            return precio, lado
    return None, None


def _precio_km_por_zona_legacy(promo: dict, vehicle_type: str) -> Optional[float]:
    tipo = str(vehicle_type).lower()
    if tipo == "confort":
        try:
            return float(promo.get("precio_km_zona_confort") or 1200.0)
        except Exception:
            return 1200.0
    if tipo == "triciclo":
        try:
            return float(promo.get("precio_km_zona_triciclo") or 700.0)
        except Exception:
            return 700.0
    if tipo == "moto":
        try:
            return float(promo.get("precio_km_zona_moto") or 600.0)
        except Exception:
            return 600.0
    try:
        return float(promo.get("precio_km_zona_basico") or 1000.0)
    except Exception:
        return 1000.0


def _precio_km_por_zona(promo: dict, vehicle_type: str, lat: float, lng: float):
    """Compatibilidad: precio por km de zona para un punto, o None."""
    precio, _lado = _zona_especial_precio(promo, vehicle_type,
                                          dropoff_lat=lat, dropoff_lng=lng)
    return precio


# Distancia real POR CALLE entre dos puntos, para cobrar lo mismo que ve el
# pasajero en el mapa. La distancia que se factura NO puede ser la linea recta
# de PostGIS: en La Habana la recta y la calle pueden diferir en kilometros, y
# el pasajero ve en pantalla la ruta de OSRM. Si se cobra con otra distancia,
# el recibo no cuadra con el mapa y parece un abuso.
#
# Se consulta OSRM desde el backend (no desde el movil) porque desde Cuba el
# host publico de OSRM es inestable y el backend ya tiene un canal fiable al
# mismo sitio que usa `/api/routing/recalculate`. Si OSRM falla, se cae a la
# recta de PostGIS para no dejar el viaje sin precio.
OSRM_BASE_URL = os.getenv(
    "OSRM_BASE_URL", "https://router.project-osrm.org/route/v1/driving")
_OSRM_TIMEOUT_S = float(os.getenv("OSRM_TIMEOUT_S", "10"))


def _osrm_distance_km(lat1: float, lng1: float, lat2: float, lng2: float) -> Optional[float]:
    """Distancia por calle (km) segun OSRM, o None si OSRM no responde."""
    try:
        url = (
            f"{OSRM_BASE_URL}/{lng1},{lat1};{lng2},{lat2}"
            "?overview=false&alternatives=false"
        )
        with urllib.request.urlopen(url, timeout=_OSRM_TIMEOUT_S) as resp:
            cuerpo = json.loads(resp.read().decode("utf-8"))
        rutas = cuerpo.get("routes") or []
        if not rutas:
            return None
        metros = float(rutas[0].get("distance", 0.0))
        if metros <= 0:
            return None
        return metros / 1000.0
    except Exception:
        logger.warning("OSRM no respondio; se usa distancia en linea recta",
                       exc_info=True)
        return None


def distancia_por_calle_km(
    request_lat: float, request_lng: float,
    dropoff_lat: float, dropoff_lng: float,
) -> float:
    """Distancia facturable: por calle (OSRM) y, si falla, linea recta PostGIS."""
    km = _osrm_distance_km(request_lat, request_lng, dropoff_lat, dropoff_lng)
    if km is not None:
        return km
    return _distancia_recta_km(request_lat, request_lng, dropoff_lat, dropoff_lng)


def _distancia_recta_km(lat1: float, lng1: float, lat2: float, lng2: float) -> float:
    """Distancia geodesica en linea recta (PostGIS), como respaldo."""
    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            """
            SELECT ST_Distance(
                ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography,
                ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography
            ) / 1000.0
            """,
            (lng1, lat1, lng2, lat2),
        )
        valor = float(cur.fetchone()[0] or 0.0)
        cur.close()
        return valor


def _haversine_km(lat1: float, lng1: float, lat2: float, lng2: float) -> float:
    """Distancia geodesica en km sin tocar la base (para trazas GPS)."""
    radio = 6371.0088
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lng2 - lng1)
    a = (math.sin(dp / 2) ** 2
         + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2)
    return 2 * radio * math.asin(math.sqrt(a))


def _distancia_ruta_km(puntos: list[dict]) -> float:
    """Suma la traza GPS descartando saltos imposibles.

    Traccar entrega un punto cada varios segundos. Un salto de más de 2 km
    entre dos fixes consecutivos es un error del GPS (o un cambio de viaje),
    no un recorrido real: se ignora. Los tramos menores de 5 m tampoco suman,
    para que el ruido de estar parado no infle el cobro.
    """
    total = 0.0
    previo = None
    for p in puntos or []:
        try:
            lat = float(p["lat"])
            lng = float(p["lng"])
        except (KeyError, TypeError, ValueError):
            continue
        if previo is not None:
            tramo = _haversine_km(previo[0], previo[1], lat, lng)
            if 0.005 <= tramo <= 2.0:
                total += tramo
        previo = (lat, lng)
    return total

# ===================== Zona horaria Cuba =====================
# `CUBA_TZ` viene de `tiempo_cuba`: desfase fijo configurable con
# CUBA_UTC_OFFSET. Cuba no retraso el reloj en 2026 y `America/Havana` ya no
# representa la hora oficial del pais.

# ===================== Garnet (Redis) =====================
REDIS_URL = os.getenv("REDIS_URL", "redis://localhost:6379")
garnet = redis.from_url(REDIS_URL, decode_responses=True)

# ===================== Traccar (trazado de rutas) =====================
TRACCAR_HTTP = os.getenv("TRACCAR_HTTP", "http://localhost:8082")
TRACCAR_OSMAND = os.getenv("TRACCAR_OSMAND", "http://localhost:5055")
# El token caduca (el actual vence el 2027-07-12). Va en variable de entorno y
# no en el codigo: este repositorio se publica en GitHub.
TRACCAR_TOKEN = os.getenv("TRACCAR_TOKEN")


def _to_utc(dt) -> datetime:
    """Convierte un datetime (aware o naive) a UTC para las consultas a Traccar."""
    if dt is None:
        return datetime.now(timezone.utc)
    if dt.tzinfo is None:
        return dt.replace(tzinfo=CUBA_TZ).astimezone(timezone.utc)
    return dt.astimezone(timezone.utc)


def _forward_driver_position_to_traccar(driver_id: str, lat: float, lng: float) -> None:
    """Empuja la posicion del conductor a Traccar (protocolo osmand) para
    registrar el trazado real de la ruta durante el viaje."""
    try:
        doc = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
        if not doc:
            return
        uid = doc.get("traccar_device_uid")
        if not uid:
            return
        ts = int(time.time() * 1000)
        url = (f"{TRACCAR_OSMAND}/?id={urllib.parse.quote(str(uid))}"
               f"&lat={lat}&lon={lng}&timestamp={ts}")
        req = urllib.request.Request(url, headers={"User-Agent": "TaxiRapid/1.0"})
        with urllib.request.urlopen(req, timeout=5) as resp:
            resp.read()
    except Exception:
        logger.debug("No se pudo enviar posicion a Traccar", exc_info=True)


def _get_traccar_route(driver_id: str, start_dt, end_dt) -> list[dict]:
    """Consulta a Traccar el historico de posiciones del dispositivo del
    conductor entre dos fechas y lo devuelve como lista de puntos."""
    doc = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
    if not doc:
        return []
    dev_id = doc.get("traccar_device_id")
    if dev_id is None:
        return []
    if not TRACCAR_TOKEN:
        logger.warning(
            "TRACCAR_TOKEN no esta definido: no se puede leer la ruta del viaje. "
            "Definir la variable de entorno con el token de Traccar."
        )
        return []
    since = (_to_utc(start_dt) - timedelta(minutes=2)).isoformat()
    until = (_to_utc(end_dt) + timedelta(minutes=2)).isoformat()
    query = urllib.parse.urlencode({"deviceId": dev_id, "from": since, "to": until})
    req = urllib.request.Request(
        f"{TRACCAR_HTTP}/api/positions?{query}",
        headers={"Authorization": f"Bearer {TRACCAR_TOKEN}", "Accept": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = json.loads(resp.read())
    except Exception:
        logger.debug("No se pudo leer ruta de Traccar", exc_info=True)
        return []
    return [
        {"lat": p["latitude"], "lng": p["longitude"], "time": p.get("fixTime")}
        for p in data
    ]

# ===================== MongoDB =====================
mongo_client = MongoClient(os.getenv("MONGODB_URI", "mongodb://localhost:27017"))
chofer_db = mongo_client["Chofer"]
cliente_db = mongo_client["Cliente"]
chofer_coleccion = chofer_db["users"]
cliente_coleccion = cliente_db["users"]
router = APIRouter()

def to_mongo_id(id_str: str) -> ObjectId:
    return ObjectId(id_str)


def from_mongo_id(oid: ObjectId) -> str:
    return str(oid)


def _client_display_name(client_doc: Optional[dict]) -> Optional[str]:
    """Nombre legible del pasajero desde su documento en MongoDB."""
    if not client_doc:
        return None
    profile = client_doc.get("profile", {}) or {}
    nombre = profile.get("name") or client_doc.get("Nombre") or client_doc.get("nombre")
    apellidos = client_doc.get("Apellidos") or client_doc.get("apellidos")
    full = f"{nombre or ''} {apellidos or ''}".strip()
    return full or None


def _client_phone(client_doc: Optional[dict]) -> Optional[str]:
    """Telefono del pasajero (formato libre, ej. '+34 612345678')."""
    if not client_doc:
        return None
    profile = client_doc.get("profile", {}) or {}
    return (
        client_doc.get("numero_de_telefono")
        or client_doc.get("phone")
        or profile.get("phone")
    )


def _chofer_display_name(chofer_doc: Optional[dict]) -> Optional[str]:
    """Nombre legible del chofer desde su documento en MongoDB.

    Tolera los distintos esquemas que han pasado por la base: el registro
    clasico guarda `Nombre`/`Apellidos`, otros documentos traen `name` o
    `profile.name`. Nunca se usa el `_id` como nombre visible.
    """
    if not chofer_doc:
        return None
    profile = chofer_doc.get("profile") or {}
    nombre = (
        chofer_doc.get("Nombre")
        or chofer_doc.get("nombre")
        or chofer_doc.get("name")
        or profile.get("name")
    )
    apellidos = (
        chofer_doc.get("Apellidos")
        or chofer_doc.get("apellidos")
        or chofer_doc.get("last_name")
        or profile.get("last_name")
    )
    full = " ".join(filter(None, [nombre, apellidos])).strip()
    return full or chofer_doc.get("email") or None


def _chofer_phone(chofer_doc: Optional[dict]) -> Optional[str]:
    """Telefono del chofer (para llamar o WhatsApp desde el cliente)."""
    if not chofer_doc:
        return None
    profile = chofer_doc.get("profile") or {}
    return (
        chofer_doc.get("numero_de_telefono")
        or chofer_doc.get("phone")
        or chofer_doc.get("telefono")
        or profile.get("phone")
        or profile.get("telefono")
    )


# Carpeta donde `routers/documentos.py` guarda las 10 fotos del registro.
_FOTOS_CHOFER_DIR = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "uploads", "documentos")


def _chofer_foto_perfil(chofer_doc: Optional[dict]) -> Optional[dict]:
    """Referencia de la foto de rostro del chofer, si la subio.

    Devuelve `{"archivo": ..., "url": ...}`: con Cloudinary la foto vive en la
    nube (`url`) y el `archivo` mantiene la clave de compatibilidad con los
    respaldos de disco.
    """
    if not chofer_doc:
        return None
    for ref in chofer_doc.get("documentos") or []:
        if not isinstance(ref, dict) or ref.get("campo") != "rostro":
            continue
        archivo = ref.get("archivo") or ref.get("url")
        if archivo:
            return {
                "archivo": os.path.basename(str(ref.get("archivo") or "")),
                "url": ref.get("url"),
            }
    return None


def validate_client_exists(client_id: str) -> bool:
    try:
        result = cliente_coleccion.find_one({"_id": to_mongo_id(client_id)})
        return result is not None
    except Exception:
        return False


def validate_driver_exists(driver_id: str) -> bool:
    try:
        result = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
        return result is not None
    except Exception:
        return False


def saldo_de_chofer(driver_id: str) -> Optional[float]:
    """Fondo actual del chofer, o None si Mongo no responde.

    Devuelve None y no 0 a propósito: si la base no se puede leer, quien llama
    no debe inventarse un saldo y bloquear a un chofer que sí tiene fondo.
    Quien lo use tiene que decidir qué hacer con ese None.
    """
    try:
        documento = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
        if not documento:
            return None
        valor = documento.get("Fondo")
        if valor is None:
            valor = documento.get("fondo")
        return float(valor or 0)
    except Exception:
        logger.exception("No se pudo leer el fondo de %s", driver_id)
        return None


# ===================== PostgreSQL (Pool de conexiones) =====================
DB_CONFIG = {
    "dbname": "taxi_db",
    "user": "postgres",
    "password": os.environ.get("DB_PASSWORD", ""),
    "host": "localhost",
    "port": 5432,
}

pool: Optional[ThreadedConnectionPool] = None
POSTGRES_URL = os.getenv("POSTGRES_URL", "")


def init_pool():
    """Inicializa el pool de conexiones (llamar al arrancar la app)."""
    global pool
    if pool is None:
        if POSTGRES_URL:
            pool = ThreadedConnectionPool(minconn=1, maxconn=20, dsn=POSTGRES_URL)
        else:
            pool = ThreadedConnectionPool(minconn=1, maxconn=20, **DB_CONFIG)


@contextmanager
def get_connection():
    """Context manager que obtiene y devuelve conexiones al pool.

    Si el bloque falla, revierte antes de devolver la conexión: una conexión
    con una transacción abortada volvería al pool y rompería la siguiente
    petición que la reutilice.
    """
    if pool is None:
        init_pool()
    conn = pool.getconn()
    try:
        yield conn
    except BaseException:
        try:
            conn.rollback()
        except Exception:
            logger.exception("No se pudo revertir la conexión del pool")
        raise
    finally:
        pool.putconn(conn)


# ===================== Inicializacion de la BD =====================
def init_db():
    """
    Crea las tablas necesarias ejecutando las sentencias SQL
    directamente desde el codigo Python.
    """
    # Extension necesaria para gen_random_uuid() en PG < 13
    create_pgcrypto = "CREATE EXTENSION IF NOT EXISTS pgcrypto;"
    # trips usa GEOGRAPHY(Point,4326): requiere la extension PostGIS
    create_postgis = "CREATE EXTENSION IF NOT EXISTS postgis;"

    create_trips_table = """
        CREATE TABLE IF NOT EXISTS trips (
            id SERIAL PRIMARY KEY,
            trip_id VARCHAR(50) UNIQUE NOT NULL DEFAULT gen_random_uuid()::text,
            client_id VARCHAR(50),
            driver_id VARCHAR(50),
            status VARCHAR(20) DEFAULT 'requested',
            request_location GEOGRAPHY(Point, 4326),
            pickup_location GEOGRAPHY(Point, 4326),
            dropoff_location GEOGRAPHY(Point, 4326),
            requested_at TIMESTAMP DEFAULT NOW(),
            started_at TIMESTAMP,
            completed_at TIMESTAMP,
            created_at TIMESTAMP DEFAULT NOW(),
            distance_km NUMERIC(10,2),
            duration_secs INTEGER,
            base_fare NUMERIC(10,2),
            distance_fare NUMERIC(10,2),
            tip NUMERIC(10,2) DEFAULT 0,
            total_fare NUMERIC(10,2),
            currency VARCHAR(10) DEFAULT 'CUP',
            payment_method VARCHAR(50),
            equipaje BOOLEAN DEFAULT FALSE,
            mascota BOOLEAN DEFAULT FALSE,
            num_pasajes INTEGER DEFAULT 1,
            vehicle_type VARCHAR(20) DEFAULT 'basico',
            precio_estimado NUMERIC(10,2),
            -- TRUE cuando el cron ya aviso de este viaje huerfano por Telegram.
            -- Se pone FALSE al crear el viaje; asi el mismo viaje no se repite
            -- en cada pasada del cron.
            alerta_enviada BOOLEAN NOT NULL DEFAULT FALSE,
            -- TRUE si el pasajero volvio a pedir un viaje que expiro. El
            -- recargo del 10 % se aplica al precio calculado en el servidor.
            is_retry BOOLEAN NOT NULL DEFAULT FALSE,
            -- Recargo por reintento ya en dinero (10 % del precio base). Se
            -- guarda aparte para que el cierre sea auditable.
            recargo_reintento NUMERIC(12,2) DEFAULT 0,
            request_address TEXT,
            dropoff_address TEXT
        );
    """

    migrate_trips_addresses = """
        ALTER TABLE trips
            ADD COLUMN IF NOT EXISTS request_address TEXT,
            ADD COLUMN IF NOT EXISTS dropoff_address TEXT;
    """

    # Descuentos aplicados al viaje y comision que corresponde sin ellos. Se
    # guardan para que el reparto de dinero de cada viaje sea auditable.
    migrate_trips_promociones = """
        ALTER TABLE trips
            ADD COLUMN IF NOT EXISTS descuento_cliente NUMERIC(12,2) DEFAULT 0,
            -- Descuento del 10 % aplicado por el programa de referidos. Va
            -- aparte del de promocion porque no son acumulables y la comision
            -- cobrada debe poder auditarse despues.
            ADD COLUMN IF NOT EXISTS descuento_referido NUMERIC(12,2) DEFAULT 0,
            -- Descuento automatico del 10 % para clientes con 0 viajes. Va
            -- separado para poder auditarlo; quien lo absorbe lo decide la
            -- regla hibrida de comisiones.
            ADD COLUMN IF NOT EXISTS descuento_primer_viaje NUMERIC(12,2) DEFAULT 0,
            -- Descuento de la bonificacion al cliente (cada N viajes). Se
            -- mantiene separado de los otros descuentos para el recibo.
            ADD COLUMN IF NOT EXISTS descuento_bono_cliente NUMERIC(12,2) DEFAULT 0,
            -- Contrato tarifario congelado al iniciar el viaje; permite el
            -- cierre offline con el mismo precio definitivo que confirma el
            -- servidor al sincronizar.
            ADD COLUMN IF NOT EXISTS fare_contract JSONB,
            ADD COLUMN IF NOT EXISTS comision_nominal NUMERIC(12,2),
            ADD COLUMN IF NOT EXISTS hora_llegada TIMESTAMP,
            ADD COLUMN IF NOT EXISTS espera_secs INTEGER DEFAULT 0,
            ADD COLUMN IF NOT EXISTS excedente_espera_secs INTEGER DEFAULT 0,
            -- Que coeficiente se aplico a este viaje. Sin esto no hay forma de
            -- saber despues por que un viaje corto salio mas barato: el
            -- administrador puede haber cambiado los tramos entre la estimacion
            -- y el cobro, y sin guardar el valor la reclamacion no se puede
            -- responder. NULL en los viajes anteriores a esta columna.
            ADD COLUMN IF NOT EXISTS coeficiente_aplicado NUMERIC(6,4),
            -- Metodo de pago con el que se pidio el viaje: Efectivo, Billetera
            -- o Transferencia. Se guarda al crear para que el cierre cobre
            -- exactamente por la via elegida.
            ADD COLUMN IF NOT EXISTS payment_method VARCHAR(50) DEFAULT 'Efectivo',
            -- Recargo del 10% aplicado a los pagos por transferencia.
            ADD COLUMN IF NOT EXISTS recargo_transferencia NUMERIC(12,2) DEFAULT 0,
            -- Comision retenida en los pagos con billetera (0% en lanzamiento).
            ADD COLUMN IF NOT EXISTS comision_billetera NUMERIC(12,2) DEFAULT 0,
            -- Comision que realmente se desconto del Fondo. Puede ser menor
            -- que `comision_nominal` si el cliente pago solo parte del viaje;
            -- se guarda aparte para que el historial no tenga que adivinar.
            ADD COLUMN IF NOT EXISTS comision_cobrada NUMERIC(12,2),
            -- Marca de la alerta de viaje huerfano enviada al grupo de Telegram.
            ADD COLUMN IF NOT EXISTS alerta_enviada BOOLEAN NOT NULL DEFAULT FALSE,
            -- Recargo por reintento: el viaje nuevo de un pasajero cuyo viaje
            -- anterior expiro se cobra un 10 % mas.
            ADD COLUMN IF NOT EXISTS is_retry BOOLEAN NOT NULL DEFAULT FALSE,
            -- Lo que se sumo al precio por ser un reintento, ya en dinero.
            ADD COLUMN IF NOT EXISTS recargo_reintento NUMERIC(12,2) DEFAULT 0,
            -- Monto realmente cobrado al cliente. En efectivo y transferencia es
            -- el total del viaje; en billetera puede ser menor si el saldo era
            -- insuficiente. Se guarda aparte para que el cierre muestre lo que
            -- realmente se debito.
            ADD COLUMN IF NOT EXISTS monto_cobrado NUMERIC(12,2) DEFAULT 0,
            -- Campana "Sabado de RapiTaxi": cuanto del viaje pago el saldo
            -- promocional, cuanto en efectivo y el bono extra del chofer. Se
            -- guardan por viaje para que el recibo y la auditoria no dependan
            -- de la configuracion vigente en el momento de consultarlos.
            ADD COLUMN IF NOT EXISTS saldo_promocional_usado NUMERIC(12,2) DEFAULT 0,
            ADD COLUMN IF NOT EXISTS efectivo_cliente NUMERIC(12,2) DEFAULT 0,
            ADD COLUMN IF NOT EXISTS bono_chofer_campana NUMERIC(12,2) DEFAULT 0,
            ADD COLUMN IF NOT EXISTS campana_promocional BOOLEAN NOT NULL DEFAULT FALSE,
            -- Origen de la distancia facturada: recorrida_app (GPS del chofer),
            -- recorrida_traccar (histórico del dispositivo) o estimada (OSRM).
            ADD COLUMN IF NOT EXISTS distance_source VARCHAR(24);
    """

    create_transactions_table = """
        CREATE TABLE IF NOT EXISTS transactions (
            id SERIAL PRIMARY KEY,
            transaction_id VARCHAR(50) UNIQUE NOT NULL DEFAULT gen_random_uuid()::text,
            trip_id VARCHAR(50) REFERENCES trips(trip_id),
            user_id VARCHAR(50),
            user_type VARCHAR(20),
            amount NUMERIC(10,2),
            transaction_type VARCHAR(50),
            payment_gateway VARCHAR(50),
            gateway_reference VARCHAR(100),
            status VARCHAR(20) DEFAULT 'pending',
            created_at TIMESTAMP DEFAULT NOW()
        );
    """

    create_driver_payouts_table = """
        CREATE TABLE IF NOT EXISTS driver_payouts (
    id SERIAL PRIMARY KEY,
    payout_id VARCHAR(50) UNIQUE NOT NULL DEFAULT gen_random_uuid()::text,
    driver_id VARCHAR(50) NOT NULL,
    period_start DATE NOT NULL,
    period_end DATE NOT NULL,
    total_earnings NUMERIC(12,2) NOT NULL,
    commission NUMERIC(12,2) NOT NULL,
    net_amount NUMERIC(12,2) NOT NULL,
    status VARCHAR(20) DEFAULT 'pending',
    paid_at TIMESTAMP,
    created_at TIMESTAMP DEFAULT NOW()
        );
    """
    create_tariffs_table = """
        CREATE TABLE IF NOT EXISTS tariffs (
    tariff_id SERIAL PRIMARY KEY,
    vehicle_type VARCHAR(20) UNIQUE NOT NULL,  -- moto, triciclo, basico, confort
    base_fare DECIMAL(10,2) NOT NULL,
    price_per_km DECIMAL(10,2) NOT NULL,
    price_per_minute DECIMAL(10,2) NOT NULL,
    max_passengers INT NOT NULL DEFAULT 4,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW()
);
    """
    create_daily_trip_metrics_table = """
    CREATE TABLE IF NOT EXISTS daily_trip_metrics(
        dia DATE PRIMARY KEY,
        viajes_completados INTEGER NOT NULL DEFAULT 0,
        facturado NUMERIC(12,2) NOT NULL DEFAULT 0,
        ticket_promedio NUMERIC(12,2) NOT NULL DEFAULT 0,
        choferes_activos INTEGER NOT NULL DEFAULT 0,
        clientes_activos INTEGER NOT NULL DEFAULT 0,
        actualizado_en TIMESTAMPTZ NOT NULL DEFAULT NOW()
    );
    """

    create_time_pricing_rules = """
    CREATE TABLE IF NOT EXISTS time_pricing_rules (
    id SERIAL PRIMARY KEY,
    vehicle_type VARCHAR(20) NOT NULL,
    start_time TIME NOT NULL,
    end_time TIME NOT NULL,
    base_fare_multiplier NUMERIC(5,2) DEFAULT 1.0,
    price_per_km_multiplier NUMERIC(5,2) DEFAULT 1.0,
    price_per_minute_multiplier NUMERIC(5,2) DEFAULT 1.0,
    description TEXT,
    created_at TIMESTAMPTZ DEFAULT NOW()
);
    """

    # Indices para rendimiento
    create_indexes = """
    CREATE INDEX IF NOT EXISTS idx_trips_completed_at
        ON trips (completed_at) WHERE status = 'completed';
    CREATE INDEX IF NOT EXISTS idx_trips_driver_status
        ON trips (driver_id, status);
    CREATE INDEX IF NOT EXISTS idx_trips_client
        ON trips (client_id, requested_at DESC);
    CREATE INDEX IF NOT EXISTS idx_trips_status_requested
        ON trips (status, requested_at);
    -- El cron de huerfanos busca exactamente este subconjunto cada minuto.
    CREATE INDEX IF NOT EXISTS idx_trips_huerfanos
        ON trips (requested_at)
        WHERE status = 'requested' AND driver_id IS NULL
          AND alerta_enviada = FALSE;
    CREATE INDEX IF NOT EXISTS idx_transactions_trip_id
        ON transactions (trip_id);
    CREATE INDEX IF NOT EXISTS idx_transactions_user
        ON transactions (user_id, user_type);
    """

    # Lista de sentencias a ejecutar (en orden, respetando dependencias)
    sql_statements = [
        create_pgcrypto,
        create_postgis,
        create_trips_table,
        migrate_trips_addresses,
        migrate_trips_promociones,
        create_transactions_table,
        create_driver_payouts_table,
        create_tariffs_table,
        create_daily_trip_metrics_table,
        create_time_pricing_rules,
        create_indexes,
    ]

    with get_connection() as conn:
        cur = conn.cursor()
        try:
            for stmt in sql_statements:
                cur.execute(stmt)
                print("[OK] Sentencia ejecutada correctamente.")
            conn.commit()
            print("[OK] Todas las tablas e indices estan listos.")
        except Exception as e:
            conn.rollback()
            print(f"[X] Error al crear las tablas. Se ha hecho rollback.")
            print(f"   Detalle: {e}")
            raise
        finally:
            cur.close()

# ===================== Tarifas ===================
def _resolve_vehicle_type(value: Optional[str]) -> Optional[str]:
    """Devuelve el tipo de vehiculo tal como esta guardado en `tariffs`.

    El frontend envia 'basico' (normalizado, sin acentos) pero las tarifas
    ahora se guardan como 'básico' con tilde. Esta funcion devuelve el valor
    canonico de la base para que los matchs SQL (exactos) encuentren la fila.
    """
    wanted = _normalize_vehicle_type(value)
    if not wanted:
        return None
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute("SELECT vehicle_type FROM tariffs")
        for row in cur.fetchall():
            if _normalize_vehicle_type(row["vehicle_type"]) == wanted:
                cur.close()
                return row["vehicle_type"]
        cur.close()
    return None

def get_tariff(vehicle_type: str) -> Optional[dict]:
    """Obtiene la tarifa vigente para un tipo de vehiculo."""
    canonico = _resolve_vehicle_type(vehicle_type)
    if not canonico:
        return None
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            "SELECT * FROM tariffs WHERE vehicle_type = %s",
            (canonico,)
        )
        row = cur.fetchone()
        cur.close()
        return dict(row) if row else None

def get_all_tariffs() -> list[dict]:
    """Obtiene todas las tarifas configuradas."""
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute("SELECT * FROM tariffs ORDER BY base_fare ASC")
        rows = [dict(r) for r in cur.fetchall()]
        cur.close()
        return rows

def update_tariff(
    vehicle_type: str,
    base_fare: Optional[Decimal] = None,
    price_per_km: Optional[Decimal] = None,
    price_per_minute: Optional[Decimal] = None,
    max_passengers: Optional[int] = None,
) -> bool:
    """Actualiza una tarifa existente."""
    with get_connection() as conn:
        cur = conn.cursor()

        updates = []
        params = []

        if base_fare is not None:
            updates.append("base_fare = %s")
            params.append(base_fare)
        if price_per_km is not None:
            updates.append("price_per_km = %s")
            params.append(price_per_km)
        if price_per_minute is not None:
            updates.append("price_per_minute = %s")
            params.append(price_per_minute)
        if max_passengers is not None:
            updates.append("max_passengers = %s")
            params.append(max_passengers)

        if not updates:
            return False

        canonic = _resolve_vehicle_type(vehicle_type)
        if not canonic:
            return False

        updates.append("updated_at = NOW()")
        params.append(canonic)

        cur.execute(
            f"UPDATE tariffs SET {', '.join(updates)} WHERE vehicle_type = %s",
            params
        )
        affected = cur.rowcount
        conn.commit()
        cur.close()
        return affected > 0

def get_applicable_time_rule(vehicle_type: str, current_time: datetime) -> Optional[dict]:
    """Retorna la regla horaria que aplica segun la hora actual, o None si no hay ninguna."""
    canonico = _resolve_vehicle_type(vehicle_type)
    if not canonico:
        return None
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        # Manejar cruce de medianoche (start_time > end_time)
        cur.execute("""
            SELECT * FROM time_pricing_rules
            WHERE vehicle_type = %s
              AND (
                (start_time < end_time AND %s::time BETWEEN start_time AND end_time)
                OR
                (start_time > end_time AND (%s::time >= start_time OR %s::time <= end_time))
              )
            ORDER BY start_time
            LIMIT 1
        """, (canonico, current_time, current_time, current_time))
        row = cur.fetchone()
        cur.close()
        return dict(row) if row else None

def _hora_cuba() -> datetime:
    """Ahora en hora de Cuba, NAIVE.

    Las ventanas de `time_pricing_rules` (p.ej. 20:00-06:00 nocturno) estan
    escritas en hora LOCAL del pais. Antes se pasaba `datetime.now(timezone.utc)`
    y el cruce quedaba corrido 4 horas: el nocturno aplicaba de 16:00 a 02:00 y
    el diurno hacia lo contrario. Con `tiempo_cuba` (desfase fijo CUBA_UTC_OFFSET)
    la regla coincide con el reloj del chofer.
    """
    return ahora_cuba().replace(tzinfo=None)


def _price_breakdown(distance_km: float, vehicle_type: str, pickup_lat=None, pickup_lng=None, dropoff_lat=None, dropoff_lng=None) -> dict:
    """Calcula los componentes de tarifa usando la tarifa vigente y la regla horaria.

    Fórmula exacta:
        Precio_Final = Tarifa_Base + (Distancia_Km * Precio_Km_Aplicable * Coeficiente_Distancia) + (Tiempo_Total_Minutos * Precio_Por_Minuto)

    Precio_Km_Aplicable: zona especial si el DESTINO cae dentro del polígono (1000/1200) o precio estándar.
    Tiempo_Total_Minutos incluye tiempo de viaje + excedente de espera (se calcula en complete_trip).
    """
    tariff = get_tariff(vehicle_type)
    if not tariff:
        raise ValueError(f"No hay tarifa configurada para: {vehicle_type}")
    AVG_SPEED_KMH = 30
    estimated_time_min = (distance_km / AVG_SPEED_KMH) * 60
    base_fare = float(tariff["base_fare"])
    price_per_km = float(tariff["price_per_km"])
    price_per_minute = float(tariff["price_per_minute"])
    time_rule = get_applicable_time_rule(vehicle_type, _hora_cuba())
    if time_rule:
        base_fare *= float(time_rule["base_fare_multiplier"])
        price_per_km *= float(time_rule["price_per_km_multiplier"])
        price_per_minute *= float(time_rule["price_per_minute_multiplier"])

    try:
        promo = leer_promocion()
        # Precio por minuto desde configuración global (promociones id=1)
        ppm = promo.get("precio_por_minuto")
        if ppm is not None:
            price_per_minute = float(ppm)
            if time_rule:
                price_per_minute = price_per_minute * float(time_rule["price_per_minute_multiplier"])
    except Exception:
        promo = {}

    coeficiente = coeficiente_por_distancia(distance_km, promo)

    # Precio por km ESPECIAL si el DESTINO o la RECOGIDA caen dentro del
    # polígono (viajes al aeropuerto y desde el aeropuerto). Antes solo se
    # miraba el destino: quien despegaba desde la terminal pagaba tarifa
    # normal, justo la mitad de los casos que el aeropuerto genera.
    precio_km_aplicable, lado_zona = _zona_especial_precio(
        promo, vehicle_type,
        dropoff_lat=dropoff_lat, dropoff_lng=dropoff_lng,
        pickup_lat=pickup_lat, pickup_lng=pickup_lng,
    )
    if precio_km_aplicable is not None:
        price_per_km = float(precio_km_aplicable)
        # La zona especial (aeropuerto) se cobra SIN el descuento del
        # coeficiente: coeficiente 1.0 siempre, sea recogida o destino. Sin
        # esto, un viaje corto al aeropuerto salia con el tramo corto (x0.5)
        # y el cobro ni siquiera reflejaba la tabla de la zona.
        coeficiente = 1.0

    # Demanda dinamica por municipio (La Habana). El multiplicador SOLO
    # entra en la tarifa base: km, tiempo, coeficiente, recargos y
    # descuentos siguen exactamente igual. Fuera de los 15 municipios (o si
    # la capa de zonas falla) vale 1.00 y la formula queda como siempre.
    surge_multiplier = 1.0
    surge_zone_id = None
    if pickup_lat is not None and pickup_lng is not None:
        try:
            surge_multiplier, surge_zone_id = multiplicador_zona_origen(
                float(pickup_lat), float(pickup_lng))
        except Exception:
            logger.exception("No se pudo resolver el multiplicador de zona")
            surge_multiplier, surge_zone_id = 1.0, None
    base_fare *= float(surge_multiplier)

    distance_fare = distance_km * price_per_km * float(coeficiente)
    distance_fare_sin_coeficiente = distance_km * price_per_km
    time_fare = estimated_time_min * price_per_minute
    precio_final = base_fare + distance_fare + time_fare
    return {
        "distance_km": round(distance_km, 2),
        "estimated_time_min": round(estimated_time_min, 1),
        "base_fare": round(base_fare, 2),
        "tarifa_base": round(base_fare, 2),
        "coeficiente": float(coeficiente),
        "coeficiente_distancia": float(coeficiente),
        "price_per_km": round(price_per_km, 4),
        "precio_km_aplicable": round(price_per_km, 4),
        "precio_por_minuto": round(price_per_minute, 4),
        "distance_fare": round(distance_fare, 2),
        "costo_distancia": round(distance_fare, 2),
        "distance_fare_sin_coeficiente": round(distance_fare_sin_coeficiente, 2),
        "ahorro_por_coeficiente": round(distance_fare_sin_coeficiente - distance_fare, 2),
        "time_fare": round(time_fare, 2),
        "costo_tiempo": round(time_fare, 2),
        "precio_estimado": round(precio_final, 2),
        "precio_final": round(precio_final, 2),
        "vehicle_type": vehicle_type,
        "zona_especial_aplicada": precio_km_aplicable is not None,
        "zona_especial_lado": lado_zona,
        "surge_multiplier": float(surge_multiplier),
        "surge_zone_id": surge_zone_id,
    }


# Los minutos de cortesía valen 4 mientras la tabla de promociones no este
# disponible. Es el valor por defecto del enunciado y es preferible contestar
# con 4 que no contestar: pintar "esperando" sin el dato de la cortesía es
# misinformation, y 4 solo se usa si la base se caido.
_CORTESIA_POR_DEFECTO = 4


def _cortesia_minutos_actual() -> float:
    """Minutos de espera que regala la plataforma ahora mismo.

    Se lee aquí y no en cada sitio que la necesita porque la fila de
    configuracion se cambia en caliente desde el panel, y este valor se pinta en
    la app del chofer.
    """
    try:
        return float(leer_promocion()["tiempo_espera_cortesia_minutos"])
    except Exception:
        logger.warning("no se pudo leer la cortesía; se usa %s min",
                       _CORTESIA_POR_DEFECTO, exc_info=True)
        return float(_CORTESIA_POR_DEFECTO)

def calculate_estimated_price(distance_km: float, vehicle_type: str) -> float:
    return _price_breakdown(distance_km, vehicle_type)["precio_estimado"]


def _datos_cliente_descuento(client_id: Optional[str]) -> Optional[dict]:
    """Documento del cliente con sus contadores de descuento (una lectura)."""
    if not client_id:
        return None
    oid = to_mongo_id(client_id)
    if not oid:
        return None
    try:
        doc = cliente_coleccion.find_one({"_id": oid})
        # Un cliente que se registro durante la campana (o que estaba con la
        # app abierta cuando se lanzo) recibe aqui la campana activa antes de
        # cotizar, para que su saldo promocional y el bono del chofer cuenten.
        if doc:
            aplicar_campana_a_cliente(doc)
        return doc
    except Exception:
        logger.exception(
            "No se pudo leer el cliente %s para calcular descuentos", client_id)
        return None


def _bono_descuento_cliente_vigente(
    cliente_doc: Optional[dict],
    ahora: Optional[datetime] = None,
) -> Decimal:
    """Porcentaje (fraccion) del descuento de bonificacion al cliente, si sigue vigente.

    El cliente guarda `bono_descuento_porcentaje` al ganar la bonificacion y
    `bono_descuento_expira` (24 h UTC). Pasado ese plazo el descuento caduca y
    no se aplica. Devuelve Decimal(0) si no hay descuento activo.
    """
    if not cliente_doc:
        return Decimal("0")
    try:
        tasa = Decimal(str(cliente_doc.get("bono_descuento_porcentaje") or 0))
    except (TypeError, ValueError, ArithmeticError):
        return Decimal("0")
    if tasa <= 0:
        return Decimal("0")
    expira = cliente_doc.get("bono_descuento_expira")
    if expira is None:
        return Decimal("0")
    if isinstance(expira, str):
        try:
            expira = datetime.fromisoformat(expira.replace("Z", "+00:00"))
        except ValueError:
            return Decimal("0")
    if not isinstance(expira, datetime):
        return Decimal("0")
    if expira.tzinfo is not None:
        expira = expira.astimezone(timezone.utc).replace(tzinfo=None)
    referencia = ahora or datetime.now(timezone.utc).replace(tzinfo=None)
    if referencia.tzinfo is not None:
        referencia = referencia.astimezone(timezone.utc).replace(tzinfo=None)
    if expira <= referencia:
        return Decimal("0")
    if tasa > Decimal("1"):
        tasa = Decimal("1")
    return tasa


def calcular_descuentos_cotizacion(
    precio: float,
    cliente_doc: Optional[dict],
    promo: dict,
) -> dict:
    """Descuentos que aplicara `complete_trip`, calculados antes de cotizar.

    Reglas (identicas al cierre del viaje), UN solo descuento por viaje y en
    este orden de prioridad:
      1. Cliente nuevo: 10 % de primer viaje. Siempre gana.
      2. Descuento de bonificacion al cliente (24 h) si sigue vigente.
      3. 10 % por referido si le quedan `descuentos_disponibles`.
      4. Promocion comercial del panel, solo si no hay otro descuento.
    Nunca se suman. El descuento de bonificacion se toma de la comision como
    el descuento comercial; su porcentaje lo configura el panel.

    Asi el precio que ve el pasajero en la estimacion, el que se guarda al
    pedir el viaje y el que se cobra al cerrarlo son el mismo.
    """
    bruto = Decimal(str(precio)).quantize(CENT, rounding=ROUND_HALF_UP)
    es_primer_viaje = bool(cliente_doc) and int(
        cliente_doc.get("viajes_completados", 0) or 0) == 0
    referidos_activos = bool(promo.get("referidos_activos", True))
    disponibles = 0
    if cliente_doc and referidos_activos:
        try:
            disponibles = int(
                cliente_doc.get("descuentos_disponibles", 0) or 0)
        except (TypeError, ValueError):
            disponibles = 0

    descuento_primer = Decimal("0")
    descuento_promo = Decimal("0")
    descuento_referido = Decimal("0")
    descuento_bono = Decimal("0")
    tasa_bono = Decimal("0")

    if es_primer_viaje:
        descuento_primer = (
            bruto * PRIMER_VIAJE_DISCOUNT_RATE).quantize(
                CENT, rounding=ROUND_HALF_UP)
    else:
        tasa_bono = _bono_descuento_cliente_vigente(cliente_doc)
        if tasa_bono > 0:
            descuento_bono = (bruto * tasa_bono).quantize(
                CENT, rounding=ROUND_HALF_UP)
        elif referidos_activos and disponibles > 0:
            descuento_referido = (
                bruto * REFERRAL_DISCOUNT_RATE).quantize(
                    CENT, rounding=ROUND_HALF_UP)
        else:
            descuento_promo = calcular_descuento_cliente(bruto, promo)

    descuento_total = (
        descuento_primer + descuento_bono + descuento_promo
        + descuento_referido).quantize(CENT, rounding=ROUND_HALF_UP)
    final = (bruto - descuento_total).quantize(CENT, rounding=ROUND_HALF_UP)

    if descuento_primer > 0:
        porcentaje = float(PRIMER_VIAJE_DISCOUNT_RATE)
    elif descuento_bono > 0:
        porcentaje = float(tasa_bono)
    elif descuento_referido > 0:
        porcentaje = float(REFERRAL_DISCOUNT_RATE)
    elif descuento_promo > 0:
        porcentaje = float(promo.get("descuento_cliente_porcentaje") or 0)
    else:
        porcentaje = 0.0

    if descuento_primer > 0:
        tipo_descuento = "primer_viaje"
    elif descuento_bono > 0:
        tipo_descuento = "bono_cliente"
    elif descuento_referido > 0:
        tipo_descuento = "referido"
    elif descuento_promo > 0:
        tipo_descuento = "promocion"
    else:
        tipo_descuento = "ninguno"

    return {
        "precio_original": float(bruto),
        "precio_final": float(final),
        "descuento_total": float(descuento_total),
        "descuento_primer_viaje": float(descuento_primer),
        "descuento_bono_cliente": float(descuento_bono),
        "descuento_bono_cliente_aplicado": descuento_bono > 0,
        "descuento_cliente": float(descuento_promo),
        "descuento_referido": float(descuento_referido),
        "descuento_referido_aplicado": descuento_referido > 0,
        "descuento_aplicado": descuento_total > 0,
        "descuento_porcentaje": porcentaje,
        # Tipo del UNICO descuento aplicado, para que la app lo etiquete bien:
        # 'primer_viaje', 'bono_cliente', 'referido', 'promocion' o 'ninguno'.
        "tipo_descuento": tipo_descuento,
    }


def _wkt_point_lat_lng(valor) -> tuple:
    """Extrae ``(lat, lng)`` de un ``POINT(lng lat)`` de PostGIS.

    `get_trip` devuelve la geometria como WKT, no como Point de Shapely. Sin
    esta conversion la zona especial (aeropuerto) no se podia aplicar al
    precio provisional porque no habia coordenadas que mirar.
    """
    if not valor:
        return None, None
    hallado = re.search(
        r"POINT\s*\(\s*([-+]?\d+(?:\.\d+)?)\s+([-+]?\d+(?:\.\d+)?)\s*\)",
        str(valor), re.IGNORECASE)
    if not hallado:
        return None, None
    return float(hallado.group(2)), float(hallado.group(1))


def _segundos_de_trayecto(inicio: Optional[datetime],
                          ahora: Optional[datetime] = None) -> int:
    """Segundos transcurridos desde que arranco el viaje, nunca negativos.

    `inicio` sale de `started_at`, una columna TIMESTAMP **sin zona** que
    guarda UTC, asi que psycopg2 la devuelve *naive*: hay que volver a
    marcarla como UTC antes de restar.

    El "ahora" por defecto es el reloj **UTC real**. Antes `complete_trip`
    restaba `_hora_cuba()` (hora local de Cuba, naive) marcada como UTC, lo
    que daba -5 h y `max(0, ...)` lo dejaba en 0: el vale mostraba
    "Duracion 0m 0s" aunque el reloj en curso avanzara.
    """
    if inicio is None:
        return 0
    if getattr(inicio, "tzinfo", None) is None:
        inicio = inicio.replace(tzinfo=timezone.utc)
    ahora = ahora or datetime.now(timezone.utc)
    if getattr(ahora, "tzinfo", None) is None:
        ahora = ahora.replace(tzinfo=timezone.utc)
    return max(0, int((ahora - inicio).total_seconds()))


def _precio_en_curso(trip: dict, ahora: Optional[datetime] = None) -> dict:
    """Precio que se cobraria si el viaje se cerrara ahora (solo lectura).

    Es el mismo desglose que aplica `complete_trip`, pero sin escribir en la
    base: se sustituye el tiempo estimado de la cotizacion (30 km/h) por el
    tiempo real transcurrido desde `started_at` mas el excedente de espera.
    El chofer ve asi un precio PROVISIONAL mientras va en camino; el precio
    final definitivo lo sigue calculando el cierre.

    Nunca lanza: si falta algun dato o la configuracion cambia a medias, se
    devuelve el precio estimado guardado y el viaje sigue funcionando igual.
    """
    estimado = float(trip.get("precio_estimado") or trip.get("total_fare") or 0)
    resultado = {
        "tiempo_transcurrido_secs": 0,
        "tiempo_facturable_secs": 0,
        "espera_secs": 0,
        "excedente_espera_secs": 0,
        "precio_provisional": round(estimado, 2),
    }
    try:
        inicio = trip.get("started_at")
        # El respaldo a `requested_at` existe en `complete_trip` para viajes que
        # llegaron a 'in_progress' sin started_at. Antes de iniciar (por
        # ejemplo en 'driver_arrived') NO debe contarse ese tiempo como trayecto.
        if inicio is None and trip.get("status") == "in_progress":
            inicio = trip.get("requested_at")
        if inicio is None:
            return resultado
        # Se normaliza aqui tambien porque la espera de mas abajo resta
        # `inicio - llegada` en Python y necesita la zona puesta.
        if getattr(inicio, "tzinfo", None) is None:
            inicio = inicio.replace(tzinfo=timezone.utc)
        transcurrido = _segundos_de_trayecto(inicio, ahora)

        # Espera = inicio del viaje - llegada del chofer. Las dos columnas son
        # TIMESTAMP sin zona que guardan UTC, igual que en `complete_trip`.
        espera = 0
        llegada = trip.get("hora_llegada")
        if llegada is not None:
            if getattr(llegada, "tzinfo", None) is None:
                llegada = llegada.replace(tzinfo=timezone.utc)
            espera = max(0, int((inicio - llegada).total_seconds()))
        excedente, facturable = excedente_espera(
            espera, transcurrido, _cortesia_minutos_actual())

        tipo = _normalize_vehicle_type(trip.get("vehicle_type")) or "basico"
        lat_recogida, lng_recogida = _wkt_point_lat_lng(
            trip.get("pickup_location") or trip.get("request_location"))
        lat_destino, lng_destino = _wkt_point_lat_lng(
            trip.get("dropoff_location"))
        desglose = _price_breakdown(
            float(trip.get("distance_km") or 0), tipo,
            lat_recogida, lng_recogida, lat_destino, lng_destino)

        # La cotizacion guardada ya trae descuentos, reintento y recargo por
        # transferencia. Se recalcula desde cero para que el nuevo tiempo
        # tambien reciba esas mismas reglas, igual que al cerrar.
        sin_tiempo = (float(desglose["precio_estimado"])
                      - float(desglose["time_fare"]))
        tiempo_real = (facturable / 60.0) * float(
            desglose["price_per_minute"])
        bruto = round(sin_tiempo + tiempo_real, 2)

        recargo_reintento = Decimal("0")
        if trip.get("is_retry"):
            recargo_reintento = (
                Decimal(str(bruto))
                * Decimal(str(RETRY_SURCHARGE_RATE))).quantize(
                    CENT, rounding=ROUND_HALF_UP)
        con_reintento = float(
            (Decimal(str(bruto)) + recargo_reintento).quantize(
                CENT, rounding=ROUND_HALF_UP))

        promo = leer_promocion()
        cliente_doc = _datos_cliente_descuento(trip.get("client_id"))
        descuentos = calcular_descuentos_cotizacion(
            con_reintento, cliente_doc, promo)
        neto = float(descuentos["precio_final"])

        try:
            metodo = _normalizar_metodo_pago(trip.get("payment_method"))
        except Exception:
            metodo = "Efectivo"
        recargo_transferencia = 0.0
        if metodo == "Transferencia":
            recargo_transferencia = float(
                (Decimal(str(neto))
                 * Decimal(str(promo["recargo_transferencia"]))).quantize(
                    CENT, rounding=ROUND_HALF_UP))

        resultado.update({
            "tiempo_transcurrido_secs": transcurrido,
            "tiempo_facturable_secs": facturable,
            "espera_secs": espera,
            "excedente_espera_secs": excedente,
            "precio_provisional": round(neto + recargo_transferencia, 2),
        })
    except Exception:
        logger.warning(
            "no se pudo calcular el precio provisional del viaje %s",
            trip.get("trip_id"), exc_info=True)
    return resultado


def _promo_desde_contrato(datos: Optional[dict]) -> dict:
    """Reconstruye el dict de promocion congelado en `fare_contract`."""
    p = dict(datos or {})
    decimales = (
        "comision_porcentaje", "comision_billetera", "recargo_transferencia",
        "descuento_cliente_porcentaje", "coef_corto_km", "coef_corto_valor",
        "coef_medio_km", "coef_medio_valor", "coef_largo_valor",
        "promo_tope_corto", "promo_tope_medio", "promo_tope_largo",
        "tiempo_espera_cortesia_minutos", "precio_por_minuto",
        "precio_km_zona_basico", "precio_km_zona_confort",
        "precio_km_zona_triciclo", "precio_km_zona_moto",
    )
    for k in decimales:
        if k in p and p[k] is not None:
            try:
                p[k] = Decimal(str(p[k]))
            except Exception:
                pass
    p["descuento_aplicando"] = bool(p.get("descuento_aplicando", False))
    p["descuento_cliente_activo"] = bool(p.get("descuento_cliente_activo", False))
    p["referidos_activos"] = bool(p.get("referidos_activos", True))
    p["zona_especial_activa"] = bool(p.get("zona_especial_activa", True))
    return p


def _cliente_desde_contrato(live_doc: Optional[dict],
                            snapshot: Optional[dict]) -> Optional[dict]:
    """Documento de cliente con los campos congelados del contrato.

    Se conserva `_id` y los campos actuales para las actualizaciones; solo los
    datos que afectan al precio (Fondo, saldos, descuentos, campana) salen del
    snapshot del inicio del viaje.
    """
    if not live_doc and not snapshot:
        return live_doc
    base = dict(live_doc or {})
    if snapshot:
        base.update(snapshot)
    return base


def _construir_contrato_tarifario(trip_id: str) -> Optional[dict]:
    """Foto congelada de tarifas/reglas/saldos para cerrar el viaje sin red.

    El movil del chofer la recibe en `GET /trips/{id}` y calcula con ella el
    recibo definitivo; al sincronizar, `complete_trip` usa los mismos valores
    para que el precio mostrado y el cobrado coincidan.
    """
    try:
        with get_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            cur.execute(
                """
                SELECT t.*,
                       ST_Y(COALESCE(pickup_location, request_location)::geometry) AS _pickup_lat,
                       ST_X(COALESCE(pickup_location, request_location)::geometry) AS _pickup_lng,
                       ST_Y(dropoff_location::geometry) AS _dropoff_lat,
                       ST_X(dropoff_location::geometry) AS _dropoff_lng
                  FROM trips t WHERE t.trip_id = %s
                """,
                (trip_id,),
            )
            trip = cur.fetchone()
            cur.close()
        if not trip:
            return None
        driver = chofer_coleccion.find_one(
            {"_id": to_mongo_id(trip.get("driver_id") or "")})
        if not driver:
            return None
        vehicle_type = _driver_vehicle_type(driver) or "basico"
        tariff = get_tariff(vehicle_type)
        if not tariff:
            return None
        promo = leer_promocion()
        time_rule = get_applicable_time_rule(vehicle_type, _hora_cuba())
        base_fare = float(tariff["base_fare"])
        price_per_km = float(tariff["price_per_km"])
        price_per_minute = float(tariff["price_per_minute"])
        applied_rule_desc = None
        if time_rule:
            base_fare *= float(time_rule["base_fare_multiplier"])
            price_per_km *= float(time_rule["price_per_km_multiplier"])
            price_per_minute *= float(time_rule["price_per_minute_multiplier"])
            applied_rule_desc = time_rule.get("description")
        ppm = promo.get("precio_por_minuto")
        if ppm is not None:
            price_per_minute = float(ppm)
            if time_rule:
                price_per_minute *= float(
                    time_rule["price_per_minute_multiplier"])
        try:
            surge = float(trip.get("surge_multiplier_applied") or 1.0)
        except (TypeError, ValueError):
            surge = 1.0
        base_fare *= surge

        pickup_lat = trip.get("_pickup_lat")
        pickup_lng = trip.get("_pickup_lng")
        dropoff_lat = trip.get("_dropoff_lat")
        dropoff_lng = trip.get("_dropoff_lng")
        zona_precio = _zona_especial_precio(
            promo, vehicle_type,
            dropoff_lat=(float(dropoff_lat) if dropoff_lat is not None else None),
            dropoff_lng=(float(dropoff_lng) if dropoff_lng is not None else None),
            pickup_lat=(float(pickup_lat) if pickup_lat is not None else None),
            pickup_lng=(float(pickup_lng) if pickup_lng is not None else None),
        )
        zona_aplicada = zona_precio is not None
        if zona_aplicada:
            price_per_km = float(zona_precio)

        cliente_doc = (cliente_coleccion.find_one(
            {"_id": to_mongo_id(trip.get("client_id") or "")})
            if trip.get("client_id") else None)
        if cliente_doc:
            try:
                aplicar_campana_a_cliente(cliente_doc)
            except Exception:
                pass
        cliente_snap = {}
        if cliente_doc:
            def _iso(v):
                try:
                    return v.isoformat() if isinstance(v, datetime) else (
                        str(v) if v is not None else None)
                except Exception:
                    return None
            cliente_snap = {
                "viajes_completados": int(
                    cliente_doc.get("viajes_completados") or 0),
                "descuentos_disponibles": int(
                    cliente_doc.get("descuentos_disponibles") or 0),
                "Fondo": float(cliente_doc.get("Fondo") or 0),
                "saldo_promocional": float(
                    cliente_doc.get("saldo_promocional") or 0),
                "fecha_expiracion_promocional": _iso(
                    cliente_doc.get("fecha_expiracion_promocional")),
                "monto_bono_chofer_campana": float(
                    cliente_doc.get("monto_bono_chofer_campana") or 0),
                "campana_suspendida": bool(
                    cliente_doc.get("campana_suspendida")),
                "bono_descuento_porcentaje": float(
                    cliente_doc.get("bono_descuento_porcentaje") or 0),
                "bono_descuento_expira": _iso(
                    cliente_doc.get("bono_descuento_expira")),
            }
        promo_snap = {}
        for k in (
            "comision_porcentaje", "comision_billetera",
            "recargo_transferencia", "descuento_cliente_activo",
            "descuento_cliente_porcentaje", "descuento_aplicando",
            "referidos_activos", "coef_corto_km", "coef_corto_valor",
            "coef_medio_km", "coef_medio_valor", "coef_largo_valor",
            "promo_tope_corto", "promo_tope_medio", "promo_tope_largo",
            "tiempo_espera_cortesia_minutos", "precio_por_minuto",
            "precio_km_zona_basico", "precio_km_zona_confort",
            "precio_km_zona_triciclo", "precio_km_zona_moto",
            "zona_especial_activa",
        ):
            if k in promo:
                v = promo[k]
                promo_snap[k] = str(v) if isinstance(v, Decimal) else v
        return {
            "version": 1,
            "creado_at": datetime.now(timezone.utc).isoformat(),
            "vehicle_type": vehicle_type,
            "base_fare": base_fare,
            "price_per_km": price_per_km,
            "price_per_minute": price_per_minute,
            "applied_rule": applied_rule_desc,
            "surge_multiplier": surge,
            "is_retry": bool(trip.get("is_retry")),
            "recargo_reintento_rate": (
                float(RETRY_SURCHARGE_RATE) if trip.get("is_retry") else 0.0),
            "payment_method": _normalizar_metodo_pago(
                trip.get("payment_method")),
            "cortesia_min": float(
                promo.get("tiempo_espera_cortesia_minutos") or 4.0),
            "coef_corto_km": float(promo.get("coef_corto_km") or 3.0),
            "coef_corto_valor": float(promo.get("coef_corto_valor") or 0.5),
            "coef_medio_km": float(promo.get("coef_medio_km") or 10.0),
            "coef_medio_valor": float(promo.get("coef_medio_valor") or 0.6),
            "coef_largo_valor": float(promo.get("coef_largo_valor") or 1.0),
            "zona_especial_aplicada": zona_aplicada,
            "zona_especial_precio_km": (
                float(price_per_km) if zona_aplicada else None),
            "promo": promo_snap,
            "cliente": cliente_snap,
        }
    except Exception:
        logger.exception("No se pudo construir contrato tarifario de %s",
                         trip_id)
        return None


def _guardar_contrato_tarifario(trip_id: str) -> Optional[dict]:
    contrato = _construir_contrato_tarifario(trip_id)
    if not contrato:
        return None
    try:
        with get_connection() as conn:
            cur = conn.cursor()
            cur.execute(
                "UPDATE trips SET fare_contract = %s::jsonb WHERE trip_id = %s",
                (json.dumps(contrato, ensure_ascii=False, default=str),
                 trip_id),
            )
            conn.commit()
            cur.close()
    except Exception:
        logger.exception("No se pudo guardar contrato tarifario de %s",
                         trip_id)
        return None
    return contrato


def _saldo_real_cliente(cliente_doc: Optional[dict]) -> Decimal:
    """Fondo real (recargado) del cliente, nunca negativo."""
    try:
        return Decimal(str(max(0.0, float((cliente_doc or {}).get("Fondo") or 0))))
    except Exception:
        return Decimal("0.00")


def calcular_pago_mixto(precio_final: float, cliente_doc: Optional[dict],
                        metodo_pago: str = "Efectivo",
                        distancia_km: Optional[float] = None,
                        promo: Optional[dict] = None) -> dict:
    """Desglose estricto del pago segun el metodo elegido por el cliente.

    Regla:
        1. El saldo promocional se aplica siempre primero, con un TOPE segun
           la distancia de la carrera (ver `factor_tope_saldo_promocional`):
           corta (<= coef_corto_km) cubre hasta 50 % del precio, media hasta
           80 % y larga hasta 100 %. Sin `distancia_km` no hay tope (1.00).
        2. El resto (`monto_excedente`) se cobra SOLO con `metodo_pago`:
           - Efectivo / Transferencia: no se toca el saldo real del cliente;
             el importe queda como cobro externo al chofer.
           - Billetera: se descuenta del saldo real; si no alcanza, el resto
             queda como excedente que se cobra en efectivo.
        3. `monto_billetera_chofer` es la parte virtual que se abona al chofer
           (promo + saldo real usado) mas el bono de campana.

    Antes se calculaba `min(precio, promo + saldo_real)` sin mirar el metodo,
    y un viaje en Efectivo terminaba debitando el Fondo del cliente ademas de
    cobrarse en mano (doble cobro).
    """
    precio = Decimal(str(precio_final)).quantize(CENT, rounding=ROUND_HALF_UP)
    promo_disp = saldo_promocional_vigente(cliente_doc)
    real_disp = _saldo_real_cliente(cliente_doc).quantize(
        CENT, rounding=ROUND_HALF_UP)
    metodo = _normalizar_metodo_pago(metodo_pago)

    # 1. La bolsa promocional manda siempre, sea cual sea el metodo, pero
    #    limitada al porcentaje del precio que permite el tramo de distancia.
    factor_tope = factor_tope_saldo_promocional(distancia_km, promo)
    tope_promo = (precio * factor_tope).quantize(CENT, rounding=ROUND_HALF_UP)
    promo_usado = min(promo_disp, tope_promo).quantize(
        CENT, rounding=ROUND_HALF_UP)
    resto = (precio - promo_usado).quantize(CENT, rounding=ROUND_HALF_UP)

    # 2. El resto solo puede salir del saldo real si el cliente paga con
    #    Billetera. Con Efectivo/Transferencia el saldo real no se toca.
    if metodo == "Billetera":
        real_usado = min(resto, real_disp).quantize(
            CENT, rounding=ROUND_HALF_UP)
        monto_excedente = (resto - real_usado).quantize(
            CENT, rounding=ROUND_HALF_UP)
        # Si el Fondo/promo no alcanzan, el resto se cobra en efectivo.
        metodo_excedente = "Efectivo" if monto_excedente > 0 else None
    else:
        real_usado = Decimal("0.00")
        monto_excedente = resto
        metodo_excedente = metodo if monto_excedente > 0 else None

    pago_billetera_total = (promo_usado + real_usado).quantize(
        CENT, rounding=ROUND_HALF_UP)

    bono = (bono_promocional(cliente_doc)
            if promo_usado > 0 else Decimal("0.00"))
    monto_billetera_chofer = (pago_billetera_total + bono).quantize(
        CENT, rounding=ROUND_HALF_UP)

    return {
        "precio_final": float(precio),
        "saldo_promocional_disponible": float(promo_disp),
        "saldo_real_disponible": float(real_disp),
        "pago_billetera_total": float(pago_billetera_total),
        "saldo_promocional_usado": float(promo_usado),
        "saldo_real_usado": float(real_usado),
        "monto_excedente": float(monto_excedente),
        "metodo_pago_excedente": metodo_excedente,
        "bono_chofer_campana": float(bono),
        "monto_billetera_chofer": float(monto_billetera_chofer),
        "campana_promocional": promo_usado > 0,
        "promo_tope_aplicado": float(factor_tope),
    }


def _calcular_reparto_viaje(*, trip: dict, total_fare: float,
                            precio_bruto, descuento_total,
                            payment_method: str, promo: dict,
                            capturado_cents: int = 0,
                            distancia_km: Optional[float] = None,
                            cliente_override: Optional[dict] = None) -> dict:
    """Reparto exacto del viaje, en `Decimal` y sin mover dinero.

    Se ejecuta **antes del COMMIT** para congelar los importes en el evento
    `trip.completed`. El worker no vuelve a calcular nada.

    Si Mongo no responde, no se aborta el cierre: se usa lo que PostgreSQL ya
    capturó y se deja la parte de Mongo para el reintento del worker. La
    diferencia queda visible en el cuadre.
    """
    total = Decimal(str(total_fare)).quantize(CENT, rounding=ROUND_HALF_UP)
    capturado = (Decimal(int(capturado_cents)) / 100).quantize(
        CENT, rounding=ROUND_HALF_UP)

    try:
        client_oid = to_mongo_id(trip.get("client_id") or "")
        cliente = (cliente_override if cliente_override is not None
                   else (cliente_coleccion.find_one({"_id": client_oid})
                         if client_oid else None))
        if cliente and cliente_override is None:
            # Con contrato congelado los datos del cliente (campana, saldo,
            # Fondo) son los del inicio del viaje: no se reaplica campana ni
            # se toca Mongo aqui.
            aplicar_campana_a_cliente(cliente)
        mixto = calcular_pago_mixto(
            total_fare, cliente, payment_method,
            distancia_km=distancia_km, promo=promo)
        promo_usado = Decimal(str(mixto["saldo_promocional_usado"])).quantize(
            CENT, rounding=ROUND_HALF_UP)
        saldo_real_usado = Decimal(str(mixto["saldo_real_usado"])).quantize(
            CENT, rounding=ROUND_HALF_UP)
        billetera_total = Decimal(str(mixto["pago_billetera_total"])).quantize(
            CENT, rounding=ROUND_HALF_UP)
        excedente = Decimal(str(mixto["monto_excedente"])).quantize(
            CENT, rounding=ROUND_HALF_UP)
        metodo_excedente = mixto.get("metodo_pago_excedente")
        bono = Decimal(str(mixto["bono_chofer_campana"])).quantize(
            CENT, rounding=ROUND_HALF_UP)
        chofer_credito = Decimal(
            str(mixto["monto_billetera_chofer"])).quantize(
                CENT, rounding=ROUND_HALF_UP)
    except Exception:
        logger.exception(
            "reparto: no se pudo leer el cliente %s en Mongo; se usa el "
            "importe capturado en PostgreSQL", trip.get("client_id"))
        # Sin Mongo no se puede separar promo de saldo real. Se asume que todo
        # lo capturado es saldo (nunca se regala promo) y el resto es
        # excedente que se cobra por fuera.
        billetera_total = min(total, capturado)
        promo_usado = Decimal("0.00")
        saldo_real_usado = billetera_total
        excedente = (total - billetera_total).quantize(
            CENT, rounding=ROUND_HALF_UP)
        metodo_excedente = (payment_method
                            if payment_method in ("Efectivo", "Transferencia")
                            else ("Efectivo" if excedente > 0 else None))
        bono = Decimal("0.00")
        chofer_credito = billetera_total

    # Comisión: misma regla que el camino histórico, pero calculada antes del
    # COMMIT. `incluir_actual=True` porque el viaje aún no está contado como
    # completado en PostgreSQL.
    driver_id = str(trip.get("driver_id") or "")
    if payment_method == "Billetera":
        tasa = Decimal(str(promo["comision_billetera"]))
        comision_info = {
            "rate": float(tasa),
            "label": _etiqueta_tasa(tasa),
            "discount_applied": False,
            "discount_date": datetime.now(CUBA_TZ).strftime("%Y-%m-%d"),
        }
    else:
        try:
            comision_info = resolve_commission(
                driver_id, promo["comision_porcentaje"], incluir_actual=True)
            tasa = Decimal(str(comision_info["rate"]))
        except Exception:
            logger.exception(
                "reparto: no se pudo resolver la comision del chofer %s; "
                "se usa la tasa base", driver_id)
            tasa = Decimal(str(promo["comision_porcentaje"]))
            comision_info = {
                "rate": float(tasa),
                "label": _etiqueta_tasa(tasa),
                "discount_applied": False,
                "discount_date": datetime.now(CUBA_TZ).strftime("%Y-%m-%d"),
            }

    comision_nominal, comision_cobrada = liquidar_comision(
        precio_bruto, total_fare, descuento_total, tasa)
    comision_valor = Decimal(str(comision_cobrada or 0)).quantize(
        CENT, rounding=ROUND_HALF_UP)
    chofer_neto = (chofer_credito - comision_valor).quantize(
        CENT, rounding=ROUND_HALF_UP)

    return {
        "total": total,
        "promo": promo_usado,
        "saldo": saldo_real_usado,
        "billetera": billetera_total,
        "excedente": excedente,
        "efectivo": (excedente if metodo_excedente == "Efectivo"
                     else Decimal("0.00")),
        "metodo_excedente": metodo_excedente,
        "bono": bono,
        "chofer_credito": chofer_credito,
        "comision": comision_valor,
        "comision_nominal": comision_nominal,
        "comision_info": comision_info,
        "comision_billetera": (comision_valor
                               if payment_method == "Billetera"
                               else Decimal("0.00")),
        "chofer_neto": chofer_neto,
    }


def desglose_campana_cotizacion(
    precio_final: float,
    precio_transferencia: float,
    cliente_doc: Optional[dict],
    distancia_km: Optional[float] = None,
    promo: Optional[dict] = None,
) -> dict:
    """Desglose por metodo de pago, con la regla estricta de cobro.

    La promo se aplica siempre primero, con el tope por distancia (corta
    50 %, media 80 %, larga 100 %). En Efectivo/Transferencia el resto es
    excedente externo y el saldo real no se toca; solo en Billetera se descuenta
    el Fondo real. Mantiene las claves historicas para la app del cliente y las
    que consume la del chofer (monto_billetera_chofer, monto_excedente,
    metodo_pago_excedente).
    """
    base = calcular_pago_mixto(
        precio_final, cliente_doc, "Efectivo",
        distancia_km=distancia_km, promo=promo)
    transf = calcular_pago_mixto(
        precio_transferencia, cliente_doc, "Transferencia",
        distancia_km=distancia_km, promo=promo)
    billetera = calcular_pago_mixto(
        precio_final, cliente_doc, "Billetera",
        distancia_km=distancia_km, promo=promo)

    # Compatibilidad cliente: campos "globales" alineados al caso Efectivo/Billetera
    # (precio sin recargo) y variantes de transferencia.
    return {
        # --- nuevos (para chofer / logica unificada) ---
        "saldo_real_disponible": base["saldo_real_disponible"],
        "pago_billetera_total": base["pago_billetera_total"],
        "pago_billetera_total_transferencia": transf["pago_billetera_total"],
        "saldo_real_usado": base["saldo_real_usado"],
        "saldo_real_usado_transferencia": transf["saldo_real_usado"],
        "monto_excedente": base["monto_excedente"],
        "monto_excedente_transferencia": transf["monto_excedente"],
        "metodo_pago_excedente": base["metodo_pago_excedente"],
        "metodo_pago_excedente_transferencia": transf["metodo_pago_excedente"],
        "monto_billetera_chofer": base["monto_billetera_chofer"],
        "monto_billetera_chofer_transferencia": transf["monto_billetera_chofer"],
        # --- compatibilidad existente ---
        "saldo_promocional_disponible": base["saldo_promocional_disponible"],
        "saldo_promocional_usado": base["saldo_promocional_usado"],
        "saldo_promocional_usado_transferencia": transf["saldo_promocional_usado"],
        "monto_restante": base["monto_excedente"],
        "monto_restante_transferencia": transf["monto_excedente"],
        "bono_chofer_campana": base["bono_chofer_campana"],
        "campana_promocional": base["campana_promocional"],
    }


def estimate_trip_price(
    request_lat: float,
    request_lng: float,
    dropoff_lat: float,
    dropoff_lng: float,
    vehicle_type: str = "basico",
    client_id: Optional[str] = None,
) -> dict:
    """Calcula la tarifa estimada sin crear el viaje (misma distancia y formula que create_trip)."""
    distance_km = distancia_por_calle_km(
        request_lat, request_lng, dropoff_lat, dropoff_lng)
    desglose = _price_breakdown(
        distance_km, vehicle_type, request_lat, request_lng,
        dropoff_lat, dropoff_lng)
    promo = leer_promocion()
    recargo_rate = float(promo["recargo_transferencia"])

    original = float(desglose["precio_estimado"])
    cliente_doc = _datos_cliente_descuento(client_id)
    descuentos = calcular_descuentos_cotizacion(original, cliente_doc, promo)
    final = descuentos["precio_final"]

    desglose["precio_original"] = descuentos["precio_original"]
    desglose["precio_final"] = final
    desglose["precio_final_con_descuento"] = final
    desglose["precio_estimado"] = final
    desglose["descuento_aplicado"] = descuentos["descuento_aplicado"]
    desglose["descuento_primer_viaje"] = descuentos["descuento_primer_viaje"]
    desglose["descuento_bono_cliente"] = descuentos.get(
        "descuento_bono_cliente", 0.0)
    desglose["descuento_bono_cliente_aplicado"] = descuentos.get(
        "descuento_bono_cliente_aplicado", False)
    desglose["descuento_cliente"] = descuentos["descuento_cliente"]
    desglose["descuento_referido"] = descuentos["descuento_referido"]
    desglose["descuento_referido_aplicado"] = descuentos[
        "descuento_referido_aplicado"]
    desglose["descuento_porcentaje"] = descuentos["descuento_porcentaje"]
    desglose["tipo_descuento"] = descuentos["tipo_descuento"]
    desglose["recargo_transferencia_porcentaje"] = recargo_rate
    precio_transferencia = round(final * (1 + recargo_rate), 2)
    desglose["precio_transferencia"] = precio_transferencia
    desglose.update(desglose_campana_cotizacion(
        final, precio_transferencia, cliente_doc,
        distancia_km=distance_km, promo=promo))
    desglose["comision_billetera_porcentaje"] = float(
        promo["comision_billetera"])
    return desglose


def estimate_all_vehicles(
    request_lat: float,
    request_lng: float,
    dropoff_lat: float,
    dropoff_lng: float,
    client_id: Optional[str] = None,
) -> dict:
    """Calcula precios para los 4 vehículos en una sola llamada.
    
    Reutiliza _price_breakdown (misma lógica que estimate_trip_price).
    Los precios CUP ya están actualizados en la BD por el cron diario.
    """
    distance_km = distancia_por_calle_km(
        request_lat, request_lng, dropoff_lat, dropoff_lng)
    
    # Velocidad promedio para ETA (km/h)
    AVG_SPEED_KMH = 30
    eta_minutes = round((distance_km / AVG_SPEED_KMH) * 60)
    eta_text = f"{eta_minutes} min"

    promo = leer_promocion()
    recargo_rate = float(promo["recargo_transferencia"])
    comision_billetera = float(promo["comision_billetera"])

    vehicles = []
    cliente_doc = _datos_cliente_descuento(client_id)
    descuento_global = Decimal("0")
    primer_viaje_global = Decimal("0")
    bono_cliente_global = Decimal("0")
    referido_global = Decimal("0")
    descuento_cliente_global = Decimal("0")
    porcentaje_global = 0.0
    tipo_descuento_global = "ninguno"
    campana_global: dict = {}
    for vehicle_type in ["moto", "triciclo", "basico", "confort"]:
        breakdown = _price_breakdown(distance_km, vehicle_type, request_lat, request_lng, dropoff_lat, dropoff_lng)
        original = float(breakdown["precio_estimado"])
        descuentos = calcular_descuentos_cotizacion(
            original, cliente_doc, promo)
        final = descuentos["precio_final"]
        descuento_global = max(
            descuento_global, Decimal(str(descuentos["descuento_total"])))
        primer_viaje_global = max(
            primer_viaje_global,
            Decimal(str(descuentos["descuento_primer_viaje"])))
        bono_cliente_global = max(
            bono_cliente_global,
            Decimal(str(descuentos.get("descuento_bono_cliente", 0))))
        referido_global = max(
            referido_global, Decimal(str(descuentos["descuento_referido"])))
        descuento_cliente_global = max(
            descuento_cliente_global,
            Decimal(str(descuentos["descuento_cliente"])))
        if (tipo_descuento_global == "ninguno"
                and descuentos["tipo_descuento"] != "ninguno"):
            tipo_descuento_global = descuentos["tipo_descuento"]
        if descuentos["descuento_aplicado"] and not porcentaje_global:
            porcentaje_global = float(descuentos["descuento_porcentaje"])
        precio_transferencia = round(final * (1 + recargo_rate), 2)
        campana = desglose_campana_cotizacion(
            final, precio_transferencia, cliente_doc,
            distancia_km=distance_km, promo=promo)
        if not campana_global:
            campana_global = dict(campana)
        vehicles.append({
            "vehicle_type": vehicle_type,
            "price": round(final, 2),
            "precio_original": descuentos["precio_original"],
            "precio_final": round(final, 2),
            "precio_final_con_descuento": round(final, 2),
            "descuento_aplicado": descuentos["descuento_aplicado"],
            "descuento_primer_viaje": descuentos["descuento_primer_viaje"],
            "descuento_bono_cliente": descuentos.get(
                "descuento_bono_cliente", 0.0),
            "descuento_bono_cliente_aplicado": descuentos.get(
                "descuento_bono_cliente_aplicado", False),
            "descuento_cliente": descuentos["descuento_cliente"],
            "descuento_referido": descuentos["descuento_referido"],
            "descuento_referido_aplicado": descuentos[
                "descuento_referido_aplicado"],
            "descuento_porcentaje": descuentos["descuento_porcentaje"],
            "tipo_descuento": descuentos["tipo_descuento"],
            "price_transferencia": precio_transferencia,
            **campana,
            "base_fare": breakdown["base_fare"],
            "distance_fare": breakdown["distance_fare"],
            "time_fare": breakdown["time_fare"],
            "coeficiente": breakdown["coeficiente"],
        })

    return {
        "distance_km": round(distance_km, 2),
        "eta_minutes": eta_minutes,
        "eta_text": eta_text,
        "payment_method": "Efectivo",
        "recargo_transferencia": recargo_rate,
        "comision_billetera": comision_billetera,
        "descuento_aplicado": descuento_global > 0,
        "descuento_referido_aplicado": referido_global > 0,
        "descuento_total": float(descuento_global),
        "descuento_primer_viaje": float(primer_viaje_global),
        "descuento_bono_cliente": float(bono_cliente_global),
        "descuento_bono_cliente_aplicado": bono_cliente_global > 0,
        "descuento_cliente": float(descuento_cliente_global),
        "descuento_referido": float(referido_global),
        "descuento_porcentaje": porcentaje_global,
        "tipo_descuento": tipo_descuento_global,
        "saldo_promocional_disponible": campana_global.get(
            "saldo_promocional_disponible", 0.0),
        "campana_promocional": campana_global.get(
            "campana_promocional", False),
        "bono_chofer_campana": campana_global.get(
            "bono_chofer_campana", 0.0),
        "vehicles": vehicles,
    }
# ===================== TRIPS =====================

# Recargo por reintento: cuando un viaje expira sin chofer y el pasajero pulsa
# "Volver a pedir", el precio calculado sube un 10 %. Lo aplica SIEMPRE el
# backend a partir del flag `is_retry`; el telefono nunca manda el precio.
RETRY_SURCHARGE_RATE = float(os.getenv("RETRY_SURCHARGE_RATE", "0.10"))

# Descuento del programa de referidos para el pasajero: 10 % del precio bruto.
# No es acumulable con una promocion activa (si `descuento_cliente` > 0 no se
# aplica). Se calcula con Decimal y se redondea a centimos.
REFERRAL_DISCOUNT_RATE = Decimal("0.10")

# Descuento automatico del 10 % para clientes con 0 viajes completados. No se
# acumula con promocion ni con referidos. Quien lo absorbe lo decide la regla
# hibrida de `liquidar_comision` (plataforma si la comision supera el
# descuento; chofer si la comision es cero o menor). No hay subsidio aparte.
PRIMER_VIAJE_DISCOUNT_RATE = Decimal("0.10")

def create_trip(
    client_id: str,
    request_lat: float,
    request_lng: float,
    dropoff_lat: float,
    dropoff_lng: float,
    driver_id: Optional[str] = None,  # Opcional: si no se proporciona, el viaje queda 'requested' sin chofer
    equipaje: bool = False,
    mascota: bool = False,
    vehicle_type: str = "basico",
    num_pasajes: int = 1,
    base_fare: Optional[float] = None,
    request_address: Optional[str] = None,
    dropoff_address: Optional[str] = None,
    payment_method: str = "Efectivo",
    is_retry: bool = False,
) -> dict:
    vehicle_type = _normalize_vehicle_type(vehicle_type) or "basico"
    payment_method = _normalizar_metodo_pago(payment_method)
    if not validate_client_exists(client_id):
        raise ValueError(f"Cliente no encontrado en MongoDB: {client_id}")
    # Solo validar conductor si se proporciono driver_id explicitamente
    if driver_id is not None and not validate_driver_exists(driver_id):
        raise ValueError(f"Conductor no encontrado en MongoDB: {driver_id}")

    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)

        try:
            # Distancia por calle (OSRM) para que el precio coincida con la ruta
            # que el pasajero ve en el mapa. Se guarda en el viaje para que el
            # cobro real use EXACTAMENTE esta misma distancia y no una distinta.
            distance_km = distancia_por_calle_km(
                request_lat, request_lng, dropoff_lat, dropoff_lng)

            # Precio IDENTICO al que ve el pasajero en la estimacion: misma
            # distancia por calle y MISMA funcion completa (`_price_breakdown`
            # con las dos coordenadas). Antes aqui se llamaba
            # `calculate_estimated_price` SIN coordenadas: la fila guardaba la
            # tarifa normal y la oferta que recibia el chofer tenia OTRO
            # precio que el desglose del pasajero (con zona especial el
            # salto era grosero). El chofer cobra lo que el cliente ve.
            breakdown = _price_breakdown(
                distance_km, vehicle_type,
                request_lat, request_lng, dropoff_lat, dropoff_lng)
            precio_base = breakdown["precio_estimado"]

            # Reintento: un viaje que expiro sin chofer y se vuelve a pedir
            # cuesta un 10 % mas sobre el precio calculado. Se aplica ANTES
            # del recargo por transferencia para que ambos se acumulen.
            recargo_reintento = 0.0
            if is_retry:
                recargo_reintento = float(
                    (Decimal(str(precio_base))
                     * Decimal(str(RETRY_SURCHARGE_RATE))).quantize(
                        CENT, rounding=ROUND_HALF_UP))
                precio_base = round(
                    float(precio_base) + recargo_reintento, 2)

            # Recargo por transferencia: SIEMPRE lo calcula el backend. El
            # 10% se configura en el panel; aqui solo se aplica.
            promo = leer_promocion()

            # Descuentos: los mismos que mostro la cotizacion y que aplicara el
            # cierre. `calcular_descuentos_cotizacion` respeta la precedencia
            # primer viaje > referido > promocion, con UN solo descuento por
            # viaje. Se calcula sobre la tarifa + recargo por reintento, sin
            # recargo de transferencia.
            cliente_doc = _datos_cliente_descuento(client_id)
            descuentos = calcular_descuentos_cotizacion(
                precio_base, cliente_doc, promo)
            descuento_total = Decimal(str(descuentos["descuento_total"]))
            if descuento_total > 0:
                precio_base = float(
                    (Decimal(str(precio_base)) - descuento_total)
                    .quantize(CENT, rounding=ROUND_HALF_UP))

            recargo = 0.0
            if payment_method == "Transferencia":
                recargo = float(
                    (Decimal(str(precio_base))
                     * Decimal(str(promo["recargo_transferencia"]))).quantize(
                        CENT, rounding=ROUND_HALF_UP))
            precio_estimado = round(float(precio_base) + recargo, 2)

            # La billetera NO exige saldo suficiente al pedir el viaje: si el
            # cliente elige Billetera y su saldo (promocional + Fondo) no
            # alcanza, el resto se cobra en efectivo al cerrar el viaje. Antes
            # se rechazaba el viaje con "Saldo insuficiente".

            # Si hay driver_id, el estado es 'accepted'; si no, queda 'requested' sin chofer
            initial_status = "accepted" if driver_id else "requested"

            # Congelamiento del multiplicador de demanda: el valor vigente de
            # la zona de origen se captura AQUI y no vuelve a leerse. Aunque
            # el admin edite la zona o el reciclaje automatico recalcule, el
            # precio de este viaje no cambia.
            surge_multiplier = float(breakdown.get("surge_multiplier") or 1.0)
            surge_zone_id = breakdown.get("surge_zone_id")

            cur.execute(
                """
                INSERT INTO trips (
                    client_id, driver_id, status, request_location, dropoff_location,
                    equipaje, mascota, num_pasajes, vehicle_type,
                    precio_estimado, base_fare, distance_km, request_address,
                    dropoff_address, payment_method, recargo_transferencia,
                    is_retry,
                    surge_multiplier_applied, surge_zone_id, surge_locked_at
                ) VALUES (
                    %s, %s, %s,
                    ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography,
                    ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography,
                    %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s,
                    %s, %s, NOW()
                )
                RETURNING trip_id;
                """,
                (
                    client_id, driver_id, initial_status,
                    request_lng, request_lat,
                    dropoff_lng, dropoff_lat,
                    equipaje, mascota, num_pasajes, vehicle_type,
                    precio_estimado, base_fare, round(distance_km, 3),
                    request_address, dropoff_address, payment_method, recargo,
                    is_retry,
                    surge_multiplier, surge_zone_id,
                ),
            )
            trip_id = cur.fetchone()["trip_id"]

            # --- Billetera: reserva de saldo en la MISMA transaccion ---
            # Si no hay saldo, SaldoInsuficiente revierte tambien el INSERT del
            # viaje: el cliente recibe 402 y no queda un viaje huerfano.
            if payment_method == "Billetera" and (
                    wallet_flags.WALLET_ENFORCE_HOLD
                    or wallet_flags.WALLET_DUAL_WRITE):
                try:
                    wallet_service.reservar_hold(
                        conn,
                        user_id=client_id,
                        trip_id=trip_id,
                        monto_cents=a_cents(precio_estimado),
                    )
                except SaldoInsuficiente as exc:
                    # Billetera con saldo insuficiente: se permite el viaje y
                    # el excedente se cobra en efectivo. Se reserva solo lo
                    # disponible (si hay algo) para no bloquear el pedido.
                    logger.info(
                        "Billetera: saldo insuficiente para reservar el viaje "
                        "%s completo (disponible %s cents); se reserva lo "
                        "disponible y el resto sera efectivo",
                        trip_id, exc.disponible_cents)
                    if exc.disponible_cents > 0:
                        try:
                            wallet_service.reservar_hold(
                                conn,
                                user_id=client_id,
                                trip_id=trip_id,
                                monto_cents=int(exc.disponible_cents),
                            )
                        except Exception:
                            logger.warning(
                                "Billetera: no se pudo reservar el saldo "
                                "parcial del viaje %s", trip_id,
                                exc_info=True)

            if wallet_flags.WALLET_DUAL_WRITE:
                encolar(
                    conn,
                    event_type="trip.created",
                    aggregate_type="trip",
                    aggregate_id=trip_id,
                    payload=evento_trip(
                        "trip.created",
                        trip_id=trip_id,
                        client_id=client_id,
                        driver_id=driver_id,
                        status=initial_status,
                        monto_cents=a_cents(precio_estimado),
                        payment_method=payment_method,
                    ),
                )

            conn.commit()

            return {
                "trip_id": trip_id,
                "driver_id": driver_id,
                "status": initial_status,
                "precio_estimado": precio_estimado,
                "precio_base_estimado": float(precio_base),
                "precio_original": descuentos["precio_original"],
                "precio_final_con_descuento": float(precio_base),
                "descuento_aplicado": descuentos["descuento_aplicado"],
                "descuento_primer_viaje": descuentos[
                    "descuento_primer_viaje"],
                "descuento_bono_cliente": descuentos.get(
                    "descuento_bono_cliente", 0.0),
                "descuento_bono_cliente_aplicado": descuentos.get(
                    "descuento_bono_cliente_aplicado", False),
                "descuento_referido": descuentos["descuento_referido"],
                "descuento_referido_aplicado": descuentos[
                    "descuento_referido_aplicado"],
                "recargo_transferencia": recargo,
                "recargo_reintento": recargo_reintento,
                "is_retry": is_retry,
                "payment_method": payment_method,
                "distance_km": round(distance_km, 2),
                "surge_multiplier": float(surge_multiplier),
                "surge_zone_id": surge_zone_id,
                "equipaje": equipaje,
                "mascota": mascota,
                "num_pasajes": num_pasajes,
                "vehicle_type": vehicle_type,
            }
        except Exception as e:
            conn.rollback()
            raise e
        finally:
            cur.close()


def _con_descuento_aplicado(row: dict) -> dict:
    """Agrega `descuento_aplicado` al viaje segun los descuentos guardados."""
    total = (float(row.get("descuento_cliente") or 0)
             + float(row.get("descuento_bono_cliente") or 0)
             + float(row.get("descuento_referido") or 0)
             + float(row.get("descuento_primer_viaje") or 0))
    row["descuento_aplicado"] = total > 0
    return row


def get_trip(trip_id: str) -> Optional[dict]:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            """
            SELECT
                trip_id, client_id, driver_id, status,
                ST_AsText(request_location) as request_location,
                ST_AsText(pickup_location) as pickup_location,
                ST_AsText(dropoff_location) as dropoff_location,
                requested_at, started_at, completed_at, created_at,
                hora_llegada, espera_secs, excedente_espera_secs,
                coeficiente_aplicado,
                GREATEST(0, COALESCE(EXTRACT(EPOCH FROM (
                    COALESCE(started_at, NOW()) - hora_llegada)), 0))::int
                    AS espera_segundos,
                distance_km, duration_secs,
                base_fare, distance_fare, tip, total_fare,
                currency, payment_method,
                descuento_cliente, descuento_bono_cliente,
                descuento_referido, descuento_primer_viaje,
                fare_contract,
                comision_nominal,
                comision_cobrada, recargo_transferencia, recargo_reintento,
                comision_billetera, monto_cobrado,
                saldo_promocional_usado, efectivo_cliente,
                bono_chofer_campana, campana_promocional,
                equipaje, mascota, num_pasajes, vehicle_type, precio_estimado,
                request_address, dropoff_address
            FROM trips WHERE trip_id = %s;
            """,
            (trip_id,),
        )
        row = cur.fetchone()
        cur.close()
        if row:
            row = _con_descuento_aplicado(dict(row))
        return row


def update_trip_status(trip_id: str, status: str) -> bool:
    valid_statuses = ["requested", "accepted", "driver_on_the_way", "driver_arrived", "in_progress", "completed", "cancelled"]
    if status not in valid_statuses:
        raise ValueError(f"Status invalido. Opciones validas: {valid_statuses}")

    with get_connection() as conn:
        cur = conn.cursor()

        extra = {}
        if status == "accepted":
            pass
        elif status == "driver_arrived":
            # Momento en que el chofer llega al punto de recogida. Es el origen
            # del reloj de espera: a partir de aqui el pasajero tiene gratis los
            # primeros minutos de cortesia y lo que pase de ahi se le paga al
            # chofer. Antes este estado no guardaba ninguna hora, y sin ella no
            # habia forma de saber cuanto espero el pasajero.
            extra["hora_llegada"] = datetime.now(timezone.utc)
        elif status == "in_progress":
            extra["started_at"] = datetime.now(timezone.utc)
        elif status == "completed":
            extra["completed_at"] = datetime.now(timezone.utc)
        elif status == "cancelled":
            extra["completed_at"] = datetime.now(timezone.utc)

        # Construir la clausula SET dinamicamente con todos los campos presentes
        set_clauses = ["status = %s"]
        params = [status]

        if "hora_llegada" in extra:
            # Sin esta rama el chofer marcaba "Llegué" y la hora se calculaba
            # pero NUNCA se guardaba: `espera_segundos` daba 0, el contador de
            # cortesia no aparecia y al cerrar no se cobraba la espera.
            set_clauses.append("hora_llegada = %s")
            params.append(extra["hora_llegada"])
        if "started_at" in extra:
            set_clauses.append("started_at = %s")
            params.append(extra["started_at"])
        if "completed_at" in extra:
            set_clauses.append("completed_at = %s")
            params.append(extra["completed_at"])

        params.append(trip_id)
        cur.execute(
            f"UPDATE trips SET {', '.join(set_clauses)} WHERE trip_id = %s",
            params
        )

        affected = cur.rowcount
        conn.commit()
        cur.close()
        return affected > 0


def set_pickup_location(trip_id: str, lat: float, lng: float) -> bool:
    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            "UPDATE trips SET pickup_location = ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography WHERE trip_id = %s",
            (lng, lat, trip_id),
        )
        affected = cur.rowcount
        conn.commit()
        cur.close()
        return affected > 0


def set_dropoff_location(trip_id: str, lat: float, lng: float) -> bool:
    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            "UPDATE trips SET dropoff_location = ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography WHERE trip_id = %s",
            (lng, lat, trip_id),
        )
        affected = cur.rowcount
        conn.commit()
        cur.close()
        return affected > 0

def daily_trip_metrics():
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        try:
            actualizar_daily_trip_metrics_table = """
            INSERT INTO daily_trip_metrics (
  dia, viajes_completados, facturado, ticket_promedio,
  choferes_activos, clientes_activos, actualizado_en
)
SELECT
  (completed_at + %s)::date AS dia,
  COUNT(*) AS viajes_completados,
  SUM(total_fare) AS facturado,
  AVG(total_fare) AS ticket_promedio,
  COUNT(DISTINCT driver_id) AS choferes_activos,
  COUNT(DISTINCT client_id) AS clientes_activos,
  NOW()
FROM trips
WHERE status = 'completed'
  AND completed_at >= %s
GROUP BY 1
ON CONFLICT (dia) DO UPDATE SET
  viajes_completados = EXCLUDED.viajes_completados,
  facturado          = EXCLUDED.facturado,
  ticket_promedio    = EXCLUDED.ticket_promedio,
  choferes_activos   = EXCLUDED.choferes_activos,
  clientes_activos   = EXCLUDED.clientes_activos,
  actualizado_en     = NOW();
            """
            desde = fecha_cuba() - timedelta(days=2)
            inicio, _ = rango_dia_utc(desde)
            cur.execute(
                actualizar_daily_trip_metrics_table,
                (timedelta(hours=offset_cuba()), inicio),
            )
            conn.commit()
        except Exception as e:
            conn.rollback()
            logger.exception("Error actualizando daily_trip_metrics: %s", e)
            raise e
        finally:
            cur.close()

def complete_trip(trip_id: str, dropoff_lat: float, dropoff_lng: float,
                  tip: float = 0.0,
                  traveled_km: Optional[float] = None,
                  completed_at: Optional[datetime] = None,
                  idempotency_key: Optional[str] = None) -> dict:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)

        try:
            # 1. Obtener el viaje actual
            cur.execute("SELECT * FROM trips WHERE trip_id = %s FOR UPDATE", (trip_id,))
            trip = cur.fetchone()
            if not trip:
                raise ValueError("Viaje no encontrado")
            if trip["status"] != "in_progress":
                raise ValueError("El viaje no está en curso")

            # 2. Obtener el conductor desde MongoDB usando _id (coherente con el resto del codigo)
            driver = chofer_coleccion.find_one({"_id": to_mongo_id(trip["driver_id"])})
            if not driver:
                raise ValueError("Conductor no encontrado")
            vehicle_type = _driver_vehicle_type(driver) or "basico"

            # 3. Obtener tarifas desde PostgreSQL
            tariff = get_tariff(vehicle_type)
            if not tariff:
                raise ValueError(f"No hay tarifa configurada para: {vehicle_type}")

            # 4. Obtener regla horaria activa segun la hora de CUBA. Las
            #    ventanas (20:00-06:00 nocturno, 06:00-20:00 diurno) son horas
            #    locales del pais: evaluarlas contra el reloj UTC corria el
            #    nocturno cuatro horas antes.
            ahora_cuba_local = _hora_cuba()
            time_rule = get_applicable_time_rule(vehicle_type, ahora_cuba_local)

            # La hora que SE GUARDA en `completed_at` es UTC, igual que la de
            # `started_at`. Antes se guardaba la hora local de Cuba y el
            # serializador le anadia la zona para mostrarla en Cuba: salia 5 h
            # atras en el historial. Se toma un solo instante para la duracion
            # y el cierre.
            now = datetime.now(timezone.utc)
            # Cierre offline: la app envia la hora real de cierre. Se valida
            # contra el inicio y contra la hora del servidor; nunca se acepta
            # una fecha futura ni anterior al inicio del viaje.
            contrato_tarifa = trip.get("fare_contract")
            if not isinstance(contrato_tarifa, dict):
                contrato_tarifa = None
            if completed_at is not None:
                try:
                    propuesta = completed_at
                    if propuesta.tzinfo is None:
                        propuesta = propuesta.replace(tzinfo=timezone.utc)
                    propuesta = propuesta.astimezone(timezone.utc)
                    inicio_viaje = trip.get("started_at") or trip.get("requested_at")
                    if inicio_viaje is not None:
                        if getattr(inicio_viaje, "tzinfo", None) is None:
                            inicio_viaje = inicio_viaje.replace(tzinfo=timezone.utc)
                        else:
                            inicio_viaje = inicio_viaje.astimezone(timezone.utc)
                        if propuesta < inicio_viaje:
                            propuesta = inicio_viaje
                    if propuesta > now + timedelta(minutes=5):
                        propuesta = now
                    if (now - propuesta) > timedelta(hours=72):
                        propuesta = now
                    now = propuesta
                except Exception:
                    logger.warning(
                        "complete_trip: completed_at invalido %r para %s",
                        completed_at, trip_id, exc_info=True)

            # 5. Calcular tarifas base con multiplicadores horarios
            base_fare = float(tariff["base_fare"])
            price_per_km = float(tariff["price_per_km"])
            price_per_minute = float(tariff["price_per_minute"])

            applied_rule_desc = None
            if time_rule:
                base_fare *= float(time_rule["base_fare_multiplier"])
                price_per_km *= float(time_rule["price_per_km_multiplier"])
                price_per_minute *= float(time_rule["price_per_minute_multiplier"])
                applied_rule_desc = time_rule.get("description")

            # Multiplicador de demanda CONGELADO al solicitar el viaje. El
            # cierre usa el valor guardado en el viaje: aunque el panel edite
            # la zona o el modo automatico recalcule, el precio ya pedido
            # queda bloqueado. NULL (viajes anteriores a la migracion) = 1.00.
            try:
                surge_frozen = float(trip.get("surge_multiplier_applied") or 1.0)
            except (TypeError, ValueError):
                surge_frozen = 1.0
            if surge_frozen != 1.0:
                base_fare *= surge_frozen

            # Si el viaje tiene contrato congelado (iniciado en la app nueva),
            # mandan sus tarifas y reglas; el calculo local del chofer sin red
            # y este cierre dan exactamente el mismo resultado.
            if contrato_tarifa:
                base_fare = float(contrato_tarifa.get("base_fare", base_fare))
                price_per_km = float(
                    contrato_tarifa.get("price_per_km", price_per_km))
                price_per_minute = float(
                    contrato_tarifa.get("price_per_minute", price_per_minute))
                applied_rule_desc = contrato_tarifa.get(
                    "applied_rule", applied_rule_desc)
                # Evita volver a aplicar el multiplicador horario en el paso 8.
                time_rule = None

            # 6. Distancia real facturable.
            #    Prioridad:
            #      1. La que acumuló la app del chofer mientras el viaje estuvo
            #         `in_progress` (distancia RECORRIDA de verdad).
            #      2. La traza GPS de Traccar para ese mismo intervalo.
            #      3. La distancia estimada guardada al crear el viaje (OSRM).
            #      4. Recálculo por calle / recta, solo para viajes viejos.
            #    Así el pasajero paga lo que el coche anduvo, no la ruta
            #    planificada: si el chofer llega antes (o da vueltas), manda lo
            #    recorrido aunque sea menor o mayor que la estimación.
            distance_km = 0.0
            distance_source = "estimada"
            try:
                enviada = float(traveled_km) if traveled_km is not None else 0.0
            except (TypeError, ValueError):
                enviada = 0.0
            if enviada > 0:
                distance_km = enviada
                distance_source = "recorrida_app"
            else:
                km_traccar = 0.0
                inicio_ruta = trip.get("started_at") or trip.get("requested_at")
                if inicio_ruta is not None and trip.get("driver_id"):
                    try:
                        km_traccar = _distancia_ruta_km(_get_traccar_route(
                            str(trip["driver_id"]), inicio_ruta, now))
                    except Exception:
                        logger.warning(
                            "No se pudo medir la ruta de Traccar del viaje %s",
                            trip_id, exc_info=True)
                if km_traccar > 0:
                    distance_km = km_traccar
                    distance_source = "recorrida_traccar"
                else:
                    guardada = trip.get("distance_km")
                    if guardada is not None and float(guardada) > 0:
                        distance_km = float(guardada)
                    else:
                        # Punto de recogida real (o el solicitado si el chofer
                        # no lo marcó).
                        cur.execute("""
                            SELECT ST_Y(COALESCE(pickup_location, request_location)::geometry) AS lat,
                                   ST_X(COALESCE(pickup_location, request_location)::geometry) AS lng
                            FROM trips WHERE trip_id = %s
                        """, (trip_id,))
                        p = cur.fetchone()
                        if p and p["lat"] is not None and p["lng"] is not None:
                            distance_km = distancia_por_calle_km(
                                float(p["lat"]), float(p["lng"]),
                                dropoff_lat, dropoff_lng)
                        else:
                            distance_km = _distancia_recta_km(
                                trip["request_location"].y if hasattr(trip["request_location"], "y") else 0.0,
                                trip["request_location"].x if hasattr(trip["request_location"], "x") else 0.0,
                                dropoff_lat, dropoff_lng)
                        distance_source = "estimada"
            distance_km = float(distance_km or 0.0)

            # 7. Calcular duracion real (desde que se inicio el viaje)
            #
            # Sale de ahi el 500 que veia el chofer al pulsar
            # "Completar viaje" (TypeError: can't subtract offset-naive and
            # offset-aware datetimes):
            #
            #  * `started_at`/`requested_at` pueden venir NULOS: hay viajes que
            #    llegaron a 'in_progress' por una via que no pasa por
            #    `update_trip_status` (por ejemplo, restaurados al reabrir la
            #    app). Sin cubrirlo, la resta reventaba.
            #  * Las columnas `started_at`/`requested_at` son TIMESTAMP **sin
            #    zona horaria**, asi que psycopg2 devuelve datetimes *naive*,
            #    pero lo que guardan es `datetime.now(timezone.utc)`.
            #    `_segundos_de_trayecto` vuelve a marcar la zona y resta contra
            #    el reloj UTC real (no la hora local de Cuba, que daba -5 h y
            #    dejaba el vale en "0m 0s").
            started = trip["started_at"] or trip["requested_at"]
            duration_secs = _segundos_de_trayecto(started, now)

# --- 7b. Tiempo de espera de cortesía ---
            #
            # El chófer marca "He llegado" (estado `driver_arrived`) y luego
            # "Iniciar viaje" (`in_progress`). Entre medias el pasajero puede
            # tardar: eso es espera, y no cuenta como tiempo de trayecto.
            #
            # Al pasajero se le regalan los primeros `cortesia` minutos. Lo que
            # pase de ahi es tiempo que el chófer estuvo esperando con el motor
            # parado, así que se le paga: se suma a la duracion facturable.
            #
            #     espera      = hora_inicio - hora_llegada
            #     excedente   = max(0, espera - cortesia)
            #     duracion    = (hora_fin - hora_inicio) + excedente
            #
            # LA DIFERENCIA SE CALCULA EN SQL, no restando datetimes en Python.
            # En una base donde `hora_llegada` es TIMESTAMP (sin zona) y
            # `started_at` es TIMESTAMP WITH TIME ZONE, restarlos en Python
            # mezclaba dos tipos y salia un desfase de horas: el chofer
            # acababa cobrando 5 horas de espera que no habian ocurrido.
            # Postgres conoce los dos tipos y los resta bien.
            cortesia_min = (
                float(contrato_tarifa.get("cortesia_min", _cortesia_minutos_actual()))
                if contrato_tarifa else _cortesia_minutos_actual()
            )
            espera_secs = 0
            if started is not None:
                cur2 = conn.cursor()
                cur2.execute("""
                    SELECT GREATEST(0, COALESCE(EXTRACT(EPOCH FROM (
                        started_at - hora_llegada)), 0))::int AS espera
                    FROM trips WHERE trip_id = %s
                """, (trip_id,))
                fila_espera = cur2.fetchone()
                cur2.close()
                if fila_espera:
                    espera_secs = int(fila_espera[0] or 0)

            # El reparto entre cortesía y exceso lo hace `excedente_espera`, que
            # es la misma función que usan las pruebas y la app. Antes este calculo
            # estaba aqui escrito a mano y usaba `promo`, que en este punto del
            # codigo todavia no existia: NameError en cuanto un chofer cerraba un
            # viaje con espera.
            excedente_secs, duracion_facturable = excedente_espera(
                espera_secs, duration_secs, cortesia_min)
            duration_min = duracion_facturable / 60.0

            # 8. Calcular componentes de tarifa.
            #
            # La promocion se lee AQUI, antes de tocar el dinero. Antes se leia
            # dos lineas mas abajo, despues de haber calculado el precio, y el
            # coeficiente que se aplica ahora necesita de ella.
            promo = leer_promocion()
            if contrato_tarifa and isinstance(contrato_tarifa.get("promo"), dict):
                promo = _promo_desde_contrato(contrato_tarifa["promo"])

            # Precio por minuto desde configuracion global (id=1)
            try:
                ppm = promo.get("precio_por_minuto")
                if ppm is not None:
                    price_per_minute = float(ppm)
                    if time_rule:
                        price_per_minute = price_per_minute * float(time_rule["price_per_minute_multiplier"])
            except Exception:
                pass
            if contrato_tarifa:
                price_per_minute = float(contrato_tarifa.get(
                    "price_per_minute", price_per_minute))

            # Zona especial: DESTINO o RECOGIDA dentro del poligono (aeropuerto).
            if contrato_tarifa is not None:
                precio_km_aplicable_zona = (
                    float(contrato_tarifa.get("zona_especial_precio_km"))
                    if contrato_tarifa.get("zona_especial_aplicada") else None)
            else:
                cur_x = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
                cur_x.execute("""
                    SELECT ST_Y(COALESCE(pickup_location, request_location)::geometry) AS lat,
                           ST_X(COALESCE(pickup_location, request_location)::geometry) AS lng
                    FROM trips WHERE trip_id = %s
                """, (trip_id,))
                punto_recogida = cur_x.fetchone()
                cur_x.close()
                precio_km_aplicable_zona, _lado_zona = _zona_especial_precio(
                    promo, vehicle_type,
                    dropoff_lat=dropoff_lat, dropoff_lng=dropoff_lng,
                    pickup_lat=(float(punto_recogida["lat"])
                                if punto_recogida and punto_recogida["lat"] is not None else None),
                    pickup_lng=(float(punto_recogida["lng"])
                                if punto_recogida and punto_recogida["lng"] is not None else None),
                )
            if precio_km_aplicable_zona is not None:
                price_per_km = float(precio_km_aplicable_zona)

            # El coeficiente por distancia se aplica aqui y en la estimacion
            coeficiente = coeficiente_por_distancia(distance_km, promo)
            if precio_km_aplicable_zona is not None:
                # Zona especial (aeropuerto): SIEMPRE coeficiente 1.0, tanto si
                # la recogida cae en la zona como si lo hace el destino.
                coeficiente = 1.0
            distance_fare = distance_km * price_per_km * float(coeficiente)
            distance_fare_sin_coeficiente = distance_km * price_per_km
            time_fare = duration_min * price_per_minute

            # `precio_base_viaje` es la tarifa del trayecto, sin propina ni
            # recargos. El recargo por reintento se calcula SOLO sobre esta
            # parte: la propina es del chofer y no se recarga.
            precio_base_viaje = base_fare + distance_fare + time_fare

            # Reintento: mismo 10 % que se cotizo al crear el viaje. Antes se
            # aplicaba solo en la estimacion (`create_trip`) y al cerrar se
            # cobraba el precio normal: el pasajero veia +10 % y no lo pagaba.
            recargo_reintento = Decimal("0")
            if trip.get("is_retry"):
                recargo_reintento = (
                    Decimal(str(precio_base_viaje))
                    * Decimal(str(RETRY_SURCHARGE_RATE))).quantize(
                        CENT, rounding=ROUND_HALF_UP)

            # `precio_bruto` es lo que costaria el viaje sin promociones.
            precio_bruto = float(
                (Decimal(str(precio_base_viaje)) + recargo_reintento
                 + Decimal(str(tip))).quantize(CENT, rounding=ROUND_HALF_UP))

            # 8b. Descuento al cliente con la promocion ya leida.
            #
            # Base unica para los tres descuentos: la tarifa del trayecto mas el
            # recargo por reintento, sin propina. Antes la promocion y el
            # referido se calculaban sobre el bruto con propina y el primer
            # viaje sin ella; dos viajes iguales podian descontar distinto.
            base_descuento = (
                Decimal(str(precio_base_viaje)) + recargo_reintento).quantize(
                    CENT, rounding=ROUND_HALF_UP)
            descuento_promo = calcular_descuento_cliente(base_descuento, promo)

            # 8c. Un solo descuento por viaje, por prioridad:
            #   1. Primer viaje (10 %) — siempre gana.
            #   2. Referido (10 %) — si quedan descuentos disponibles.
            #   3. Promocion del panel — solo si no hay referido.
            # Nunca se suman: la promocion es independiente y no se acumula.
            referidos_activos = bool(promo.get("referidos_activos", True))
            cliente_oid = to_mongo_id(trip.get("client_id") or "")
            cliente_doc = cliente_coleccion.find_one({"_id": cliente_oid}) if cliente_oid else None
            cliente_calc = (
                _cliente_desde_contrato(
                    cliente_doc,
                    contrato_tarifa.get("cliente") if contrato_tarifa else None)
                if contrato_tarifa else cliente_doc)
            es_primer_viaje = bool(cliente_calc) and int(
                cliente_calc.get("viajes_completados", 0) or 0) == 0

            descuento_cliente = Decimal("0")
            descuento_referido = Decimal("0")
            descuento_primer_viaje = Decimal("0")
            descuento_bono_cliente = Decimal("0")
            aplicar_descuento_referido = False
            aplicar_bono_descuento = False

            if es_primer_viaje:
                descuento_primer_viaje = (
                    base_descuento * PRIMER_VIAJE_DISCOUNT_RATE
                ).quantize(CENT, rounding=ROUND_HALF_UP)
            else:
                tasa_bono = _bono_descuento_cliente_vigente(
                    cliente_calc, ahora=now)
                if tasa_bono > 0:
                    descuento_bono_cliente = (
                        base_descuento * tasa_bono
                    ).quantize(CENT, rounding=ROUND_HALF_UP)
                    aplicar_bono_descuento = True
                else:
                    descuentos_disponibles = (
                        int(cliente_calc.get("descuentos_disponibles", 0) or 0)
                        if (cliente_calc and referidos_activos) else 0
                    )
                    if referidos_activos and descuentos_disponibles > 0:
                        descuento_referido = (
                            base_descuento * REFERRAL_DISCOUNT_RATE
                        ).quantize(CENT, rounding=ROUND_HALF_UP)
                        aplicar_descuento_referido = True
                    else:
                        descuento_cliente = descuento_promo

            # Lo que paga el pasajero. El descuento se le resta al total y
            # `liquidar_comision` decide quien lo absorbe con la regla hibrida
            # de siempre: si la comision nominal supera el descuento lo pierde
            # la plataforma; si la comision es cero (o menor) lo asume el
            # chofer. El primer viaje no agrega ningun subsidio aparte.
            descuento_total = (
                Decimal(str(descuento_cliente))
                + Decimal(str(descuento_bono_cliente))
                + Decimal(str(descuento_referido))
                + Decimal(str(descuento_primer_viaje))).quantize(
                    CENT, rounding=ROUND_HALF_UP)
            precio_neto = float(
                Decimal(str(precio_bruto)) - descuento_total)

            # Pago por transferencia: se suma el recargo configurado (10% por
            # defecto) al precio final. El calculo vive aqui, no en la app.
            try:
                payment_method = _normalizar_metodo_pago(
                    trip.get("payment_method"))
            except ValueError:
                payment_method = "Efectivo"
            recargo_transferencia = 0.0
            if payment_method == "Transferencia":
                recargo_transferencia = float(
                    (Decimal(str(precio_neto))
                     * Decimal(str(promo["recargo_transferencia"]))).quantize(
                        CENT, rounding=ROUND_HALF_UP))
            total_fare = float(
                (Decimal(str(precio_neto))
                 + Decimal(str(recargo_transferencia))).quantize(
                    CENT, rounding=ROUND_HALF_UP))

            # Snapshot inmutable de la tarifa: sin esto, un cambio de precios
            # posterior hace imposible explicar por que este viaje costo esto.
            fare_snapshot = {
                "precio_base": str(base_fare),
                "distance_fare": str(distance_fare),
                "tip": str(tip),
                "total_fare": str(total_fare),
                "descuento_cliente": str(descuento_cliente),
                "descuento_bono_cliente": str(descuento_bono_cliente),
                "descuento_referido": str(descuento_referido),
                "descuento_primer_viaje": str(descuento_primer_viaje),
                "recargo_transferencia": str(recargo_transferencia),
                "recargo_reintento": str(recargo_reintento),
                "coeficiente": str(coeficiente),
                "espera_secs": espera_secs,
                "excedente_espera_secs": excedente_secs,
                "distance_source": distance_source,
                "currency": "CUP",
            }

            # 9. Actualizar el viaje en PostgreSQL
            cur.execute("""
                UPDATE trips SET
                    status = 'completed',
                    dropoff_location = ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography,
                    completed_at = %s,
                    distance_km = %s,
                    duration_secs = %s,
                    base_fare = %s,
                    distance_fare = %s,
                    tip = %s,
                    total_fare = %s,
                    descuento_cliente = %s,
                    descuento_bono_cliente = %s,
                    descuento_referido = %s,
                    descuento_primer_viaje = %s,
                    comision_nominal = %s,
                    espera_secs = %s,
                    excedente_espera_secs = %s,
                    coeficiente_aplicado = %s,
                    payment_method = %s,
                    recargo_transferencia = %s,
                    recargo_reintento = %s,
                    monto_cobrado = %s,
                    monto_cents = %s,
                    fare_snapshot = %s::jsonb,
                    distance_source = %s,
                    currency = 'CUP'
                WHERE trip_id = %s
                RETURNING *;
            """, (
                dropoff_lng, dropoff_lat, now.replace(tzinfo=None),
                distance_km, duracion_facturable,
                base_fare, distance_fare, tip, total_fare,
                float(descuento_cliente), float(descuento_bono_cliente),
                float(descuento_referido),
                float(descuento_primer_viaje), None,
                espera_secs, excedente_secs, float(coeficiente),
                payment_method, recargo_transferencia,
                float(recargo_reintento),
                float(total_fare),
                a_cents(total_fare),
                json.dumps(fare_snapshot, ensure_ascii=False),
                distance_source,
                trip_id
            ))
            updated_trip = cur.fetchone()
            if updated_trip is None:
                # El UPDATE no toco ninguna fila (borrado o viaje movido entre
                # la lectura y la escritura). Antes `dict(None)` reventaba con
                # TypeError y el chofer se comia un 500 sin motivo claro.
                raise ValueError("El viaje ya no existe o cambio de estado")
            updated_trip = dict(updated_trip)

            # 9-b. Billetera: convertir la reserva en cobro real, en la MISMA
            # transaccion del cierre. Se cobra el total del viaje pero nunca
            # mas de lo que el cliente tiene libre (el resto es excedente, que
            # la app liquida por fuera). Si ya se capturo, es un no-op.
            resultado_captura = None
            if payment_method == "Billetera" and (
                    wallet_flags.WALLET_ENFORCE_HOLD
                    or wallet_flags.WALLET_DUAL_WRITE):
                resultado_captura = wallet_service.capturar_hold(
                    conn,
                    trip_id=trip_id,
                    monto_cents=a_cents(total_fare),
                    permitir_parcial=True,
                    descripcion=f"Cobro del viaje {trip_id}",
                    metadata=fare_snapshot,
                )
                logger.info(
                    "Billetera: captura del viaje %s = %s cents (%s)",
                    trip_id, resultado_captura.get("monto_cents"),
                    resultado_captura.get("motivo", "ok"))

            # 9-c. Reparto congelado ANTES del COMMIT (Tarea 4).
            #
            # El evento `trip.completed` lleva los importes ya calculados: el
            # worker solo lee el JSON y hace un `$inc`. Aquí se decide cuánto va
            # al chofer, cuánto se queda la plataforma y cuánto fue en efectivo
            # frente a billetera. Si el reparto falla (por ejemplo, Mongo no
            # responde), el cierre no se aborta: se degrada al camino legacy y
            # el desfase queda visible en `verificar_cuadre.py`.
            reparto = None
            if wallet_flags.WALLET_DUAL_WRITE:
                capturado_cents = 0
                if payment_method == "Billetera" and resultado_captura:
                    capturado_cents = int(
                        resultado_captura.get("monto_cents") or 0)
                reparto = _calcular_reparto_viaje(
                    trip=trip,
                    total_fare=total_fare,
                    precio_bruto=precio_bruto,
                    descuento_total=descuento_total,
                    payment_method=payment_method,
                    promo=promo,
                    capturado_cents=capturado_cents,
                    distancia_km=distance_km,
                    cliente_override=cliente_calc if contrato_tarifa else None,
                )
                wallet_service.acreditar_chofer_viaje(
                    conn,
                    trip_id=trip_id,
                    driver_id=str(trip.get("driver_id") or ""),
                    chofer_credito_cents=a_cents(reparto["chofer_credito"]),
                    comision_cents=a_cents(reparto["comision"]),
                )
                encolar(
                    conn,
                    event_type="trip.completed",
                    aggregate_type="trip",
                    aggregate_id=trip_id,
                    payload=TripCompletedV2(
                        trip_id=trip_id,
                        client_id=trip.get("client_id") or "",
                        driver_id=trip.get("driver_id"),
                        status="completed",
                        payment_method=payment_method,
                        total_cents=a_cents(reparto["total"]),
                        cliente_promo_cents=a_cents(reparto["promo"]),
                        cliente_saldo_cents=a_cents(reparto["saldo"]),
                        cliente_billetera_cents=a_cents(reparto["billetera"]),
                        excedente_cents=a_cents(reparto["excedente"]),
                        efectivo_cents=a_cents(reparto["efectivo"]),
                        metodo_excedente=reparto["metodo_excedente"],
                        chofer_credito_cents=a_cents(reparto["chofer_credito"]),
                        chofer_bono_cents=a_cents(reparto["bono"]),
                        comision_cents=a_cents(reparto["comision"]),
                        chofer_neto_cents=a_cents(reparto["chofer_neto"]),
                        # Si el bloque legacy ya movió el Fondo en Mongo, el
                        # worker no debe acreditarlo dos veces.
                        mongo_aplicado=bool(
                            wallet_flags.WALLET_LEGACY_MONGO_WRITES),
                    ),
                )

            conn.commit()

            # 10. Descontar la comision del FONDO del conductor.
            #
            #     La comision sale del fondo del chofer, nunca del precio que paga
            #     el pasajero, y se rige por `liquidar_comision`:
            #
            #     * Si la comision nominal es mayor que el descuento, la
            #       plataforma lo absorbe:
            #           comision nominal  = 15% de 10.00 = 1.50
            #           descuento cliente = 10% de 10.00 = 1.00
            #           comision cobrada  = 1.50 - 1.00 = 0.50
            #           conserva chofer   = 10.00 - 1.50 = 8.50
            #     * Si la comision es menor o igual al descuento (caso actual:
            #       comision 0 %), el chofer asume el descuento y la comision se
            #       calcula sobre lo que paga el cliente:
            #           viaje de 10.00 con 10 % de referido -> cobra 9.00
            #
            #     El viaje ya quedo guardado como 'completed' mas arriba, asi
            #     que el conteo del dia ya lo incluye y resolve_commission
            #     sabe si este es el tercero.
            driver_id_str = updated_trip["driver_id"]
            comision = {"rate": float(promo["comision_porcentaje"]), "label": _etiqueta_tasa(promo["comision_porcentaje"]),
                        "discount_applied": False, "discount_date": datetime.now(CUBA_TZ).strftime("%Y-%m-%d")}
            comision_nominal = None
            commission = None
            comision_billetera = 0.0
            monto_cobrado_result = float(total_fare)
            neto_chofer_result = None
            # Desglose de la campana (0 fuera de ella). Se define aqui para que
            # el retorno del cierre los pueda incluir siempre.
            promo_usado = Decimal("0.00")
            monto_restante = Decimal(str(total_fare)).quantize(
                CENT, rounding=ROUND_HALF_UP)
            efectivo_cliente = Decimal("0.00")
            bono_campana = Decimal("0.00")
            abono_chofer = Decimal("0.00")
            cobrado_billetera = Decimal("0.00")

            # 10-a. Pago mixto estricto segun el metodo del viaje.
            #     promo_usado           = min(precio_final, promo disponible)
            #     monto_excedente       = precio_final - promo_usado
            #       * Efectivo/Transferencia: no se toca el saldo real.
            #       * Billetera: el resto se descuenta del saldo real.
            #     monto_billetera_chofer = promo + real usado + bono
            # El excedente de Efectivo/Transferencia se cobra por fuera; el de
            # Billetera solo aparece si el saldo real no alcanzo.
            saldo_real_usado = Decimal("0.00")
            pago_billetera_total = Decimal("0.00")
            monto_excedente = Decimal("0.00")
            metodo_pago_excedente_res = None
            monto_billetera_chofer = Decimal("0.00")
            try:
                client_oid = to_mongo_id(updated_trip.get("client_id") or "")

                if reparto is not None:
                    # Reparto congelado antes del COMMIT: son los mismos
                    # importes que llevan el evento `trip.completed` y el
                    # ledger del chofer. No se vuelve a calcular nada.
                    promo_usado = reparto["promo"]
                    saldo_real_usado = reparto["saldo"]
                    pago_billetera_total = reparto["billetera"]
                    monto_excedente = reparto["excedente"]
                    metodo_pago_excedente_res = reparto["metodo_excedente"]
                    bono_campana = reparto["bono"]
                    monto_billetera_chofer = reparto["chofer_credito"]
                    comision = reparto["comision_info"]
                    comision_nominal = reparto["comision_nominal"]
                    commission = float(reparto["comision"])
                    comision_billetera = float(reparto["comision_billetera"])
                else:
                    cliente_pago = (cliente_coleccion.find_one({"_id": client_oid})
                                   if client_oid else None)
                    if cliente_pago and not contrato_tarifa:
                        aplicar_campana_a_cliente(cliente_pago)
                    if contrato_tarifa:
                        cliente_pago = _cliente_desde_contrato(
                            cliente_pago, contrato_tarifa.get("cliente"))
                    mixto = calcular_pago_mixto(
                        total_fare, cliente_pago, payment_method,
                        distancia_km=distance_km, promo=promo)

                    promo_usado = Decimal(str(mixto["saldo_promocional_usado"])).quantize(
                        CENT, rounding=ROUND_HALF_UP)
                    saldo_real_usado = Decimal(str(mixto["saldo_real_usado"])).quantize(
                        CENT, rounding=ROUND_HALF_UP)
                    pago_billetera_total = Decimal(str(mixto["pago_billetera_total"])).quantize(
                        CENT, rounding=ROUND_HALF_UP)
                    monto_excedente = Decimal(str(mixto["monto_excedente"])).quantize(
                        CENT, rounding=ROUND_HALF_UP)
                    metodo_pago_excedente_res = mixto.get("metodo_pago_excedente")
                    bono_campana = Decimal(str(mixto["bono_chofer_campana"])).quantize(
                        CENT, rounding=ROUND_HALF_UP)
                    monto_billetera_chofer = Decimal(
                        str(mixto["monto_billetera_chofer"])).quantize(
                            CENT, rounding=ROUND_HALF_UP)

                    # Comision segun metodo de pago del viaje.
                    if payment_method == "Billetera":
                        tasa_comision = Decimal(str(promo["comision_billetera"]))
                        comision_nominal, comision_cobrada = liquidar_comision(
                            precio_bruto, total_fare, descuento_total, tasa_comision)
                        comision_billetera = float(comision_cobrada or 0)
                        commission = comision_billetera
                        comision = {
                            "rate": float(tasa_comision),
                            "label": _etiqueta_tasa(tasa_comision),
                            "discount_applied": False,
                            "discount_date": datetime.now(CUBA_TZ).strftime("%Y-%m-%d"),
                        }
                    else:
                        comision = resolve_commission(
                            driver_id_str, promo["comision_porcentaje"])
                        tasa_comision = Decimal(str(comision["rate"]))
                        comision_nominal, comision_cobrada = liquidar_comision(
                            precio_bruto, total_fare, descuento_total, tasa_comision)
                        commission = comision_cobrada
                        comision_billetera = 0.0

                # Compatibilidad: "monto_restante" pasa a ser el excedente externo.
                monto_restante = monto_excedente
                abono_chofer = monto_billetera_chofer

                # El cliente sigue siendo síncrono en Mongo: su cuadre es
                # estricto (Tarea 4).
                if client_oid:
                    if promo_usado > 0:
                        cliente_coleccion.update_one(
                            {"_id": client_oid},
                            {"$inc": {"saldo_promocional": -float(promo_usado)}})
                    # El Fondo real SOLO se debita cuando el cliente pago con
                    # Billetera. Con Efectivo/Transferencia el backend no toca
                    # ese saldo: el excedente se cobra en persona.
                    if saldo_real_usado > 0 and payment_method == "Billetera":
                        cliente_coleccion.update_one(
                            {"_id": client_oid},
                            {"$inc": {"Fondo": -float(saldo_real_usado)}})

                # El Fondo del chofer en Mongo: con WALLET_LEGACY_MONGO_WRITES=0
                # lo aplica el worker del outbox; con el flag activo se mantiene
                # la escritura síncrona de siempre.
                if wallet_flags.WALLET_LEGACY_MONGO_WRITES:
                    # Abono virtual al chofer (promo + real usados + bono).
                    if monto_billetera_chofer > 0:
                        chofer_coleccion.update_one(
                            {"_id": to_mongo_id(driver_id_str)},
                            {"$inc": {"Fondo": float(monto_billetera_chofer)}})
                    if commission:
                        commit_commission(
                            driver_id_str,
                            commission,
                            comision.get("discount_applied", False),
                            comision.get("discount_date"),
                        )

                # Excedente cobrado fuera en efectivo (tambien cuando el
                # cliente eligio Billetera y el saldo no alcanzo).
                if monto_excedente > 0 and metodo_pago_excedente_res == "Efectivo":
                    efectivo_cliente = monto_excedente

                # monto_cobrado = excedente externo (lo que cobra/recibe fuera).
                monto_cobrado_result = float(monto_excedente)
                neto_chofer_result = float(
                    (Decimal(str(monto_excedente))
                     + monto_billetera_chofer
                     - Decimal(str(commission or 0))).quantize(
                        CENT, rounding=ROUND_HALF_UP))

                # Persistir desglose del viaje.
                try:
                    cur.execute(
                        "UPDATE trips SET comision_nominal = %s, "
                        "comision_cobrada = %s, comision_billetera = %s, "
                        "monto_cobrado = %s, saldo_promocional_usado = %s, "
                        "efectivo_cliente = %s, bono_chofer_campana = %s, "
                        "campana_promocional = %s "
                        "WHERE trip_id = %s AND status = 'completed'",
                        (comision_nominal, commission,
                         float(comision_billetera),
                         float(monto_excedente),
                         float(promo_usado),
                         float(efectivo_cliente),
                         float(bono_campana),
                         bool(promo_usado > 0),
                         trip_id))
                    conn.commit()
                except Exception:
                    # Compatibilidad si faltaran columnas nuevas: no abortar cierre.
                    try:
                        conn.rollback()
                        cur.execute(
                            "UPDATE trips SET comision_nominal = %s, "
                            "comision_cobrada = %s, comision_billetera = %s, "
                            "monto_cobrado = %s, saldo_promocional_usado = %s, "
                            "efectivo_cliente = %s, bono_chofer_campana = %s, "
                            "campana_promocional = %s "
                            "WHERE trip_id = %s AND status = 'completed'",
                            (comision_nominal, commission,
                             float(comision_billetera),
                             float(monto_excedente),
                             float(promo_usado),
                             float(efectivo_cliente),
                             float(bono_campana),
                             bool(promo_usado > 0),
                             trip_id))
                        conn.commit()
                    except Exception:
                        logger.exception(
                            "complete_trip: no se pudo guardar desglose mixto %s", trip_id)

                # Libro de movimientos.
                if promo_usado > 0:
                    txn_cliente = create_transaction(
                        trip_id, updated_trip.get("client_id"), "client",
                        -float(promo_usado), "promo_payment",
                        payment_gateway="campana_promocional")
                    update_transaction_status(txn_cliente, "completed")
                    txn_driver = create_transaction(
                        trip_id, driver_id_str, "driver",
                        float(promo_usado), "wallet_income",
                        payment_gateway="campana_promocional")
                    update_transaction_status(txn_driver, "completed")
                if saldo_real_usado > 0 and payment_method == "Billetera":
                    txn_cliente = create_transaction(
                        trip_id, updated_trip.get("client_id"), "client",
                        -float(saldo_real_usado), "wallet_payment",
                        payment_gateway="billetera")
                    update_transaction_status(txn_cliente, "completed")
                    txn_driver = create_transaction(
                        trip_id, driver_id_str, "driver",
                        float(saldo_real_usado), "wallet_income",
                        payment_gateway="billetera")
                    update_transaction_status(txn_driver, "completed")
                if bono_campana > 0:
                    txn_bono = create_transaction(
                        trip_id, driver_id_str, "driver",
                        float(bono_campana), "wallet_income",
                        payment_gateway="campana_bono")
                    update_transaction_status(txn_bono, "completed")
                registrar_comision_en_fondo(
                    trip_id, driver_id_str, commission, payment_method)

                logger.info(
                    "Pago mixto viaje %s: promo %.2f, real %.2f, excedente %.2f (%s), "
                    "bono %.2f, billetera_chofer %.2f",
                    trip_id, float(promo_usado), float(saldo_real_usado),
                    float(monto_excedente), metodo_pago_excedente_res,
                    float(bono_campana), float(monto_billetera_chofer))
            except Exception:
                logger.exception(
                    "complete_trip: fallo al liquidar pago mixto del viaje %s", trip_id)

            # 11. Sistema de referidos y bonificacion al cliente
            try:
                client_oid = to_mongo_id(updated_trip.get("client_id") or "")
                cliente_doc = cliente_coleccion.find_one({"_id": client_oid})
                if cliente_doc:
                    # A0. Si se aplico el descuento de bonificacion en este
                    # viaje, se consume (es de un solo uso).
                    if aplicar_bono_descuento:
                        cliente_coleccion.update_one(
                            {"_id": client_oid},
                            {"$unset": {
                                "bono_descuento_porcentaje": "",
                                "bono_descuento_expira": "",
                            }},
                        )
                        logger.info(
                            "Descuento de bonificacion consumido por cliente %s",
                            updated_trip.get("client_id"))

                    # A. Si se aplico descuento de referido en este viaje, restar 1 del contador
                    if aplicar_descuento_referido:
                        cliente_coleccion.update_one(
                            {"_id": client_oid},
                            {"$inc": {"descuentos_disponibles": -1}}
                        )
                        logger.info("Descuento de referido aplicado a cliente %s, contador restado",
                                  updated_trip.get("client_id"))

                    # B. Si es el primer viaje del cliente y fue referido, otorgar
                    # descuento al referidor. Si el sistema esta apagado, no se otorga.
                    primer_viaje = (cliente_doc.get("viajes_completados") or 0) == 0
                    referido_por = cliente_doc.get("referido_por")
                    if referidos_activos and primer_viaje and referido_por:
                        referidor_doc = cliente_coleccion.find_one({"_id": to_mongo_id(referido_por)})
                        if referidor_doc:
                            descuentos_actuales = referidor_doc.get("descuentos_disponibles", 0)
                            if descuentos_actuales < 10:  # Maximo 10 descuentos
                                cliente_coleccion.update_one(
                                    {"_id": to_mongo_id(referido_por)},
                                    {"$inc": {"descuentos_disponibles": 1}}
                                )
                                logger.info("Referido %s completo primer viaje, descuento otorgado a %s",
                                          updated_trip.get("client_id"), referido_por)

                    # C. Incrementar contador de viajes completados
                    viajes_previos = int(
                        cliente_doc.get("viajes_completados") or 0)
                    cliente_coleccion.update_one(
                        {"_id": client_oid},
                        {"$inc": {"viajes_completados": 1}}
                    )

                    # D. Bonificacion al cliente cada N viajes. Un solo tipo a
                    # la vez: billetera (Fondo real) o descuento (24 h).
                    bono_activo = bool(promo.get("bono_cliente_activo"))
                    bono_viajes = int(
                        promo.get("bono_cliente_viajes_requeridos") or 0)
                    bono_tipo = str(
                        promo.get("bono_cliente_tipo") or "billetera").lower()
                    nuevo_total = viajes_previos + 1
                    if (bono_activo and bono_viajes > 0
                            and nuevo_total % bono_viajes == 0
                            and cliente_doc.get("ultimo_bono_cliente_viaje")
                            != updated_trip.get("trip_id")):
                        if bono_tipo == "billetera":
                            monto_bono_cliente = float(
                                promo.get("bono_cliente_monto") or 0)
                            if monto_bono_cliente > 0:
                                from routers import billetera
                                if billetera.acreditar_bono_cliente(
                                        str(updated_trip.get("client_id")),
                                        monto_bono_cliente,
                                        "Bonificacion por %s viajes completados"
                                        % nuevo_total,
                                        referencia="BONO-CLIENTE-%s" % trip_id):
                                    cliente_coleccion.update_one(
                                        {"_id": client_oid},
                                        {"$set": {
                                            "ultimo_bono_cliente_viaje": updated_trip.get("trip_id"),
                                        }, "$inc": {
                                            "bonos_cliente_recibidos": 1,
                                        }},
                                    )
                        elif bono_tipo == "descuento":
                            porcentaje = float(
                                promo.get("bono_cliente_descuento") or 0)
                            if porcentaje > 0:
                                expira = (
                                    datetime.now(timezone.utc)
                                    + timedelta(hours=24)
                                ).replace(tzinfo=None)
                                cliente_coleccion.update_one(
                                    {"_id": client_oid},
                                    {"$set": {
                                        "bono_descuento_porcentaje": porcentaje,
                                        "bono_descuento_expira": expira,
                                        "ultimo_bono_cliente_viaje": updated_trip.get("trip_id"),
                                    }, "$inc": {
                                        "bonos_cliente_recibidos": 1,
                                    }},
                                )
            except Exception as e:
                logger.warning("Error en logica de referidos/bono cliente: %s", e)

            # 11-b. Referidos de choferes: cuando un chofer invitado completa su
            # primer viaje, el chofer que lo refirió recibe 500 CUP en su fondo.
            try:
                driver_oid = to_mongo_id(updated_trip.get("driver_id") or "")
                driver_doc = (chofer_coleccion.find_one({"_id": driver_oid})
                              if driver_oid else None)
                if driver_doc:
                    cur.execute(
                        "SELECT COUNT(*) FROM trips "
                        "WHERE driver_id = %s AND status = 'completed'",
                        (str(updated_trip.get("driver_id")),))
                    total_completados = int(cur.fetchone()[0] or 0)

                    # `>= 1` en vez de `== 1`: si el abono fallo (Postgres o
                    # Mongo caidos) el bono se reintenta en el siguiente viaje
                    # completado. El flag `referido_recompensado` lo hace
                    # idempotente: solo se marca tras acreditar de verdad.
                    if (driver_doc.get("referido_por")
                            and not driver_doc.get("referido_recompensado")
                            and total_completados >= 1):
                        from routers import billetera

                        nombre = " ".join(filter(None, [
                            driver_doc.get("Nombre"),
                            driver_doc.get("Apellidos"),
                        ])).strip()
                        if billetera.acreditar_bono_referido(
                                str(driver_doc["referido_por"]), 500.0,
                                "Bono por referido: primer viaje de %s" % (
                                    nombre or driver_doc.get("email")
                                    or driver_doc.get("_id"))):
                            chofer_coleccion.update_one(
                                {"_id": driver_doc["_id"]},
                                {"$set": {"referido_recompensado": True}})
                            logger.info(
                                "Bono de 500 CUP otorgado al chofer referidor %s",
                                driver_doc["referido_por"])

                    # Informativo: el conteo real de viajes se calcula en
                    # PostgreSQL, pero este campo ayuda al panel.
                    chofer_coleccion.update_one(
                        {"_id": driver_doc["_id"]},
                        {"$inc": {"viajes_completados": 1}})
            except Exception:
                logger.exception(
                    "complete_trip: fallo en referidos de chofer %s",
                    updated_trip.get("driver_id"))

            # 11. Retornar el viaje completo con informacion adicional
            completed_at_iso = None
            try:
                completed_at_iso = updated_trip["completed_at"].isoformat() if updated_trip.get("completed_at") else None
            except Exception:
                completed_at_iso = None
            return {
                "trip_id": updated_trip["trip_id"],
                "client_id": updated_trip["client_id"],
                "driver_id": updated_trip["driver_id"],
                "status": updated_trip["status"],
                "distance_km": round(float(updated_trip.get("distance_km") or 0), 2),
                "distance_source": updated_trip.get("distance_source")
                or distance_source,
                "duration_secs": updated_trip.get("duration_secs"),
                "espera_secs": espera_secs,
                "excedente_espera_secs": excedente_secs,
                "espera_segundos": espera_secs,
                "excedente_espera_segundos": excedente_secs,
                "espera_cortesia_minutos": cortesia_min,
                "tiempo_espera_cortesia_minutos": cortesia_min,
                "hora_llegada": (trip["hora_llegada"].isoformat()
                                 if trip.get("hora_llegada") else None),
                "hora_inicio_viaje": (started.isoformat() if started else None),
                "base_fare": float(updated_trip.get("base_fare") or 0),
                "tarifa_base": float(updated_trip.get("base_fare") or 0),
                "surge_multiplier": surge_frozen,
                "surge_multiplier_applied": float(
                    updated_trip.get("surge_multiplier_applied") or 0) or None,
                "surge_zone_id": updated_trip.get("surge_zone_id"),
                "distance_fare": float(updated_trip.get("distance_fare") or 0),
                "costo_distancia": float(updated_trip.get("distance_fare") or 0),
                "distance_fare_sin_coeficiente": round(distance_fare_sin_coeficiente, 2),
                "coeficiente_aplicado": float(coeficiente),
                "coeficiente_distancia": float(coeficiente),
                "precio_km_aplicable": round(price_per_km, 4),
                "precio_por_minuto": round(price_per_minute, 4),
                "time_fare": round(time_fare, 2),
                "costo_tiempo": round(time_fare, 2),
                "costo_tiempo_total": round(time_fare, 2),
                "tiempo_total_minutos": round(duration_min, 4),
                "tip": float(updated_trip.get("tip") or 0),
                "precio_bruto": round(float(precio_bruto), 2),
                "precio_final": float(updated_trip.get("total_fare") or 0),
                "descuento_cliente": float(descuento_cliente),
                "descuento_bono_cliente": float(descuento_bono_cliente),
                "descuento_bono_cliente_aplicado": bool(descuento_bono_cliente > 0),
                "descuento_referido": float(descuento_referido),
                "descuento_primer_viaje": float(descuento_primer_viaje),
                "descuento_aplicado": bool(descuento_total > 0),
                "descuento_total": float(descuento_total),
                "precio_original": round(float(precio_bruto), 2),
                "total_fare": float(updated_trip.get("total_fare") or 0),
                "commission": commission,
                "commission_nominal": comision_nominal,
                "comision_cobrada": commission,
                "commission_rate": comision.get("rate") if isinstance(comision, dict) else None,
                "commission_label": comision.get("label") if isinstance(comision, dict) else None,
                "commission_discount": comision.get("discount_applied") if isinstance(comision, dict) else None,
                "payment_method": payment_method,
                "recargo_transferencia": recargo_transferencia,
                "recargo_reintento": float(recargo_reintento),
                "is_retry": bool(trip.get("is_retry")),
                "monto_cobrado": round(monto_cobrado_result, 2),
                "neto_chofer": round(float(neto_chofer_result if neto_chofer_result is not None else (monto_cobrado_result - float(commission or 0))), 2),
                "comision_billetera": comision_billetera,
                # Pago mixto: promo + saldo real -> abono virtual al chofer.
                "campana_promocional": bool(promo_usado > 0),
                "saldo_promocional_usado": round(float(promo_usado), 2),
                "saldo_real_usado": round(float(saldo_real_usado), 2),
                "pago_billetera_total": round(float(pago_billetera_total), 2),
                # Excedente que paga el cliente fuera de la billetera (efectivo
                # o transferencia), segun metodo_pago_excedente.
                "monto_excedente": round(float(monto_excedente), 2),
                "metodo_pago_excedente": metodo_pago_excedente_res,
                "monto_restante": round(float(monto_excedente), 2),
                "efectivo_cliente": round(float(efectivo_cliente), 2),
                "bono_chofer_campana": round(float(bono_campana), 2),
                # Abono total a la billetera del chofer (pago virtual + bono).
                "monto_billetera_chofer": round(float(monto_billetera_chofer), 2),
                "abono_billetera": round(float(monto_billetera_chofer), 2),
                "currency": updated_trip.get("currency") or "CUP",
                "vehicle_type": vehicle_type,
                "applied_rule": applied_rule_desc,
                "completed_at": completed_at_iso
            }

        except Exception as e:
            conn.rollback()
            # Traza completa en el log del servidor. Sin esto, un fallo aqui
            # salia como "Internal Server Error" y no habia forma de saber que
            # campo o consulta lo habia provocado.
            logger.exception("complete_trip fallo para el viaje %s", trip_id)
            raise
        finally:
            cur.close()


def cancel_trip(trip_id: str) -> bool:
    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            "UPDATE trips SET status = 'cancelled', completed_at = %s WHERE trip_id = %s AND status NOT IN ('completed', 'cancelled') RETURNING client_id, driver_id",
            (datetime.now(timezone.utc), trip_id),
        )
        fila = cur.fetchone()
        affected = cur.rowcount

        # La reserva se libera en la MISMA transaccion que la cancelacion: si
        # algo falla, el viaje sigue abierto y el saldo sigue retenido, que es
        # el estado coherente.
        if fila and (wallet_flags.WALLET_ENFORCE_HOLD
                     or wallet_flags.WALLET_DUAL_WRITE):
            wallet_service.liberar_hold(conn, trip_id=trip_id)

        if fila and wallet_flags.WALLET_DUAL_WRITE:
            encolar(
                conn,
                event_type="trip.cancelled",
                aggregate_type="trip",
                aggregate_id=trip_id,
                payload=evento_trip(
                    "trip.cancelled",
                    trip_id=trip_id,
                    client_id=fila[0] or "",
                    driver_id=fila[1],
                    status="cancelled",
                ),
            )

        conn.commit()
        cur.close()
        return affected > 0


def get_trips_by_client(client_id: str, limit: int = 50) -> list[dict]:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            """
            SELECT
                trip_id, client_id, driver_id, status,
                ST_AsText(request_location) as request_location,
                ST_AsText(pickup_location) as pickup_location,
                ST_AsText(dropoff_location) as dropoff_location,
                requested_at, started_at, completed_at,
                hora_llegada,
                GREATEST(0, COALESCE(EXTRACT(EPOCH FROM (
                    COALESCE(started_at, NOW()) - hora_llegada)), 0))::int
                    AS espera_segundos,
                distance_km,
                base_fare, distance_fare, tip, total_fare,
                currency, payment_method,
                descuento_cliente, descuento_bono_cliente,
                descuento_referido, descuento_primer_viaje,
                recargo_reintento,
                recargo_transferencia, comision_cobrada, monto_cobrado,
                saldo_promocional_usado, efectivo_cliente,
                bono_chofer_campana, campana_promocional,
                equipaje, mascota, num_pasajes, vehicle_type, precio_estimado,
                request_address, dropoff_address
            FROM trips WHERE client_id = %s ORDER BY requested_at DESC LIMIT %s;
            """,
            (client_id, limit),
        )
        rows = [_con_descuento_aplicado(dict(r)) for r in cur.fetchall()]
        cur.close()
        return rows


def get_trips_by_driver(driver_id: str, limit: int = 50) -> list[dict]:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            """
            SELECT
                trip_id, client_id, driver_id, status,
                ST_AsText(request_location) as request_location,
                ST_AsText(pickup_location) as pickup_location,
                ST_AsText(dropoff_location) as dropoff_location,
                requested_at, started_at, completed_at,
                hora_llegada,
                GREATEST(0, COALESCE(EXTRACT(EPOCH FROM (
                    COALESCE(started_at, NOW()) - hora_llegada)), 0))::int
                    AS espera_segundos,
                distance_km,
                base_fare, distance_fare, total_fare,
                currency, payment_method,
                equipaje, mascota, num_pasajes, vehicle_type, precio_estimado
            FROM trips WHERE driver_id = %s ORDER BY requested_at DESC LIMIT %s;
            """,
            (driver_id, limit),
        )
        rows = [dict(r) for r in cur.fetchall()]
        cur.close()
        return rows


def get_trips_by_status(status: str, limit: int = 50) -> list[dict]:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            """
            SELECT
                trip_id, client_id, driver_id, status,
                ST_AsText(request_location) as request_location,
                ST_AsText(pickup_location) as pickup_location,
                ST_AsText(dropoff_location) as dropoff_location,
                requested_at, started_at, completed_at, created_at,
                hora_llegada, espera_secs, excedente_espera_secs,
                coeficiente_aplicado,
                GREATEST(0, COALESCE(EXTRACT(EPOCH FROM (
                    COALESCE(started_at, NOW()) - hora_llegada)), 0))::int
                    AS espera_segundos,
                distance_km, duration_secs,
                base_fare, distance_fare, tip, total_fare,
                currency, payment_method,
                equipaje, mascota, num_pasajes, vehicle_type, precio_estimado
            FROM trips WHERE status = %s ORDER BY requested_at DESC LIMIT %s;
            """,
            (status, limit),
        )
        rows = [dict(r) for r in cur.fetchall()]
        cur.close()
        return rows


def get_nearby_requested_trips(
    lat: float,
    lng: float,
    radius_km: float = 5,
    limit: int = 20,
    vehicle_type: Optional[str] = None,
    driver_id: Optional[str] = None,
) -> list[dict]:
    """Viajes 'requested' cercanos, opcionalmente filtrados por tipo de vehiculo.

    El filtro por ``vehicle_type`` es lo que evita que un chofer con moto vea
    ofertas de un viaje 'confort'. Va en el propio SQL (y no en un filtrado de
    Python) para que el ``LIMIT`` no se llene de viajes que luego se descartan
    y deje al conductor sin ofertas aunque las tenga compatibles.

    Desde "Mi Garaje", si va `driver_id`, el tipo se resuelve en el SERVIDOR
    con el vehiculo aprobado y activo del chofer. La app puede mandar lo que
    quiera en el query param; la base manda.
    """
    where = """
        WHERE status = 'requested'
          AND ST_DWithin(
              request_location,
              ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography,
              %s * 1000
          )
    """
    params: list = [lng, lat, radius_km]

    # FALLO CERRADO A PROPOSITO.
    #
    # Antes aqui solo se filtraba si el conductor mandaba su tipo:
    #
    #     if tipo_norm:  where += " AND lower(vehicle_type) = %s"
    #
    # y si no lo mandaba, se le devolvian TODAS las ofertas. Como la app del
    # chofer llegaba sin tipo (el campo no venía en la respuesta del perfil), el
    # filtro no se aplicaba nunca: un conductor 'basico' veia ofertas de 'moto',
    # de 'triciclo' y de 'confort', que no puede atender.
    #
    # Un filtro que se salta cuando falta un dato no es un filtro. Si el
    # conductor no declara que vehiculo tiene, no se le ofrece nada: es la unica
    # forma de que el error se vea (no le llegan ofertas) en vez de dejarle
    # aceptar un viaje que no puede hacer.
    tipo_norm = _normalize_vehicle_type(vehicle_type)

    # Mi Garaje: con driver_id, el tipo REAL sale del vehiculo aprobado y
    # activo del chofer. Si no tiene ninguno activo, no trabaja y no recibe
    # ofertas de ningun tipo, aunque la app mande un `vehicle_type` amable en
    # el query param.
    if driver_id:
        tipo_activo = tipo_vehiculo_activo_de(driver_id)
        if tipo_activo:
            tipo_norm = tipo_activo
        else:
            logger.info(
                "Sondeo de %s sin vehiculo activo en su garaje: no se "
                "entregan ofertas.", driver_id)
            return []

    if not tipo_norm:
        logger.warning("Sondeo de ofertas sin vehicle_type: no se devuelve nada. "
                       "El conductor tiene que declarar su vehiculo.")
        return []

    where += "          AND lower(vehicle_type) = %s"
    params.append(tipo_norm)

    # Un viaje cuya oferta ya vencio no puede seguir llegando al conductor.
    #
    # Antes solo se filtraba por `status = 'requested'`, y un viaje seguia en
    # ese estado entre los 60 s del TTL de la oferta y los 120 s del barrido.
    # En esa ventana llegaba al sondeo con `offer_expires_in_secs = 0`: la app
    # pintaba una oferta fantasma y, al tocarla, el backend respondia que ya no
    # estaba disponible. El plazo se mide con el reloj del servidor, nunca con
    # el del movil.
    where += "          AND requested_at > NOW() - (%s * INTERVAL '1 second')"
    params.append(OFFER_TTL_SECS)

    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            f"""
            SELECT
                trip_id, client_id, driver_id, status,
                ST_AsText(request_location) as request_location,
                ST_AsText(pickup_location) as pickup_location,
                ST_AsText(dropoff_location) as dropoff_location,
                requested_at, started_at, completed_at, created_at,
                hora_llegada, espera_secs, excedente_espera_secs,
                coeficiente_aplicado,
                GREATEST(0, COALESCE(EXTRACT(EPOCH FROM (
                    COALESCE(started_at, NOW()) - hora_llegada)), 0))::int
                    AS espera_segundos,
                distance_km, duration_secs,
                base_fare, distance_fare, tip, total_fare,
                currency, payment_method,
                equipaje, mascota, num_pasajes, vehicle_type, precio_estimado,
                recargo_transferencia,
                request_address, dropoff_address,
                ST_Distance(
                    request_location,
                    ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography
                ) / 1000 AS distance_from_driver_km
            FROM trips
            {where}
            ORDER BY requested_at ASC
            LIMIT %s;
            """,
            [lng, lat, *params, limit],
        )
        rows = [dict(r) for r in cur.fetchall()]
        cur.close()
        return rows


def get_driver_earnings(driver_id: str, from_date: Optional[date] = None, to_date: Optional[date] = None) -> dict:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)

        where = "WHERE driver_id = %s AND status = 'completed'"
        params: list = [driver_id]

        # `completed_at` es un TIMESTAMP *sin* zona que guarda UTC. El corte
        # del dia se calcula en Python (medianoche de Cuba pasada a UTC) y se
        # compara directamente; usar `AT TIME ZONE 'America/Havana'` sobre una
        # columna que ya es UTC corria el dia varias horas y mezclaba viajes de
        # ayer con los de hoy.
        if from_date:
            inicio, _ = rango_dia_utc(from_date)
            where += " AND completed_at >= %s"
            params.append(inicio)
        if to_date:
            _, fin = rango_dia_utc(to_date)
            where += " AND completed_at < %s"
            params.append(fin)

        cur.execute(
            f"""
            SELECT
                COUNT(*) AS total_trips,
                COALESCE(SUM(total_fare), 0) AS total_earnings,
                COALESCE(AVG(total_fare), 0) AS avg_fare,
                COALESCE(SUM(distance_km), 0) AS total_distance_km,
                COALESCE(SUM(duration_secs), 0) AS total_duration_secs
            FROM trips {where};
            """,
            tuple(params),
        )
        row = dict(cur.fetchone())
        cur.close()
        return row


def get_driver_earnings_por_dia(driver_id: str, desde: date, hasta: date) -> list:
    """Ganancias agrupadas por dia local de Cuba, de `hasta` hacia atras.

    Se devuelven solo los dias con viajes; el cliente rellena los huecos con 0.
    """
    if hasta < desde:
        desde, hasta = hasta, desde
    inicio, _ = rango_dia_utc(desde)
    _, fin = rango_dia_utc(hasta)

    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        # `completed_at` es UTC naive: sumarle el desfase de Cuba lo convierte
        # en hora local y el `::date` ya corta a la medianoche correcta.
        cur.execute(
            """
            SELECT
                (completed_at + %s)::date AS dia,
                COUNT(*) AS total_trips,
                COALESCE(SUM(total_fare), 0) AS total_earnings
            FROM trips
            WHERE driver_id = %s
              AND status = 'completed'
              AND completed_at >= %s
              AND completed_at < %s
            GROUP BY 1
            ORDER BY 1 DESC;
            """,
            (timedelta(hours=offset_cuba()), driver_id, inicio, fin),
        )
        filas = [
            {
                "date": r["dia"].isoformat(),
                "trips": int(r["total_trips"] or 0),
                "earnings": float(r["total_earnings"] or 0),
            }
            for r in cur.fetchall()
        ]
        cur.close()
        return filas

# ===================== BONIFICACION DIARIA =====================

# Saldo que se abona al Fondo del chofer cuando supera el umbral de viajes del
# dia. Se paga una sola vez por dia (ver `apply_daily_bonus`).
BONIFICATION_THRESHOLD = 10
BONIFICATION_AMOUNT = 1100

# ===================== COMISION =====================
#
# La comision NUNCA se descuenta del precio que paga el pasajero: `total_fare`
# es el precio final del viaje y se muestra tal cual. Lo que sale de la comision
# es el `Fondo` del chofer en MongoDB.
#
# Regla del 3er viaje: el tercero del dia paga solo el 10% en vez del 15%, y
# una unica vez al dia.
COMMISSION_RATE = 0.15
COMMISSION_DISCOUNT_RATE = 0.10
COMMISSION_DISCOUNT_TRIP = 3

# Etiquetas legibles de las tasas, para el log y las respuestas.
COMMISSION_RATE_LABEL = {0.15: "15%", 0.10: "10%"}


def _etiqueta_tasa(rate) -> str:
    """'%s%%' de la tasa, con los decimales justos.

    Antes se buscaba en `COMMISSION_RATE_LABEL` y solo tenia dos claves. Con la
    comision configurable eso reventaba con KeyError en cuanto el administrador
    pusiera, por ejemplo, 12%.
    """
    try:
        valor = float(rate) * 100
    except (TypeError, ValueError):
        return "0%"
    if abs(valor - round(valor)) < 0.005:
        return "%d%%" % round(valor)
    return ("%s%%" % round(valor, 2)).replace(".", ",")

def get_daily_trip_count(driver_id: str, incluir_actual: bool = False) -> int:
    """Viajes completados hoy por el chofer.

    `incluir_actual=True` suma el viaje que se está cerrando, que aún no está
    commiteado en PostgreSQL. Se usa para congelar la comisión antes del
    COMMIT (Tarea 4) sin cambiar la regla del tercer viaje.
    """
    with get_connection() as conn:
        cur = conn.cursor()
        # `completed_at` es UTC naive. El rango del dia se calcula en Python
        # con la hora oficial de Cuba (ver `tiempo_cuba`) y se compara directo.
        inicio, fin = rango_dia_utc(fecha_cuba())

        cur.execute(
            """
            SELECT COUNT(*) AS trip_count
            FROM trips
            WHERE driver_id = %s
              AND status = 'completed'
              AND completed_at >= %s
              AND completed_at < %s
            """,
            (driver_id, inicio, fin),
        )
        count = int(cur.fetchone()[0] or 0)
        cur.close()
        return count + (1 if incluir_actual else 0)


def apply_daily_bonus(driver_id: str) -> dict:
    """Abono al Fondo cuando el chofer llega al umbral de viajes del dia.

    Los valores salen de Promociones, no de constantes: `BONIFICATION_THRESHOLD` y
    `BONIFICATION_AMOUNT` quedan como respaldo si la tabla todavia no existe, para
    que arrancar sin base de promociones no rompa los viajes.

    Antes el `BONIFICATION_THRESHOLD` de 10 se comparaba con `>`, asi que el bono
    saltaba en el viaje 11 y el administrador que escribiera "10 viajes" en el
    panel contaria hasta 10 esperando algo que no llegaba. Ahora la comparacion es
    `>=`: "10 viajes requeridos" significa que al tenth viaje se paga.
    """
    driver = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
    if not driver:
        raise ValueError(f"Conductor no encontrado: {driver_id}")

    promo = leer_promocion()
    if not promo["bono_chofer_activo"]:
        return {
            "driver_id": driver_id,
            "bonus_applied": False,
            "reason": "Bono de chofer desactivado en Promociones",
            "amount": 0,
        }

    umbral = promo["bono_chofer_viajes_requeridos"]
    monto = promo["bono_chofer_monto"]

    # Usar fecha de Cuba para el bono diario
    now_cuba = datetime.now(CUBA_TZ)
    today_str = now_cuba.strftime("%Y-%m-%d")
    last_bonus_date = driver.get("last_bonus_date")

    if last_bonus_date == today_str:
        return {
            "driver_id": driver_id,
            "bonus_applied": False,
            "reason": "Bonificacion ya aplicada hoy",
            "amount": 0
        }

    daily_trips = get_daily_trip_count(driver_id)
    if daily_trips < umbral:
        return {
            "driver_id": driver_id,
            "bonus_applied": False,
            "reason": f"Viajes insuficientes: {daily_trips}/{umbral}",
            "amount": 0,
            "daily_trips": daily_trips
        }

    saldo_anterior = float(driver.get("Fondo") or 0)
    saldo_nuevo = round(saldo_anterior + float(monto), 2)
    # Condicion atomica: dos viajes que cierren a la vez no pueden pagar el
    # bono dos veces. Antes la fecha se comprobaba fuera del update y el
    # segundo `$inc` entraba aunque el primero ya hubiera puesto la fecha.
    resultado = chofer_coleccion.update_one(
        {"_id": to_mongo_id(driver_id),
         "$or": [
             {"last_bonus_date": {"$exists": False}},
             {"last_bonus_date": {"$ne": today_str}},
         ]},
        {"$inc": {"Fondo": monto},
         "$set": {"last_bonus_date": today_str}}
    )
    if resultado.modified_count == 0:
        return {
            "driver_id": driver_id,
            "bonus_applied": False,
            "reason": "Bonificacion ya aplicada hoy",
            "amount": 0,
        }

    # El bono entra al mismo campo `Fondo` que una recarga, asi que se anota igual
    # que una recarga. Antes no se anotaba nada y el administrador no tenia forma
    # de saber de donde salia cada peso del saldo.
    _registrar_movimiento_bono(driver_id, saldo_anterior, saldo_nuevo, float(monto),
                               today_str, daily_trips)

    return {
        "driver_id": driver_id,
        "bonus_applied": True,
        "reason": f"Bonificacion por {daily_trips} viajes completados",
        "amount": float(monto),
        "daily_trips": daily_trips,
        "umbral": umbral
    }


def _registrar_movimiento_bono(driver_id: str, saldo_anterior: float,
                               saldo_nuevo: float, monto: float,
                               dia: str, viajes: int) -> None:
    """Deja el bono en `wallet_movements` como movimiento tipo `bono`.

    `admin_email` va vacio a proposito: no lo hizo un administrador, lo hizo el
    sistema. `metodo` = 'automatico' y `referencia` = el dia, para poder
    auditar de un vistazo quedia se pago cada bono.
    """
    try:
        with get_connection() as conn:
            cur = conn.cursor()
            cur.execute(
                """
                INSERT INTO wallet_movements
                    (driver_id, tipo, monto, saldo_anterior, saldo_nuevo,
                     metodo, referencia, nota, created_at)
                VALUES (%s, 'bono', %s, %s, %s, 'automatico', %s, %s, NOW())
                """,
                (driver_id, monto, saldo_anterior, saldo_nuevo, dia,
                 "Bono diario por %d viajes completados" % viajes),
            )
            conn.commit()
            cur.close()
    except Exception:
        # Que el saldo se haya abonado es lo importante. Si el movimiento no se
        # guarda, el saldo es correcto igual y avisar por log basta: perder el
        # bono por no poder escribir en el historial seria peor.
        logger.exception("Bono acreditado a %s pero no se pudo registrar el movimiento",
                         driver_id)


def liquidar_comision(precio_bruto, total_cobrado, descuento_total,
                      tasa) -> tuple:
    """Calcula (comision_nominal, comision_cobrada) de un viaje cerrado.

    Regla unica para efectivo, billetera y transferencia:

    * ``comision_nominal > descuento``: la plataforma absorbe el descuento.
      Al chofer se le cobra la comision nominal menos el descuento, de modo
      que conserva ``precio_bruto - comision_nominal``.
    * ``comision_nominal <= descuento`` (incluye comision 0): el chofer asume
      el descuento completo y la comision se cobra sobre lo que realmente
      paga el cliente (``total_cobrado``).

    Con la comision en 0 % el segundo caso siempre gana: un viaje de 1.000
    con 10 % de referido deja 900 al chofer.
    """
    bruto = Decimal(str(precio_bruto))
    cobrado = Decimal(str(total_cobrado))
    descuento = Decimal(str(descuento_total))
    tasa = Decimal(str(tasa))

    nominal = (bruto * tasa).quantize(CENT, rounding=ROUND_HALF_UP)
    if nominal > descuento:
        cobrada = (nominal - descuento).quantize(
            CENT, rounding=ROUND_HALF_UP)
    else:
        cobrada = (cobrado * tasa).quantize(CENT, rounding=ROUND_HALF_UP)

    # El Fondo nunca se descuenta mas de lo que el chofer cobro por el viaje.
    cobrada = max(Decimal("0"), min(cobrada, cobrado))
    return float(nominal), float(cobrada)


def resolve_commission(driver_id: str, tasa_base=None,
                       incluir_actual: bool = False) -> dict:
    """Devuelve la tasa de comision que corresponde al viaje que se esta cerrando.

    La regla del TERCER viaje se mantiene: el tercero del dia paga la mitad de la
    tasa base, y solo una vez al dia. `tasa_base` es la comision que fijo el
    administrador en Promociones; si no se pasa, se usa `COMMISSION_RATE`, que es
    lo que pasaba antes de que existiera la configuracion.

    La tasa del 3er viaje se deriva de la base (`COMMISSION_DISCOUNT_TRIP` = media
    tasa), no es un numero fijo: si el administrador pone la comision en 0 no hay
    mitad que aplicar, y quedaria un 5% fantasma cobrando a los choferes durante
    una promocion de captacion.
    """
    if tasa_base is None:
        tasa_base = Decimal(str(COMMISSION_RATE))
    tasa_base = Decimal(str(tasa_base))

    oid = to_mongo_id(driver_id)
    if not chofer_coleccion.find_one({"_id": oid}):
        raise ValueError(f"Conductor no encontrado: {driver_id}")

    today_str = datetime.now(CUBA_TZ).strftime("%Y-%m-%d")
    daily_trips = get_daily_trip_count(driver_id,
                                       incluir_actual=bool(incluir_actual))
    es_el_tercero = daily_trips == COMMISSION_DISCOUNT_TRIP

    # Media tasa base. Es lo que significa "el 3er viaje paga la mitad". Con
    # comision 0 se queda en 0, que es lo correcto.
    tasa_descuento = (tasa_base * Decimal(str(COMMISSION_DISCOUNT_RATE))
                      / Decimal(str(COMMISSION_RATE))) if tasa_base > 0 else Decimal("0")

    if es_el_tercero and tasa_descuento > 0 and claim_commission_discount(driver_id, today_str):
        rate = tasa_descuento
        motivo = (
            f"3er viaje del dia ({daily_trips}): comision reducida a "
            f"{_etiqueta_tasa(rate)}"
        )
    else:
        rate = tasa_base
        if es_el_tercero:
            motivo = "Descuento del 3er viaje ya consumido hoy"
        else:
            motivo = f"Comision normal (viaje {daily_trips} del dia)"

    return {
        "rate": float(rate),
        "label": _etiqueta_tasa(rate),
        "discount_applied": rate < tasa_base,
        "discount_date": today_str,
        "driver_id": driver_id,
        "trip_of_day": daily_trips,
        "reason": motivo,
    }


def claim_commission_discount(driver_id: str, travel_date: str) -> bool:
    """Intenta reservar el descuento de comision del dia para este viaje.

    Atomico e idempotente: solo la primera petición del día para el chofer
    obtiene el descuento. Prioriza Postgres (`driver_commission_discounts`)
    cuando está disponible para alinear el corte de auxiliares en Mongo; si no,
    usa el campo legacy `last_commission_discount_date` en Mongo.
    """
    # 1) Fuente de verdad en Postgres (si la migración 0004 está aplicada).
    try:
        with get_connection() as conn:
            cur = conn.cursor()
            cur.execute(
                """
                INSERT INTO driver_commission_discounts (driver_id, travel_date)
                VALUES (%s, %s::date)
                ON CONFLICT (driver_id, travel_date) DO NOTHING
                RETURNING 1
                """,
                (str(driver_id), str(travel_date)),
            )
            fila = cur.fetchone()
            conn.commit()
            cur.close()
            if fila is not None:
                # Compatibilidad opcional: reflejar en Mongo solo mientras haya escrituras legacy.
                if wallet_flags.WALLET_LEGACY_MONGO_WRITES:
                    try:
                        chofer_coleccion.update_one(
                            {"_id": to_mongo_id(driver_id)},
                            {"$set": {"last_commission_discount_date": travel_date}},
                        )
                    except Exception:
                        pass
                return True
            # Ya reclamado hoy (en Postgres).
            return False
    except Exception:
        # Tabla/BD no disponible: fallback a comportamiento legacy.
        pass

    # 2) Fallback legacy en Mongo.
    try:
        resultado = chofer_coleccion.find_one_and_update(
            {"_id": to_mongo_id(driver_id),
             "last_commission_discount_date": {"$ne": travel_date}},
            {"$set": {"last_commission_discount_date": travel_date}},
        )
        return resultado is not None
    except Exception:
        return False


def commit_commission(driver_id: str, commission: float, discount_applied: bool,
                      travel_date: str) -> None:
    """Descuenta la comision del `Fondo` del chofer (camino legacy Mongo).

    Con `WALLET_LEGACY_MONGO_WRITES=0` el descuento se refleja vía ledger/outbox
    (`acreditar_chofer_viaje` + worker), por lo que no se toca `Fondo` en Mongo.
    """
    if not wallet_flags.WALLET_LEGACY_MONGO_WRITES:
        return
    try:
        monto = float(commission or 0)
    except Exception:
        monto = 0.0
    if monto <= 0:
        return
    chofer_coleccion.update_one(
        {"_id": to_mongo_id(driver_id)},
        {"$inc": {"Fondo": -monto}},
    )


def registrar_comision_en_fondo(trip_id: str, driver_id: str,
                                comision, metodo: str = "Efectivo") -> None:
    """Anota en `transactions` la comision descontada del Fondo.

    Los pagos con billetera ya crean su propio `commission_charge` en
    `complete_trip`; esto cubre efectivo y transferencia, para que el historial
    del Fondo muestre la misma comision que se ve en el historial de comisiones
    y no quede un descuento invisible.

    Un fallo al anotar no revierte el cobro: el saldo ya es correcto y el
    historial de comisiones se alimenta de `trips`.
    """
    try:
        monto = float(comision or 0)
        if monto <= 0:
            return
        txn = create_transaction(
            trip_id, driver_id, "driver", -monto, "commission_charge",
            payment_gateway=(metodo or "Efectivo").strip().lower())
        update_transaction_status(txn, "completed")
    except Exception:
        logger.exception(
            "No se pudo registrar la comision del viaje %s en el historial",
            trip_id)

#====================== Garnet ===========================

async def update_driver_location(driver_id: str, lon: float, lat: float):
    """Actualiza la posicion de un conductor en tiempo real."""
    await garnet.geoadd("drivers:geo", (lon, lat, driver_id))
    # Cache de la ultima posicion: el cliente la recibe tambien por sondeo,
    # no solo por WebSocket, para que la camara 3D siga funcionando si el
    # canal push se cae. TTL de 120 s: si el chofer deja de reportar caduca.
    try:
        await garnet.set(
            f"driver:pos:{driver_id}", f"{lat},{lon}", ex=120)
    except Exception:
        logger.exception("No se pudo cachear la posicion de %s", driver_id)

async def get_nearby_drivers(lon: float, lat: float, radius_km: float = 3.0):
    """Devuelve lista de (driver_id, distancia_km) ordenados por cercania."""
    res = await garnet.geosearch(
        "drivers:geo", longitude=lon, latitude=lat,
        radius=radius_km, unit="km", withdist=True, sort="ASC"
    )
    return [(r[0], r[1]) for r in res]

async def set_driver_status(driver_id: str, status: str):
    """Establece el estado actual del conductor ('available', 'busy', 'on_trip', etc.)."""
    await garnet.set(f"driver:status:{driver_id}", status)

async def get_driver_status(driver_id: str) -> Optional[str]:
    """Obtiene el estado actual del conductor o None si no existe."""
    return await garnet.get(f"driver:status:{driver_id}")

async def remove_driver_location(driver_id: str):
    """Elimina la ubicacion de un conductor (util al desconectarse)."""
    await garnet.zrem("drivers:geo", driver_id)

async def publish_trip_event(trip_id: str, event: str, extra: dict = None):
    """Publica un evento de viaje en un canal Pub/Sub para notificaciones en tiempo real."""
    msg = {"trip_id": trip_id, "event": event}
    if extra:
        msg.update(extra)
    await garnet.publish(f"trip:{trip_id}:events", json.dumps(msg))


async def mark_driver_declined(trip_id: str, driver_id: str) -> None:
    """Registra que un conductor rechazo la oferta de un viaje.

    El conductor queda excluido de TODAS las rondas de oferta (y del sondeo de
    viajes cercanos) para ESTE trip_id. Como cada solicitud del cliente crea un
    trip_id nuevo, vuelve a ser elegible automaticamente cuando el cliente
    haga una nueva solicitud.
    """
    await garnet.sadd(f"trip:{trip_id}:declined", driver_id)
    await garnet.expire(f"trip:{trip_id}:declined", 3600)


async def filter_declined_trips(trips: list[dict], driver_id: Optional[str]) -> list[dict]:
    """Quita de la lista los viajes que el conductor ya rechazo.

    Sin esto el sondeo de la app (/trips/requested-nearby) le devolveria una y
    otra vez el mismo viaje, porque el viaje sigue en 'requested' esperando a
    otro conductor. La distancia se sigue evaluando en la consulta SQL: solo se
    descartan rechazos, no viajes fuera de radio.
    """
    if not driver_id or not trips:
        return trips

    ids = [str(t.get("trip_id")) for t in trips if t.get("trip_id")]
    if not ids:
        return trips

    # Garnet no soporta MULTI/EXEC sobre sets (cierra la conexion), asi que se
    # usa un pipeline sin transaccion: una sola ida y vuelta con un smismember
    # por viaje.
    pipe = garnet.pipeline(transaction=False)
    for tid in ids:
        pipe.smismember(f"trip:{tid}:declined", driver_id)
    results = await pipe.execute()

    # smismember devuelve una lista [0|1, ...] por viaje.
    declined = {tid for tid, res in zip(ids, results) if res and res[0]}
    if not declined:
        return trips
    return [t for t in trips if str(t.get("trip_id")) not in declined]


# ===================== ASIGNACION AUTOMATICA DE CONDUCTOR =====================

# ===================== OFERTA DE VIAJE A CONDUCTORES CERCANOS =====================
# ===================== CONFIGURACION DE OFERTA / EXPIRACION =====================
# Tiempo TOTAL que un viaje queda 'requested' esperando que alguien lo acepte.
# Pasado ese plazo el job `sweep_expired_trips` lo marca como 'expired' y el
# pasajero ve "No encontramos choferes disponibles" + "Volver a pedir viaje".
# 360 s: el cron externo (cada 60 s) tiene tiempo de avisar por Telegram a los
# 30 s y la administracion dispone de 6 minutos para el despacho manual antes
# de que el viaje se cierre.
#
# Se fija en codigo a proposito y NO se lee del entorno: en Render quedaron
# valores viejos (180/60) de versiones anteriores y hacian que el cliente
# mostrara "0:58" y el chofer "53 s" aunque el codigo ya dijera otra cifra. La
# regla de negocio es una sola ventana de 360 s para todos.
TRIP_ACCEPT_TIMEOUT_SECS = 360

# Tiempo que una OFERTA concreta queda viva para un conductor, es decir lo que
# viaja en `expires_in_secs`. La app lo usa como temporizador local del FSI: si
# el conductor no responde en ese plazo, la oferta se cierra sola.
#
# Es EXACTAMENTE la misma ventana que el viaje: si la oferta muriera antes
# (p. ej. a los 60 s) el viaje seguiria 'requested' y el pasajero esperando
# 360 s sin que ningun conductor pudiera verlo ni aceptarlo.
OFFER_TTL_SECS = TRIP_ACCEPT_TIMEOUT_SECS

_DRIVER_VEHICLE_KEYS = ("vehicle_type", "type_vehicle", "type")

_ACCENTS = str.maketrans("áàäâãéèëêíìïîóòöôõúùüûñç", "aaaaaeeeeiiiiooooouuuunc")


def _offer_expired(trip: dict) -> bool:
    """True si la oferta del viaje ya supero `OFFER_TTL_SECS`.

    Se mide contra `requested_at` y con el reloj del servidor, la misma base
    que usa `_offer_secs_left`. Asi el filtro del sondeo, el temporizador de la
    app y la aceptacion hablan siempre del mismo plazo.
    """
    requested_at = trip.get("requested_at")
    if not requested_at:
        return False
    now = datetime.now(timezone.utc)
    if requested_at.tzinfo is None:
        requested_at = requested_at.replace(tzinfo=timezone.utc)
    return (now - requested_at).total_seconds() > OFFER_TTL_SECS


async def _expire_trip_now(trip_id: str) -> bool:
    """Marca el viaje como expirado si aun sigue en 'requested'.

    Se usa cuando alguien intenta aceptar una oferta vencida: en vez de dejarla
    en 'requested' hasta el barrido (cada 15 s, con la ventana de 360 s), se
    cierra en el acto.
    """
    with get_connection() as conn:
        cur = conn.cursor()
        try:
            cur.execute(
                """
                UPDATE trips
                   SET status = 'expired', completed_at = NOW()
                 WHERE trip_id = %s AND status = 'requested'
                 RETURNING trip_id;
                """,
                (trip_id,),
            )
            row = cur.fetchone()
            conn.commit()
        except Exception:
            conn.rollback()
            raise
        finally:
            cur.close()

    if row:
        await publish_trip_event(trip_id, "trip_expired", {"reason": "offer_ttl"})
        return True
    return False


def _normalize_vehicle_type(value) -> Optional[str]:
    """Normaliza un tipo de vehiculo para poder compararlo.

    El registro de choferes guarda el valor como lo escribe la persona
    ('Basico', 'Basico'), mientras que las tarifas y los viajes usan
    'basico'. Sin normalizar, la oferta nunca coincide y `get_tariff`
    no encuentra la tarifa.
    """
    if value is None:
        return None
    text = str(value).strip().translate(_ACCENTS).lower()
    return text or None


METODOS_PAGO = ("Efectivo", "Billetera", "Transferencia")


def _normalizar_metodo_pago(value) -> str:
    """Nombre canonico del metodo de pago.

    La app manda 'Billetera'/'Transferencia'/'Efectivo', pero se aceptan alias
    en minusculas para que una llamada directa a la API no rompa el cierre.
    """
    texto = str(value or "").strip().translate(_ACCENTS).lower()
    if texto in ("", "efectivo", "cash"):
        return "Efectivo"
    if texto in ("billetera", "wallet", "saldo", "fondo"):
        return "Billetera"
    if texto in ("transferencia", "transfer", "banco", "zelle"):
        return "Transferencia"
    raise ValueError(
        "Metodo de pago no valido. Use Efectivo, Billetera o Transferencia.")


def _digitos_telefono(valor) -> str:
    return "".join(c for c in str(valor or "") if c.isdigit())


def _buscar_por_telefono(coleccion, telefono):
    """Busca un usuario por telefono sin depender del formato guardado.

    Compara los ultimos 8 digitos: en Cuba el numero local tiene 8 y el
    prefijo (+53) se escribe de mil formas. Devuelve el documento o None.
    """
    digitos = _digitos_telefono(telefono)
    if len(digitos) < 7:
        return None
    ultimos = digitos[-8:]
    try:
        return coleccion.find_one(
            {"numero_de_telefono": {"$regex": ultimos + "$"}})
    except Exception:
        logger.exception("No se pudo buscar por telefono %s", telefono)
        return None


def _telefono_visible(valor) -> Optional[str]:
    """Telefono con prefijo internacional para los historiales.

    La logica vive en `services.telefono.formato_telefono` (la comparten los
    historiales, la billetera y la tabla de clientes del panel).
    """
    return formato_telefono(valor)


def _driver_vehicle_type(doc: dict) -> Optional[str]:
    """Extrae el tipo de vehiculo (normalizado) de un documento de chofer.

    El documento guarda el tipo en distintos sitios segun como se creo:
    - `vehicle.servicio` (esquema del registro de choferes)
    - `vehicle.type`
    - `vehicle_type` / `type_vehicle` a nivel raiz
    """
    if not doc:
        return None
    vehicle = doc.get("vehicle") or {}
    if not isinstance(vehicle, dict):
        vehicle = {}
    for value in (
        doc.get("vehicle_type"),
        doc.get("type_vehicle"),
        vehicle.get("servicio"),
        vehicle.get("type"),
    ):
        normalized = _normalize_vehicle_type(value)
        if normalized:
            return normalized
    return None


async def offer_trip_to_nearby_drivers(
    trip_id: str,
    request_lat: float,
    request_lng: float,
    vehicle_type: str = "basico",
    radius_km: float = 3.0,
    offer_ttl_secs: int | None = None,
) -> list[dict]:
    """
    Busca conductores 'available' en un radio y les ENVIA UNA OFERTA.
    NO asigna el viaje. El viaje permanece en 'requested'.
    Filtra por vehicle_type para que solo reciban la oferta choferes cuyo
    vehiculo coincida con el solicitado.
    Retorna la lista de conductores notificados.
    """
    vehicle_type = _normalize_vehicle_type(vehicle_type) or "basico"
    if offer_ttl_secs is None:
        offer_ttl_secs = OFFER_TTL_SECS

    # Embudo unico de salida de ofertas (creacion y reintentos): si el viaje ya
    # no esta 'requested' o su oferta vencio, no se publica nada. Sin esto el
    # reintento seguia ofertando viajes que la app ya no podia aceptar.
    trip = get_trip(trip_id)
    if not trip or trip.get("status") != "requested" or _offer_expired(trip):
        return []
    offer_ttl_secs = min(offer_ttl_secs, _offer_secs_left(trip))
    if offer_ttl_secs <= 0:
        return []

    nearby = await get_nearby_drivers(request_lng, request_lat, radius_km)

    offered = []
    for driver_id, dist_km in nearby:
        # 1. Debe estar 'available' en Garnet
        status = await get_driver_status(driver_id)
        if status != "available":
            continue

        # 2. Debe existir en MongoDB y tener el vehicle_type solicitado
        doc = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
        if not doc:
            continue
        driver_vehicle = _driver_vehicle_type(doc)
        if driver_vehicle != _normalize_vehicle_type(vehicle_type):
            continue

        # 3. Evitar re-ofertar al mismo chofer en la misma ronda
        already = await garnet.sismember(f"trip:{trip_id}:offered", driver_id)
        if already:
            continue

        # 4. Registrar la oferta (TTL para limpieza automatica)
        await garnet.sadd(f"trip:{trip_id}:offered", driver_id)
        await garnet.expire(f"trip:{trip_id}:offered", 3600)

        # 5. Notificar al chofer por SU canal
        await garnet.publish(f"driver:{driver_id}:offers", json.dumps({
            "trip_id": trip_id,
            "event": "trip_offer",
            "pickup": {"lat": request_lat, "lng": request_lng},
            "vehicle_type": vehicle_type,
            "distance_to_pickup_km": round(dist_km, 2),
            "expires_in_secs": offer_ttl_secs,
            # Mismo precio que ve el pasajero (fila `trips.precio_estimado`,
            # ya corregida para pasar por la zona especial y el coeficiente).
            # NUMERIC llega como Decimal de Pydantic/psycopg2: OJO con
            # `json.dumps`, que no serializa Decimal a si mismo (ese noqa
            # causaba un 500 en POST /trips con chofers cercanos).
            "precio_estimado": float(trip.get("precio_estimado") or 0),
            "currency": "CUP",
        }))

        # 6. Notificar tambien al canal del viaje (para que el cliente vea el dispatch)
        await publish_trip_event(trip_id, "trip_offered", {
            "driver_id": driver_id,
            "distance_km": round(dist_km, 2),
        })

        offered.append({"driver_id": driver_id, "distance_km": round(dist_km, 2)})

    return offered

# ===================== TRANSACTIONS =====================

def create_transaction(
    trip_id: Optional[str],
    user_id: str,
    user_type: str,
    amount: float,
    transaction_type: str,
    payment_gateway: Optional[str] = None,
    gateway_reference: Optional[str] = None,
) -> str:
    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            """
            INSERT INTO transactions (
                trip_id, user_id, user_type, amount,
                transaction_type, payment_gateway, gateway_reference
            ) VALUES (%s, %s, %s, %s, %s, %s, %s)
            RETURNING transaction_id;
            """,
            (trip_id, user_id, user_type, amount, transaction_type, payment_gateway, gateway_reference),
        )
        transaction_id = cur.fetchone()[0]
        conn.commit()
        cur.close()
        return transaction_id


def update_transaction_status(transaction_id: str, status: str) -> bool:
    valid_statuses = ["pending", "completed", "failed"]
    if status not in valid_statuses:
        raise ValueError(f"Status invalido. Opciones validas: {valid_statuses}")

    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            "UPDATE transactions SET status = %s WHERE transaction_id = %s",
            (status, transaction_id),
        )
        affected = cur.rowcount
        conn.commit()
        cur.close()
        return affected > 0


def get_transaction(transaction_id: str) -> Optional[dict]:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute("SELECT * FROM transactions WHERE transaction_id = %s", (transaction_id,))
        row = cur.fetchone()
        cur.close()
        if row:
            row = dict(row)
        return row


def get_transactions_by_trip(trip_id: str) -> list[dict]:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute("SELECT * FROM transactions WHERE trip_id = %s ORDER BY created_at DESC", (trip_id,))
        rows = [dict(r) for r in cur.fetchall()]
        cur.close()
        return rows


def get_transactions_by_user(user_id: str, user_type: str, limit: int = 50) -> list[dict]:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            "SELECT * FROM transactions WHERE user_id = %s AND user_type = %s ORDER BY created_at DESC LIMIT %s",
            (user_id, user_type, limit),
        )
        rows = [dict(r) for r in cur.fetchall()]
        cur.close()
        return rows


# ===================== DRIVER PAYOUTS =====================

def create_driver_payout(
    driver_id: str,
    period_start: date,
    period_end: date,
    total_earnings: float,
    commission: float,
    net_amount: float,
) -> str:
    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            """
            INSERT INTO driver_payouts (
                driver_id, period_start, period_end,
                total_earnings, commission, net_amount
            ) VALUES (%s, %s, %s, %s, %s, %s)
            RETURNING payout_id;
            """,
            (driver_id, period_start, period_end, total_earnings, commission, net_amount),
        )
        payout_id = cur.fetchone()[0]
        conn.commit()
        cur.close()
        return payout_id


def update_payout_status(payout_id: str, status: str) -> bool:
    valid_statuses = ["pending", "processing", "completed", "cancelled"]
    if status not in valid_statuses:
        raise ValueError(f"Status invalido. Opciones validas: {valid_statuses}")

    with get_connection() as conn:
        cur = conn.cursor()
        try:
            if status == "completed":
                cur.execute(
                    """
                    UPDATE driver_payouts
                       SET status = 'completed', paid_at = COALESCE(paid_at, %s)
                     WHERE payout_id = %s AND status <> 'completed'
                 RETURNING driver_id, net_amount
                    """,
                    (datetime.now(timezone.utc), payout_id),
                )
                row = cur.fetchone()
                if row:
                    try:
                        from app.money import a_cents
                        from app.outbox.events import DriverPayoutV1, encolar
                        driver_id, net_amount = row[0], row[1]
                        monto_cents = a_cents(net_amount or 0)
                        if monto_cents > 0:
                            encolar(
                                conn,
                                event_type="driver.payout",
                                aggregate_type="driver",
                                aggregate_id=str(driver_id),
                                payload=DriverPayoutV1(
                                    payout_id=str(payout_id),
                                    driver_id=str(driver_id),
                                    monto_cents=int(monto_cents),
                                    mongo_aplicado=True,
                                    descripcion="Liquidación completada",
                                ),
                                cur=cur,
                            )
                    except Exception:
                        logger.exception(
                            "update_payout_status: no se pudo encolar driver.payout %s",
                            payout_id,
                        )
                    conn.commit()
                    return True
                # Ya estaba completada o no existe.
                cur.execute(
                    "SELECT 1 FROM driver_payouts WHERE payout_id = %s",
                    (payout_id,),
                )
                exists = cur.fetchone() is not None
                conn.commit()
                return exists
            else:
                cur.execute(
                    "UPDATE driver_payouts SET status = %s WHERE payout_id = %s",
                    (status, payout_id),
                )
                affected = cur.rowcount
                conn.commit()
                return affected > 0
        finally:
            cur.close()


def get_payout(payout_id: str) -> Optional[dict]:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute("SELECT * FROM driver_payouts WHERE payout_id = %s", (payout_id,))
        row = cur.fetchone()
        cur.close()
        if row:
            row = dict(row)
        return row


def get_payouts_by_driver(driver_id: str, limit: int = 50) -> list[dict]:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            "SELECT * FROM driver_payouts WHERE driver_id = %s ORDER BY period_start DESC LIMIT %s",
            (driver_id, limit),
        )
        rows = [dict(r) for r in cur.fetchall()]
        cur.close()
        return rows


def get_pending_payouts(limit: int = 50) -> list[dict]:
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            "SELECT * FROM driver_payouts WHERE status = 'pending' ORDER BY period_start ASC LIMIT %s",
            (limit,),
        )
        rows = [dict(r) for r in cur.fetchall()]
        cur.close()
        return rows




# ===================== PYDANTIC MODELS =====================

class TripCreate(BaseModel):
    client_id: str
    driver_id: Optional[str] = None  # Opcional: si no se proporciona, se asigna automaticamente
    request_lat: float
    request_lng: float
    dropoff_lat: float
    dropoff_lng: float
    num_pasajes: int = 1
    equipaje: bool = False
    mascota: bool = False
    vehicle_type: str = "basico"
    base_fare: Optional[float] = None
    request_address: Optional[str] = None
    dropoff_address: Optional[str] = None
    # Efectivo | Billetera | Transferencia. Default: el flujo historico.
    payment_method: str = "Efectivo"
    # TRUE cuando el pasajero vuelve a pedir un viaje que expiro. El backend
    # aplica el recargo del 10 % sobre el precio calculado.
    is_retry: bool = False

class TripEstimateRequest(BaseModel):
    request_lat: float
    request_lng: float
    dropoff_lat: float
    dropoff_lng: float
    vehicle_type: str = "basico"
    client_id: Optional[str] = None

class TripStatusUpdate(BaseModel):
    status: str

class PickupLocation(BaseModel):
    lat: float
    lng: float

class DropoffLocation(BaseModel):
    lat: float
    lng: float

class TripComplete(BaseModel):
    dropoff_lat: float
    dropoff_lng: float
    tip: float = 0
    # Distancia realmente recorrida, acumulada por la app del chofer mientras
    # el viaje estuvo en curso. Si falta, el backend usa la traza de Traccar o
    # la estimacion guardada, en ese orden.
    traveled_km: Optional[float] = None
    # Campos legacy: se ignoran en el backend, se mantienen por compatibilidad
    distance_km: Optional[float] = None
    duration_secs: Optional[int] = None
    completed_at: Optional[str] = None
    idempotency_key: Optional[str] = None
    base_fare: Optional[float] = None
    distance_fare: Optional[float] = None
    total_fare: Optional[float] = None
    currency: str = "CUP"
    payment_method: Optional[str] = None

class TransactionCreate(BaseModel):
    trip_id: str
    user_id: str
    user_type: str
    amount: float
    transaction_type: str
    payment_gateway: Optional[str] = None
    gateway_reference: Optional[str] = None

class TransactionStatusUpdate(BaseModel):
    status: str

class TransferCreate(BaseModel):
    # Compatibilidad: la app antigua mandaba email. El identificador principal
    # del sistema es el telefono, asi que se acepta cualquiera de los dos.
    to_driver_email: Optional[str] = None
    to_driver_phone: Optional[str] = None
    amount: float


class ClientTransferCreate(BaseModel):
    to_client_phone: str
    amount: float

class DriverPayoutCreate(BaseModel):
    driver_id: str
    period_start: date
    period_end: date
    total_earnings: float
    commission: float
    net_amount: float

class PayoutStatusUpdate(BaseModel):
    status: str

class EarningsQuery(BaseModel):
    driver_id: str
    from_date: Optional[date] = None
    to_date: Optional[date] = None


# ===================== ENDPOINTS: TRIPS =====================

@router.post("/trips", status_code=201)
async def api_create_trip(body: TripCreate, background: BackgroundTasks):
    """
    Crea un viaje. Dos flujos posibles:

    1) Con driver_id -> asignacion manual: verifica que el chofer este 'available'
       y crea el viaje con estado 'accepted'.

    2) Sin driver_id -> oferta automatica: crea el viaje con estado 'requested'
       y notifica a los conductores cercanos que coincidan con el vehicle_type.
       El viaje permanece 'requested' hasta que un chofer llame a
       POST /trips/{trip_id}/accept?driver_id=...
    """
    # ---- Flujo 1: el cliente ya eligio chofer ----
    if body.driver_id is not None:
        status = await get_driver_status(body.driver_id)
        if status != "available":
            raise HTTPException(
                status_code=400,
                detail=f"El conductor no esta disponible (estado: {status}).",
            )

    # ---- Crear el viaje en PostgreSQL ----
    try:
        result = create_trip(
            client_id=body.client_id,
            driver_id=body.driver_id,
            request_lat=body.request_lat,
            request_lng=body.request_lng,
            dropoff_lat=body.dropoff_lat,
            dropoff_lng=body.dropoff_lng,
            equipaje=body.equipaje,
            mascota=body.mascota,
            vehicle_type=body.vehicle_type,
            num_pasajes=body.num_pasajes,
            base_fare=body.base_fare,
            request_address=body.request_address,
            dropoff_address=body.dropoff_address,
            payment_method=body.payment_method,
            is_retry=body.is_retry,
        )
    except SaldoInsuficiente as e:
        # 402 Payment Required: el viaje NO se creo (rollback de la misma
        # transaccion que lo insertaba).
        logger.info("Viaje rechazado por saldo insuficiente: %s", body.client_id)
        raise HTTPException(status_code=402, detail={
            "code": "saldo_insuficiente",
            "mensaje": str(e),
            "requerido_cents": e.requerido_cents,
            "disponible_cents": e.disponible_cents,
        })
    except (MontoInvalido, EstadoViajeInvalido) as e:
        raise HTTPException(status_code=400, detail=str(e))
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))
    except Exception as e:
        logger.exception("Error creando viaje para cliente %s", body.client_id)
        raise HTTPException(status_code=500, detail="Error interno creando el viaje")

    trip_id = result["trip_id"]

    # ---- Flujo 1 (continuacion): chofer elegido manualmente ----
    if body.driver_id is not None:
        await set_driver_status(body.driver_id, "busy")
        await publish_trip_event(trip_id, "trip_accepted", {
            "client_id": body.client_id,
            "driver_id": body.driver_id,
        })
        return {
            **result,
            "message": "Viaje creado con el conductor seleccionado",
        }

    # ---- Flujo 2: oferta automatica a choferes cercanos ----
    offered = await offer_trip_to_nearby_drivers(
        trip_id=trip_id,
        request_lat=body.request_lat,
        request_lng=body.request_lng,
        vehicle_type=body.vehicle_type,
        radius_km=3.0,
    )

    if offered:
        return {
            **result,                       # driver_id=None, status='requested'
            "drivers_offered": len(offered),
            "message": (
                f"Viaje creado. Ofertado a {len(offered)} conductor(es). "
                "Esperando aceptacion."
            ),
        }

    # ---- Sin choferes disponibles: encolar reintentos ----
    await publish_trip_event(trip_id, "trip_requested_no_driver", {
        "client_id": body.client_id,
        "request_lat": body.request_lat,
        "request_lng": body.request_lng,
        "vehicle_type": body.vehicle_type,
    })
    background.add_task(
        _retry_offer_trip,
        trip_id,
        body.request_lat,
        body.request_lng,
        body.vehicle_type,      # <- propagar vehicle_type
    )
    return {
        **result,
        "drivers_offered": 0,
        "message": "Viaje creado. No hay conductores cercanos. Reintentando...",
    }


@router.post("/trips/estimate")
async def api_estimate_trip(body: TripEstimateRequest):
    """
    Calcula la tarifa estimada sin crear el viaje.
    Usa la misma distancia (PostGIS) y la misma formula que POST /trips,
    con las tarifas vigentes y las reglas horarias del backend.
    """
    try:
        return estimate_trip_price(
            request_lat=body.request_lat,
            request_lng=body.request_lng,
            dropoff_lat=body.dropoff_lat,
            dropoff_lng=body.dropoff_lng,
            vehicle_type=body.vehicle_type,
            client_id=body.client_id,
        )
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))
    except Exception as e:
        logger.exception("Error estimando precio")
        raise HTTPException(status_code=500, detail="Error calculando la tarifa estimada")


class EstimateAllRequest(BaseModel):
    request_lat: float
    request_lng: float
    dropoff_lat: float
    dropoff_lng: float
    client_id: Optional[str] = None


@router.post("/trips/estimate-all")
async def api_estimate_all(body: EstimateAllRequest):
    """Calcula precios para los 4 vehículos en una sola llamada."""
    try:
        return estimate_all_vehicles(
            request_lat=body.request_lat,
            request_lng=body.request_lng,
            dropoff_lat=body.dropoff_lat,
            dropoff_lng=body.dropoff_lng,
            client_id=body.client_id,
        )
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))
    except Exception as e:
        logger.exception("Error estimando todos los vehículos")
        raise HTTPException(status_code=500, detail="Error calculando tarifas")


async def _retry_offer_trip(
    trip_id: str,
    request_lat: float,
    request_lng: float,
    vehicle_type: str = "basico",
    max_retries: int = 3,
    delay_secs: int = 5,
):
    """
    Reintenta OFERTAR un conductor al viaje con delays progresivos y radio expandido.
    Se ejecuta como BackgroundTask para no bloquear la respuesta al cliente.
    """
    import asyncio
    for attempt in range(1, max_retries + 1):
        await asyncio.sleep(delay_secs * attempt)  # backoff progresivo: 5s, 10s, 15s

        # Verificar que el viaje sigue en estado 'requested' (no fue aceptado ni cancelado)
        trip = get_trip(trip_id)
        if not trip or trip["status"] != "requested":
            return

        # El reintento tampoco puede resucitar una oferta vencida.
        if _offer_expired(trip):
            logger.info("Viaje %s ya no se oferta: su oferta vencio", trip_id)
            return

        # Expandir radio en cada intento: 3km -> 5.5km -> 8km
        radius = 3.0 + (attempt - 1) * 2.5
        offered = await offer_trip_to_nearby_drivers(
            trip_id=trip_id,
            request_lat=request_lat,
            request_lng=request_lng,
            vehicle_type=vehicle_type,
            radius_km=radius,
        )
        if offered:
            logger.info(
                "Viaje %s ofertado a %d nuevos choferes (intento %d, radio %.1f km)",
                trip_id, len(offered), attempt, radius,
            )

    logger.warning("Viaje %s sin aceptacion tras %d reintentos", trip_id, max_retries)
    # Avisar al cliente que nadie acepto (puede cancelar o seguir esperando)
    await publish_trip_event(trip_id, "trip_no_driver_available")
    
    
@router.get("/trips/requested-nearby")
async def api_get_requested_trips_nearby(
    lat: float,
    lng: float,
    radius_km: float = Query(5.0, ge=0.5, le=50),
    limit: int = Query(20, le=100),
    driver_id: Optional[str] = Query(
        None,
        description="Si se envia, se excluyen los viajes que este conductor ya rechazo",
    ),
    vehicle_type: Optional[str] = Query(
        None,
        description=(
            "Tipo de vehiculo del conductor, obligatorio en la practica. Solo "
            "devuelve viajes que piden EXACTAMENTE ese tipo: es lo que evita que "
            "un chofer con moto vea ofertas de un viaje 'confort'. Si no se envia, "
            "no devuelve nada, porque un filtro que se salta cuando falta un dato "
            "dejaria ver todas las ofertas."
        ),
    ),
):
    """
    Retorna viajes en estado 'requested' (sin conductor asignado) cercanos a
    la ubicacion del conductor. Usa la funcion existente get_nearby_requested_trips().
    Permite a los choferes ver viajes disponibles para aceptar.
    Los rechazos del conductor se filtran aqui para que un viaje rechazado no
    le vuelva a salir: solo reaparece con una solicitud nueva del cliente.

    Tambien se filtra por `vehicle_type`: el conductor declara con que vehiculo
    sale y solo le llegan los viajes de ese tipo. Sin este filtro el sondeo
    devolvia TODO lo que hubiera alrededor, y un chofer de moto se encontraba
    ofertas de un viaje 'confort' que no podia atender.
    """
    trips = get_nearby_requested_trips(
        lat, lng, radius_km, limit, vehicle_type=vehicle_type,
        driver_id=driver_id,
    )
    trips = await filter_declined_trips(trips, driver_id)
    # Enriquecer con datos del cliente desde MongoDB
    enriched = []
    for trip in trips:
        client_doc = cliente_coleccion.find_one({"_id": to_mongo_id(trip["client_id"])})
        entry = {
            **trip,
            "client_name": None,
            "client_rating": None,
            "client_phone": None,
            # Desglose para la oferta del chofer: se usa primero promo y luego
            # saldo real; el excedente se paga por el metodo del viaje.
            "campana_promocional": False,
            "saldo_promocional_usado": 0.0,
            "saldo_real_usado": 0.0,
            "pago_billetera_total": 0.0,
            "monto_excedente": 0.0,
            "metodo_pago_excedente": None,
            "monto_billetera_chofer": 0.0,
            "monto_restante": 0.0,
            "bono_chofer_campana": 0.0,
        }
        if client_doc:
            profile = client_doc.get("profile", {})
            entry["client_name"] = _client_display_name(client_doc)
            entry["client_rating"] = profile.get("rating")
            entry["client_phone"] = _client_phone(client_doc)
            precio = float(trip.get("precio_estimado") or 0)
            metodo = _normalizar_metodo_pago(trip.get("payment_method"))
            mixto = calcular_pago_mixto(
                precio, client_doc, metodo,
                distancia_km=trip.get("distance_km"))
            entry.update({
                "campana_promocional": mixto["campana_promocional"],
                "saldo_promocional_usado": mixto["saldo_promocional_usado"],
                "saldo_real_usado": mixto["saldo_real_usado"],
                "pago_billetera_total": mixto["pago_billetera_total"],
                "monto_excedente": mixto["monto_excedente"],
                "metodo_pago_excedente": mixto["metodo_pago_excedente"],
                "monto_billetera_chofer": mixto["monto_billetera_chofer"],
                "monto_restante": mixto["monto_excedente"],
                "bono_chofer_campana": mixto["bono_chofer_campana"],
            })
        # Segundos que le quedan al viaje para que un conductor lo acepte.
        # La app NO debe calcularlo con su propio reloj: si el dispositivo
        # va adelantado se descartaria la oferta antes de mostrarse.
        entry["offer_expires_in_secs"] = _offer_secs_left(trip)
        enriched.append(entry)
    return enriched


def _offer_secs_left(trip: dict) -> int:
    """Segundos restantes de oferta, calculados con el reloj del servidor.

    Se mide contra ``OFFER_TTL_SECS`` y no contra
    ``TRIP_ACCEPT_TIMEOUT_SECS``: son dos cosas distintas. El primero es el
    plazo que el conductor ve en la pantalla y del que nace el aviso de
    pantalla completa. El segundo es la ventana de margen para aceptar un viaje
    que ya esta en curso, que tiene que ser mas amplia.

    Si se mezclaran, la appcerraria el aviso a los 60 s y volveria a recibir la
    misma oferta en el siguiente sondeo, encadenando avisos de un viaje que el
    conductor ya dio por perdido.
    """
    requested_at = trip.get("requested_at")
    if not requested_at:
        return OFFER_TTL_SECS
    now = datetime.now(timezone.utc)
    if requested_at.tzinfo is None:
        requested_at = requested_at.replace(tzinfo=timezone.utc)
    elapsed = (now - requested_at).total_seconds()
    return max(0, int(OFFER_TTL_SECS - elapsed))


@router.get("/trips/{trip_id}")
async def api_get_trip(trip_id: str):
    trip = get_trip(trip_id)
    if not trip:
        raise HTTPException(status_code=404, detail="Viaje no encontrado")

    # Expiración perezosa: si el barrido de 15 s aun no paso, el primer sondeo
    # despues de los 360 s cierra el viaje en el acto para que el pasajero vea
    # "Volver a pedir viaje" sin esperar al job.
    if trip.get("status") == "requested" and _offer_expired(trip):
        await _expire_trip_now(trip_id)
        trip = get_trip(trip_id) or trip

    # Contrato tarifario congelado para el cierre sin conexion: se crea una
    # sola vez al entrar el viaje en curso y se entrega a la app del chofer.
    if (trip.get("status") in (
            "accepted", "driver_on_the_way", "driver_arrived", "in_progress")
            and not trip.get("fare_contract")):
        contrato = _guardar_contrato_tarifario(trip_id)
        if contrato:
            trip["fare_contract"] = contrato

    # Enriquecer con datos del pasajero desde MongoDB (nombre y telefono).
    trip["client_name"] = None
    trip["client_phone"] = None
    if trip.get("client_id"):
        client_doc = cliente_coleccion.find_one({"_id": to_mongo_id(trip["client_id"])})
        trip["client_name"] = _client_display_name(client_doc)
        trip["client_phone"] = _client_phone(client_doc)

    # Datos del CHOFER para la app del pasajero: el recibo muestra el nombre
    # (no el id) y con el telefono puede llamar o abrir WhatsApp.
    trip["driver_name"] = None
    trip["driver_phone"] = None
    trip["driver_profile_picture_url"] = None
    trip["driver_vehicle_model"] = None
    trip["driver_vehicle_plate"] = None
    # Un viaje recien solicitado todavia no tiene chofer. Sin este valor la
    # consulta del cliente (`GET /trips/{id}`) reventaba con NameError al
    # buscar la foto, y la app se quedaba en el spinner para siempre.
    chofer_doc = None
    if trip.get("driver_id"):
        chofer_doc = chofer_coleccion.find_one({"_id": to_mongo_id(trip["driver_id"])})
        trip["driver_name"] = _chofer_display_name(chofer_doc)
        trip["driver_phone"] = _chofer_phone(chofer_doc)

    # Desglose de pago para el chofer (oferta/activo/recibo en vivo): usa
    # promo + saldo real. Si el viaje ya esta cerrado, se reconstruye desde
    # los valores guardados; si no, se estima con el saldo actual del cliente.
    try:
        metodo = _normalizar_metodo_pago(trip.get("payment_method"))
    except Exception:
        metodo = "Efectivo"
    if trip.get("status") == "completed":
        total = float(trip.get("total_fare") or 0)
        monto_excedente = float(trip.get("monto_cobrado") or 0)
        bono = float(trip.get("bono_chofer_campana") or 0)
        promo_usado = float(trip.get("saldo_promocional_usado") or 0)
        pago_billetera_total = max(0.0, round(total - monto_excedente, 2))
        monto_billetera_chofer = round(pago_billetera_total + bono, 2)
        metodo_excedente = (metodo if monto_excedente > 0 and metodo in ("Efectivo", "Transferencia") else None)
        trip.update({
            "monto_excedente": round(monto_excedente, 2),
            "metodo_pago_excedente": metodo_excedente,
            "monto_billetera_chofer": monto_billetera_chofer,
            "abono_billetera": monto_billetera_chofer,
            "pago_billetera_total": pago_billetera_total,
        })
    else:
        # El desglose de pago sigue al precio con tiempo del sondeo, no al de
        # la cotizacion inicial: si no, el chofer veia el precio nuevo arriba
        # y un excedente calculado con el precio viejo abajo.
        precio = float(trip.get("precio_provisional")
                       or trip.get("precio_estimado") or 0)
        client_doc = (cliente_coleccion.find_one({"_id": to_mongo_id(trip["client_id"])})
                      if trip.get("client_id") else None)
        mixto = calcular_pago_mixto(
            precio, client_doc, metodo,
            distancia_km=trip.get("distance_km"))
        trip.update({
            "campana_promocional": mixto["campana_promocional"],
            "saldo_promocional_usado": mixto["saldo_promocional_usado"],
            "saldo_real_usado": mixto["saldo_real_usado"],
            "pago_billetera_total": mixto["pago_billetera_total"],
            "monto_excedente": mixto["monto_excedente"],
            "metodo_pago_excedente": mixto["metodo_pago_excedente"],
            "monto_billetera_chofer": mixto["monto_billetera_chofer"],
            "monto_restante": mixto["monto_excedente"],
            "bono_chofer_campana": mixto["bono_chofer_campana"],
            "abono_billetera": mixto["monto_billetera_chofer"],
        })

        # Foto de perfil: el registro guarda una foto `rostro` (en Cloudinary
        # o en disco); se sirve por `/trips/{id}/driver-photo`. Solo se anuncia
        # la URL si la foto existe de verdad, para que la app no pinte un
        # icono roto.
        foto_ref = _chofer_foto_perfil(chofer_doc)
        if foto_ref and (foto_ref.get("url") or os.path.isfile(
                os.path.join(_FOTOS_CHOFER_DIR, foto_ref["archivo"]))):
            trip["driver_profile_picture_url"] = (
                "/trips/%s/driver-photo" % trip_id)

        # Marca/modelo del vehiculo del chofer para la tarjeta del pasajero.
        vehiculo = (chofer_doc or {}).get("vehicle") or {}
        marca = str(vehiculo.get("Marca") or "").strip()
        modelo = str(vehiculo.get("model") or "").strip()
        chapa = str(vehiculo.get("chapa") or "").strip()
        if not modelo and trip.get("driver_id"):
            # Respaldo: el vehiculo aprobado y activo de Mi Garaje. Solo si ya
            # hay chofer: en `requested` no existe la clave driver_id.
            activo = vehiculo_activo_de(trip["driver_id"]) or {}
            marca = marca or str(activo.get("marca") or "").strip()
            modelo = modelo or str(activo.get("modelo") or "").strip()
            chapa = chapa or str(activo.get("matricula") or "").strip()
        trip["driver_vehicle_model"] = (
            " ".join(filter(None, [marca, modelo])) or None)
        trip["driver_vehicle_plate"] = chapa or None

    # Hora legible en hora de Cuba: completado_at/requested_at estan en UTC.
    for campo in ("requested_at", "started_at", "completed_at"):
        valor = trip.get(campo)
        if valor:
            try:
                trip[f"{campo}_local"] = (
                    valor.replace(tzinfo=timezone.utc)
                    .astimezone(CUBA_TZ)
                    .strftime("%d/%m/%Y %H:%M")
                )
            except (TypeError, ValueError):
                trip[f"{campo}_local"] = None

    # Los minutos de cortesía viajan con el viaje para que el chofer pueda
    # pintar el contador sin tener que recordar un número que el administrador
    # puede cambiar en cualquier momento.
    trip["tiempo_espera_cortesia_minutos"] = _cortesia_minutos_actual()

    # Reloj del viaje: lo pide la app del chofer para contar el tiempo real
    # desde que se pulso "Iniciar viaje" con el reloj del servidor, no con el
    # del telefono. `started_at` ya viaja serializado por FastAPI; esta copia
    # explicita es la que consume `TripOffer`.
    inicio = trip.get("started_at") or trip.get("requested_at")
    trip["hora_inicio_viaje"] = inicio.isoformat() if inicio else None

    # Precio PROVISIONAL con el tiempo transcurrido hasta ahora. Solo para
    # viajes vivos: en los cerrados el precio definitivo es `total_fare`.
    if trip.get("status") in (
            "accepted", "driver_on_the_way", "driver_arrived", "in_progress"):
        trip.update(_precio_en_curso(trip))
    else:
        trip["precio_provisional"] = float(
            trip.get("total_fare") or trip.get("precio_estimado") or 0)
        trip["tiempo_transcurrido_secs"] = int(trip.get("duration_secs") or 0)
        trip["tiempo_facturable_secs"] = int(trip.get("duration_secs") or 0)

    # Segundos que le quedan a la BUSQUEDA de chofer (solo mientras el viaje
    # sigue en `requested`). El pasajero pinta un contador sincronizado con el
    # reloj del servidor: nunca con el del telefono, que puede ir adelantado.
    if trip.get("status") == "requested":
        trip["busqueda_expira_en_secs"] = _offer_secs_left(trip)

    # Rumbo del vehiculo para que el cliente emule la vista 3D del chofer
    # (bearing + tilt en su camara). TTL de 120 s con lo que la key de Garnet
    # caduca sola si el chofer deja de reportar.
    trip["driver_bearing"] = None
    trip["driver_lat"] = None
    trip["driver_lng"] = None
    trip["driver_speed"] = None
    driver_id = trip.get("driver_id")
    if driver_id:
        try:
            rumbo = await garnet.get(f"driver:bearing:{driver_id}")
            if rumbo is not None:
                trip["driver_bearing"] = float(rumbo)
            velocidad = await garnet.get(f"driver:speed:{driver_id}")
            if velocidad is not None:
                trip["driver_speed"] = float(velocidad)
            # Posicion cacheada: respaldo del WebSocket. El sondeo de 3 s del
            # cliente puede asi seguir al coche y recalcular el bearing desde
            # la geometria aunque el push falle.
            pos = await garnet.get(f"driver:pos:{driver_id}")
            if pos:
                partes = str(pos).split(",")
                if len(partes) == 2:
                    trip["driver_lat"] = float(partes[0])
                    trip["driver_lng"] = float(partes[1])
        except Exception:
            logger.exception("No se pudo leer la telemetria de %s", driver_id)
    return trip


@router.get("/trips/{trip_id}/receipt")
async def api_get_trip_receipt(trip_id: str):
    """Recibo de un viaje ya completado, con el desglose guardado.

    Lo usa la app del chófer como respaldo: si el WebSocket estaba caído
    cuando el administrador forzó el fin, al detectar `completed` en el
    sondeo pide aquí el mismo recibo que le habría llegado por el evento.
    """
    trip = get_trip(trip_id)
    if not trip:
        raise HTTPException(status_code=404, detail="Viaje no encontrado")
    if trip.get("status") != "completed":
        raise HTTPException(
            status_code=409,
            detail="El viaje todavía no está completado")

    base = float(trip.get("base_fare") or 0)
    distancia = float(trip.get("distance_fare") or 0)
    propina = float(trip.get("tip") or 0)
    total = float(trip.get("total_fare") or 0)
    monto_cobrado = float(trip.get("monto_cobrado") or total)
    descuento = float(trip.get("descuento_cliente") or 0)
    descuento_ref = float(trip.get("descuento_referido") or 0)
    descuento_primer = float(trip.get("descuento_primer_viaje") or 0)
    descuento_bono = float(trip.get("descuento_bono_cliente") or 0)
    recargo_reintento = float(trip.get("recargo_reintento") or 0)
    recargo_transferencia = float(trip.get("recargo_transferencia") or 0)
    # El tiempo no se guarda como columna propia: se reconstruye del total.
    # Hay que descontar tambien los recargos y sumar los descuentos; si no, el
    # recibo mostraba un tiempo (y un costo) mayor al real en los viajes con
    # reintento, transferencia o referido.
    tiempo = max(0.0, total - base - distancia - propina
                 - recargo_reintento - recargo_transferencia
                 + descuento + descuento_bono + descuento_ref
                 + descuento_primer)

    metodo = _normalizar_metodo_pago(trip.get("payment_method"))
    nominal = float(trip.get("comision_nominal") or 0)
    cobrada = trip.get("comision_cobrada")
    descuento_total = descuento + descuento_bono + descuento_ref + descuento_primer
    precio_bruto = max(0.0, total + descuento_total - recargo_transferencia)
    if cobrada is not None:
        # Viajes cerrados con la regla hibrida: lo retenido esta guardado.
        commission = float(cobrada)
    elif metodo == "Billetera":
        commission = float(trip.get("comision_billetera") or 0)
    else:
        # Viajes anteriores a `comision_cobrada`: la plataforma absorbia los
        # descuentos, asi que se reconstruye con esa regla.
        commission = max(0.0, nominal - descuento_total)
    tasa_comision = nominal / precio_bruto if precio_bruto > 0 else 0.0

    monto_excedente = round(monto_cobrado, 2)
    promo_usado = round(float(trip.get("saldo_promocional_usado") or 0), 2)
    bono = round(float(trip.get("bono_chofer_campana") or 0), 2)
    efectivo_cliente = round(float(trip.get("efectivo_cliente") or 0), 2)
    pago_billetera_total = round(max(0.0, total - monto_excedente), 2)
    monto_billetera_chofer = round(pago_billetera_total + bono, 2)
    if monto_excedente > 0:
        metodo_pago_excedente = (
            "Efectivo" if metodo == "Billetera" else metodo)
        if metodo_pago_excedente not in ("Efectivo", "Transferencia"):
            metodo_pago_excedente = None
    else:
        metodo_pago_excedente = None
    neto = round(monto_excedente + monto_billetera_chofer - commission, 2)
    return {
        "trip_id": trip_id,
        "distance_km": round(float(trip.get("distance_km") or 0), 2),
        "duration_secs": trip.get("duration_secs") or 0,
        "base_fare": base,
        "distance_fare": distancia,
        "time_fare": round(tiempo, 2),
        "tip": propina,
        "total_fare": total,
        "commission": round(commission, 2),
        "commission_rate": round(tasa_comision, 4),
        "commission_label": _etiqueta_tasa(tasa_comision),
        "commission_discount": False,
        "descuento_cliente": round(descuento, 2),
        "descuento_bono_cliente": round(descuento_bono, 2),
        "descuento_bono_cliente_aplicado": descuento_bono > 0,
        "descuento_referido": round(descuento_ref, 2),
        "descuento_primer_viaje": round(descuento_primer, 2),
        "descuento_aplicado": (
            round(descuento_total, 2) > 0 or descuento_primer > 0),
        "descuento_total": round(descuento_total, 2),
        "precio_original": round(precio_bruto, 2),
        "recargo_reintento": round(recargo_reintento, 2),
        "recargo_transferencia": round(recargo_transferencia, 2),
        "monto_cobrado": monto_excedente,
        "monto_excedente": monto_excedente,
        "metodo_pago_excedente": metodo_pago_excedente,
        "pago_billetera_total": pago_billetera_total,
        "monto_restante": monto_excedente,
        "neto_chofer": neto,
        "campana_promocional": bool(promo_usado > 0),
        "saldo_promocional_usado": promo_usado,
        "efectivo_cliente": efectivo_cliente,
        "bono_chofer_campana": bono,
        "monto_billetera_chofer": monto_billetera_chofer,
        "abono_billetera": monto_billetera_chofer,
        "metodo_pago": metodo,
        "currency": trip.get("currency") or "CUP",
        "coeficiente_aplicado": (
            float(trip["coeficiente_aplicado"])
            if trip.get("coeficiente_aplicado") is not None else None),
        "espera_segundos": trip.get("espera_secs"),
        "excedente_espera_segundos": trip.get("excedente_espera_secs"),
    }


@router.get("/trips/{trip_id}/driver-photo")
async def api_get_driver_photo(trip_id: str):
    """Sirve la foto de perfil del chofer asignado a un viaje.

    Va ligada al viaje (igual que `GET /trips/{trip_id}`) para no dejar las
    fotos de identidad accesibles por id de chofer sin contexto. Si el chofer
    no subio foto de rostro o el archivo ya no esta, devuelve 404.
    """
    trip = get_trip(trip_id)
    if not trip:
        raise HTTPException(status_code=404, detail="Viaje no encontrado")
    driver_id = trip.get("driver_id")
    if not driver_id:
        raise HTTPException(
            status_code=404, detail="El viaje no tiene chofer asignado")
    chofer_doc = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
    ref_foto = _chofer_foto_perfil(chofer_doc)
    if not ref_foto or not (ref_foto.get("url") or ref_foto.get("archivo")):
        raise HTTPException(
            status_code=404, detail="El chofer no tiene foto de perfil")

    # Con Cloudinary la foto vive en la nube; con el respaldo viejo, en disco.
    url = ref_foto.get("url")
    if url:
        return RedirectResponse(str(url), status_code=302)
    ruta = os.path.abspath(os.path.join(_FOTOS_CHOFER_DIR, ref_foto["archivo"]))
    if not os.path.isfile(ruta):
        raise HTTPException(status_code=404, detail="Foto no encontrada")
    return FileResponse(ruta)


@router.patch("/trips/{trip_id}/status")
async def api_update_trip_status(trip_id: str, body: TripStatusUpdate):
    try:
        # Estado anterior: el evento generico lo lleva para que la app pueda
        # distinguir un cambio real de un reintento idempotente.
        previo = get_trip(trip_id)
        estado_previo = (previo or {}).get("status")

        ok = update_trip_status(trip_id, body.status)  # funcion sincrona original
        if not ok:
            raise HTTPException(status_code=404, detail="Viaje no encontrado")

        # Obtener driver_id para actualizar Garnet (puede ser None si viaje sin chofer asignado)
        trip = get_trip(trip_id)
        if (trip and body.status in (
                "driver_arrived", "in_progress")
                and not trip.get("fare_contract")):
            contrato = _guardar_contrato_tarifario(trip_id)
            if contrato:
                trip["fare_contract"] = contrato
        driver_id = (trip or {}).get("driver_id")

        if trip:
            if body.status == "accepted" and driver_id:
                await set_driver_status(driver_id, "busy")  # ya esta asignado, lo mantenemos
                await publish_trip_event(trip_id, "trip_accepted")
            elif body.status == "driver_on_the_way" and driver_id:
                # Paso nuevo: el chofer confirmo el viaje y sale hacia el punto
                # de recogida. El cliente mueve el stepper con este evento (y
                # con el generico de abajo).
                await set_driver_status(driver_id, "busy")
                await publish_trip_event(trip_id, "driver_on_the_way")
            elif body.status == "driver_arrived" and driver_id:
                await publish_trip_event(trip_id, "driver_arrived")
            elif body.status == "in_progress" and driver_id:
                # Podriamos cambiar a 'on_trip' si queremos diferenciar
                await set_driver_status(driver_id, "on_trip")
                await publish_trip_event(trip_id, "trip_started")
            elif body.status == "cancelled":
                if driver_id:
                    await set_driver_status(driver_id, "available")
                await publish_trip_event(trip_id, "trip_cancelled")
            elif body.status == "completed" and driver_id:
                # Normalmente se completa en otro endpoint, pero por si acaso
                await set_driver_status(driver_id, "available")
                await publish_trip_event(trip_id, "trip_completed")

            # Evento UNICO que escucha el cliente para sincronizar el stepper
            # de 5 pasos y el panel inferior. Se publica SIEMPRE, aunque el
            # viaje no tenga chofer (por ejemplo, una cancelacion expirada).
            # Los eventos especificos de arriba se conservan para las apps
            # viejas que todavia no conocen `trip_status_updated`.
            await publish_trip_event(trip_id, "trip_status_updated", {
                "status": body.status,
                "previous_status": estado_previo,
                "driver_id": driver_id,
            })
        return {"message": f"Estado actualizado a '{body.status}'"}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@router.post("/trips/{trip_id}/accept")
async def api_accept_trip(trip_id: str, driver_id: str = Query(...)):
    """
    El chofer acepta una oferta. Aqui SI se escribe el driver_id.
    UPDATE atomico: solo el primero gana.
    """
    if not validate_driver_exists(driver_id):
        raise HTTPException(404, "Conductor no encontrado en MongoDB")

    trip = get_trip(trip_id)
    if not trip:
        raise HTTPException(404, "Viaje no encontrado")

    estado = trip.get("status")

    # 1. Mismo conductor: exito silencioso.
    #
    # Va ANTES de mirar si esta 'available' (el primer POST ya lo dejo 'busy')
    # y antes del saldo o el vehiculo: el viaje ya es suyo y la app solo tiene
    # que navegar a el. Un doble toque o un reintento tras un timeout de red
    # dejan de ser un error y pasan a ser una operacion idempotente.
    if trip.get("driver_id") == driver_id:
        if estado in ("accepted", "driver_on_the_way", "driver_arrived",
                      "in_progress"):
            return {
                "trip_id": trip_id,
                "driver_id": driver_id,
                "status": estado,
                "message": "Viaje ya asignado a este conductor",
            }
        if estado == "completed":
            raise HTTPException(409, "El viaje ya fue completado")

    # 2. La oferta vencio (`OFFER_TTL_SECS` desde `requested_at`). Se cierra el
    #    viaje en el acto para que no siga apareciendo en sondeos ni reintentos.
    if estado == "expired" or (estado == "requested" and _offer_expired(trip)):
        if estado == "requested":
            await _expire_trip_now(trip_id)
        raise HTTPException(410, "La oferta ha expirado")

    # 3. Cancelado o ya asignado a otro conductor.
    if estado == "cancelled":
        raise HTTPException(409, "La solicitud fue cancelada por el pasajero")
    if estado != "requested":
        raise HTTPException(409, "Aceptado por otro chofer")

    # 4. La oferta esta viva y sin dueno: comprobaciones del conductor.
    driver_state = await get_driver_status(driver_id)
    if driver_state != "available":
        raise HTTPException(400, f"El conductor no está disponible (estado: {driver_state})")

    # Un chofer en números rojos no trabaja: se le avisa antes de que pierda el
    # viaje, no después. La comprobación va aquí, en el servidor, porque un reloj
    # desajustado o un SharedPreferences borrado en el móvil no pueden permitir
    # lo que el servidor veta.
    saldo = saldo_de_chofer(driver_id)
    if saldo is not None and saldo < 0:
        raise HTTPException(402, {
            "code": "saldo_negativo",
            "detail": "Tu saldo está en rojo (%s CUP). Recarga tu fondo antes de "
                      "aceptar viajes." % saldo,
            "saldo": saldo,
        })

    # TERCERA BARRERA, y la que de verdad importa: el tipo de vehiculo.
    #
    # El sondeo ya filtra y la app del chofer tambien descarta lo que no sea de su
    # tipo, pero aceptar es el punto sin retorno. Si aqui no se comprueba, una
    # oferta que se colara por cualquier motivo (un fallo de cache, un endpoint
    # nuevo, una app vieja sin el filtro) dejaria a un chofer de basico atado a un
    # viaje de moto, y ese chofer no tendria forma de deshacerlo.
    #
    # Se compara el tipo NORMALIZADO y con igualdad exacta. Y si el chofer no
    # tiene tipo declarado, no puede aceptar: no sabemos que vehiculo maneja.
    doc_chofer = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)}) or {}
    tipo_chofer = _driver_vehicle_type(doc_chofer)
    tipo_viaje = _normalize_vehicle_type(trip.get("vehicle_type"))

    if tipo_chofer is None or tipo_viaje is None or tipo_chofer != tipo_viaje:
        logger.warning("intento de aceptar con vehiculo que no toca: "
                       "chofer=%s (%s) trip=%s (%s)",
                       driver_id, tipo_chofer, trip_id, tipo_viaje)
        raise HTTPException(400, {
            "code": "tipo_vehiculo_no_coincide",
            "detail": "Este viaje pide un vehículo de tipo %s y tu ficha dice %s. "
                      "No puedes aceptarlo."
                      % (tipo_viaje or "desconocido", tipo_chofer or "sin definir"),
            "tipo_chofer": tipo_chofer,
            "tipo_viaje": tipo_viaje,
        })

    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        try:
            # La condicion temporal va en la MISMA sentencia que la del
            # driver_id: asi un chofer que pulsa Aceptar en el segundo 120
            # gana aunque el admin asigne en el 121, y un viaje que ya paso
            # los 360 s no puede aceptarse ni por carrera.
            cur.execute("""
                UPDATE trips SET driver_id = %s, status = 'accepted'
                WHERE trip_id = %s
                  AND status = 'requested'
                  AND requested_at > NOW() - make_interval(secs => %s)
                RETURNING trip_id, client_id;
            """, (driver_id, trip_id, TRIP_ACCEPT_TIMEOUT_SECS))
            row = cur.fetchone()
            if row:
                conn.commit()
            else:
                conn.rollback()
        except Exception as e:
            conn.rollback()
            logger.exception("accept_trip fallo para el viaje %s", trip_id)
            raise e
        finally:
            cur.close()

    if not row:
        # Perdimos la carrera contra otra peticion. Antes de acusar a nadie se
        # relee el estado real del viaje: con un solo conductor conectado, el
        # "otro conductor" casi siempre era su propio segundo toque.
        actual = get_trip(trip_id)
        if actual and actual.get("driver_id") == driver_id and actual.get("status") in (
            "accepted", "driver_on_the_way", "driver_arrived", "in_progress",
        ):
            return {
                "trip_id": trip_id,
                "driver_id": driver_id,
                "status": actual.get("status"),
                "message": "Viaje ya asignado a este conductor",
            }
        if actual and (
            actual.get("status") == "expired"
            or (actual.get("status") == "requested" and _offer_expired(actual))
        ):
            if actual.get("status") == "requested":
                await _expire_trip_now(trip_id)
            raise HTTPException(410, "La oferta ha expirado")
        if actual and actual.get("status") == "cancelled":
            raise HTTPException(409, "La solicitud fue cancelada por el pasajero")
        raise HTTPException(409, "Aceptado por otro chofer")

    # Cambiar estado del chofer y notificar al cliente
    await set_driver_status(driver_id, "busy")
    await publish_trip_event(trip_id, "trip_accepted", {
        "driver_id": driver_id,
        "client_id": trip.get("client_id"),
    })

    # Avisar a los DEMAS choferes que el viaje ya fue tomado
    others = await garnet.smembers(f"trip:{trip_id}:offered")
    for other in others:
        if other != driver_id:
            await garnet.publish(f"driver:{other}:offers", json.dumps({
                "trip_id": trip_id,
                "event": "trip_taken",
                # A quien se le avisa (el chofer que estaba viendo la oferta).
                # Sin esto, si el canal se llegara a compartir o mostrar, el
                # chofer no podria saber si el aviso es para el.
                "target_driver_id": other,
                # Quien se llevo el viaje, para el mensaje de la app.
                "taken_by_driver_id": driver_id,
            }))

    # Limpiar la lista de ofertados (ya no aplica)
    await garnet.delete(f"trip:{trip_id}:offered")

    return {
        "trip_id": trip_id,
        "driver_id": driver_id,
        "status": "accepted",
        "message": "Viaje aceptado por el conductor",
    }


@router.post("/trips/{trip_id}/decline")
async def api_decline_trip(trip_id: str, driver_id: str = Query(...)):
    """El chofer rechaza la oferta. El viaje sigue en 'requested' para otro conductor.

    NO se saca al chofer de 'trip:{trip_id}:offered': si se sacara, el siguiente
    reintento de despacho (radio 3 -> 5.5 -> 8 km) se lo volveria a ofrecer. Se
    registra en 'trip:{trip_id}:declined', que el sondeo de la app tambien
    consulta, asi el viaje no le reaparece hasta que el cliente haga una nueva
    solicitud (que genera otro trip_id).
    """
    await mark_driver_declined(trip_id, driver_id)
    await garnet.publish(f"driver:{driver_id}:offers", json.dumps({
        "trip_id": trip_id, "event": "trip_declined",
    }))
    return {"message": "Oferta rechazada", "trip_id": trip_id, "driver_id": driver_id}


@router.put("/trips/{trip_id}/pickup")
async def api_set_pickup(trip_id: str, body: PickupLocation):
    ok = set_pickup_location(trip_id, body.lat, body.lng)
    if not ok:
        raise HTTPException(status_code=404, detail="Viaje no encontrado")
    return {"message": "Ubicacion de recogida actualizada"}


@router.put("/trips/{trip_id}/dropoff")
async def api_set_dropoff(trip_id: str, body: DropoffLocation):
    ok = set_dropoff_location(trip_id, body.lat, body.lng)
    if not ok:
        raise HTTPException(status_code=404, detail="Viaje no encontrado")
    return {"message": "Ubicacion de destino actualizada"}


@router.put("/trips/{trip_id}/complete")
async def api_complete_trip(trip_id: str, body: TripComplete, background: BackgroundTasks):
    # Idempotencia del cierre offline: si el viaje ya esta completado, se
    # devuelve el mismo recibo (el telefono pudo cerrar sin red y reintentar el
    # envio). Si fue cancelado/cerrado por el admin, no se sobrescribe.
    previo = get_trip(trip_id)
    if previo:
        if previo.get("status") == "completed":
            return await api_get_trip_receipt(trip_id)
        if previo.get("status") in ("cancelled", "expired"):
            raise HTTPException(
                status_code=409,
                detail="El viaje ya no esta activo (estado: %s)."
                       % previo.get("status"))
    completed_dt = None
    if body.completed_at:
        try:
            texto = body.completed_at.strip().replace("Z", "+00:00")
            completed_dt = datetime.fromisoformat(texto)
            if completed_dt.tzinfo is None:
                completed_dt = completed_dt.replace(tzinfo=timezone.utc)
        except Exception:
            completed_dt = None
    try:
        result = complete_trip(
            trip_id=trip_id,
            dropoff_lat=body.dropoff_lat,
            dropoff_lng=body.dropoff_lng,
            tip=body.tip,
            traveled_km=body.traveled_km,
            completed_at=completed_dt,
            idempotency_key=body.idempotency_key,
        )
    except ValueError as e:
        # Si otro reintento gano la carrera y ya quedo completado, devolver
        # el recibo en vez de un error al chofer.
        actual = get_trip(trip_id)
        if actual and actual.get("status") == "completed":
            return await api_get_trip_receipt(trip_id)
        raise HTTPException(status_code=400, detail=str(e))
    except HTTPException:
        raise
    except Exception as e:
        # Diagnostico TEMPORAL: el 500 enmascarado con texto generico es
        # impossible de depurar desde el movil. Se devuelve el tipo y mensaje
        # del fallo real; se quita cuando el 500 este cerrado.
        logger.exception("api_complete_trip fallo para el viaje %s", trip_id)
        raise HTTPException(
            status_code=500,
            detail=f"[{type(e).__name__}] {e}",
        )
    # Los pasos siguientes (comision, bono, status del chofer) se ejecutan
    # DESPUES de que el viaje ya esta 'completed' en BD. Si alguno falla, el
    # viaje sigue cerrado: no hay que devolver 500 al chofer por eso.
    driver_id = result.get("driver_id")
    if driver_id:
        try:
            await set_driver_status(driver_id, "available")
        except Exception as e:
            logger.warning("No se pudo poner chofer %s en available: %s", driver_id, e)
        try:
            await publish_trip_event(trip_id, "trip_completed", {
                "total_fare": result.get("total_fare"),
                "currency": result.get("currency"),
                "recibo": result,
            })
        except Exception as e:
            logger.warning("No se pudo publicar trip_completed para %s: %s", trip_id, e)
        # Verificar bonificacion diaria
        try:
            bonus_result = apply_daily_bonus(driver_id)
            if bonus_result.get("bonus_applied"):
                result["bonus"] = bonus_result
        except Exception as e:
            logger.exception("Error aplicando bono a %s: %s", driver_id, e)
    else:
        logger.warning("complete_trip no devolvio driver_id para viaje %s", trip_id)

    # Metricas diarias en background para no bloquear la respuesta
    background.add_task(daily_trip_metrics)
    return result


@router.post("/trips/{trip_id}/cancel")
async def api_cancel_trip(trip_id: str, body: Optional[dict] = None):
    """Cancela un viaje.

    Hay dos formas de cancelar y solo una cuenta:

      * El PASAJERO cancela desde su app (sin cuerpo). No toca el limite del
        chofer, porque no es culpa suya.
      * El CHOFER cancela un viaje ya aceptado (con `driver_id`). Si ya ha
        gastado las tres del dia, se rechaza con `code: limite_alcanzado` y la
        app deshabilita el boton.
    """
    body = body or {}
    driver_id = body.get("driver_id")
    motivo = body.get("reason")

    trip_actual = get_trip(trip_id)

    # El limite solo se aplica al chofer, y solo si el viaje ya estaba aceptado:
    # cancelar un viaje que aun no tiene chofer no es una cancelacion de este.
    if driver_id and trip_actual and trip_actual.get("driver_id") == driver_id:
        # `get_connection` y `get_trip` son de ESTE modulo: no hace falta
        # importarlos aqui. Importarlos otra vez desde dentro creaba una sombra
        # que rompia la llamada.
        from routers.chofer_cancelaciones import (
            MAXIMO_CANCELACIONES_DIA,
            _clave_dia,
        )

        clave = _clave_dia()
        with get_connection() as conn:
            cur = conn.cursor()
            cur.execute(
                "SELECT count FROM driver_cancellations WHERE driver_id = %s AND day = %s",
                (driver_id, clave),
            )
            fila = cur.fetchone()
            cur.close()
        usadas = int((fila[0] if fila else 0) or 0)

        if usadas >= MAXIMO_CANCELACIONES_DIA:
            return {
                "ok": False,
                "code": "limite_alcanzado",
                "detail": (
                    f"Llegaste al limite de {MAXIMO_CANCELACIONES_DIA} "
                    "cancelaciones de hoy"
                ),
                "restantes": 0,
            }

    estado_previo = (trip_actual or {}).get("status")
    if estado_previo in ("completed", "cancelled"):
        return {
            "ok": False,
            "code": "no_cancelable",
            "detail": "Ese viaje ya no se puede cancelar",
        }

    ok = cancel_trip(trip_id)
    if not ok:
        raise HTTPException(status_code=400, detail="No se pudo cancelar el viaje")

    trip = get_trip(trip_id)
    if trip:
        did = trip.get("driver_id")
        if did:
            await set_driver_status(did, "available")
        await publish_trip_event(trip_id, "trip_cancelled")

    # El conteo va DESPUES de confirmar la cancelacion, para que un fallo de red
    # no descuente una de las tres oportunidades sin cancelar nada.
    restantes = None
    if driver_id:
        try:
            from routers.chofer_cancelaciones import contar_cancelacion
            info = contar_cancelacion(driver_id)
            restantes = info.get("restantes")
        except Exception:
            pass

    return {
        "ok": True,
        "message": "Viaje cancelado",
        "driver_id": driver_id,
        "reason": motivo,
        "restantes": restantes,
    }


# Columnas de contexto de cancelacion por parte del chofer (created lazily la
# primera vez que se usan; ALTER ... IF NOT EXISTS es idempotente).
_columnas_cancelacion_listas = False
_columnas_cancelacion_lock = __import__("threading").Lock()


def _asegurar_columnas_cancelacion():
    """Añade `cancellation_reason` y `cancelled_by` a trips si faltan."""
    global _columnas_cancelacion_listas
    if _columnas_cancelacion_listas:
        return
    with _columnas_cancelacion_lock:
        if _columnas_cancelacion_listas:
            return
        with get_connection() as conn:
            cur = conn.cursor()
            cur.execute("ALTER TABLE trips "
                        "ADD COLUMN IF NOT EXISTS cancellation_reason TEXT")
            cur.execute("ALTER TABLE trips "
                        "ADD COLUMN IF NOT EXISTS cancelled_by VARCHAR(15)")
            conn.commit()
            cur.close()
        _columnas_cancelacion_listas = True


@router.post("/trips/{trip_id}/driver-cancel")
async def api_driver_cancel_trip(trip_id: str,
                                 body: Optional[dict] = None,
                                 authorization: Optional[str] = Header(None)):
    """El CHOFER cancela en el paso intermedio "ir a buscar" (aun no llego).

    Reglas del flujo:
      * Solo el chofer ASIGNADO (el del token): un driver_id en el body no
        sirve, porque el body no autoriza.
      * Solo estando en `accepted` o `driver_on_the_way`: si el viaje ya paso a
        `driver_arrived`, la cancelacion SI gasta una de las 3 del dia y va por
        `/trips/{id}/cancel` (con `driver_id`); si ya no le quedan, solo el
        operador de viajes puede cancelarlo desde el panel.
      * NO cuenta de las 3 cancelaciones diarias: aqui quien no aparecio es
        el cliente antes de la recogida.
      * Libera al chofer (available) para que la proxima oferta llegue ya y
        avisa al pasajero por WebSocket con `trip_cancelled_by_driver`.
    """
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="Token requerido")
    payload = verify_token_chofer(authorization.split(" ", 1)[1].strip())
    if not payload:
        raise HTTPException(status_code=401, detail="Token invalido o expirado")
    driver_id_token = str(payload.get("id") or "")

    trip_actual = get_trip(trip_id)
    if not trip_actual:
        raise HTTPException(status_code=404, detail="Viaje no encontrado")
    if str(trip_actual.get("driver_id")) != driver_id_token:
        raise HTTPException(
            status_code=403,
            detail="Solo el chofer asignado puede cancelar este viaje")
    estado_previo = trip_actual.get("status")
    if estado_previo not in ("accepted", "driver_on_the_way"):
        raise HTTPException(
            status_code=409,
            detail="Este paso ya no se cancela por aca (el viaje esta en "
                   "%s). En driver_arrived la cancelacion gasta una de las 3 "
                   "del dia." % estado_previo)

    motivo = ((body or {}).get("reason") or "").strip() or \
        "El cliente no respondio o no aparecio en el punto"

    _asegurar_columnas_cancelacion()

    with get_connection() as conn:
        cur = conn.cursor()
        cur.execute(
            "UPDATE trips SET status = 'cancelled', cancelled_by = 'driver', "
            "cancellation_reason = %s, completed_at = %s "
            "WHERE trip_id = %s AND status IN ('accepted','driver_on_the_way')",
            (motivo, datetime.utcnow(), trip_id))
        cancelado = cur.rowcount
        conn.commit()
        cur.close()
    if not cancelado:
        # Perdio la carrera con otro estado (el pasajero cancelo a la vez).
        raise HTTPException(status_code=409,
                            detail="El viaje ya no se pudo cancelar")

    await set_driver_status(driver_id_token, "available")
    # El evento nuevo para el cliente actual; el clasico para apps viejas.
    await publish_trip_event(trip_id, "trip_cancelled_by_driver")
    await publish_trip_event(trip_id, "trip_cancelled")
    logger.info("Chofer %s cancelo %s en %s (motivo: %s)",
                driver_id_token, trip_id, estado_previo, motivo)
    return {"ok": True,
            "message": "Viaje cancelado",
            "reason": motivo}


@router.get("/trips/client/{client_id}")
async def api_get_trips_by_client(client_id: str, limit: int = Query(50, le=200)):
    return get_trips_by_client(client_id, limit)


@router.get("/trips/history/{client_id}")
async def api_get_trip_history(client_id: str, limit: int = Query(50, le=200)):
    """Historial de viajes del cliente con datos enriquecidos del chofer."""
    viajes = get_trips_by_client(client_id, limit)
    resultado = []
    for v in viajes:
        driver_id = v.get("driver_id")
        chofer_nombre = None
        vehiculo_marca = None
        vehiculo_modelo = None
        if driver_id:
            try:
                chofer_doc = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
                if chofer_doc:
                    chofer_nombre = chofer_doc.get("nombre")
                    vehiculo = chofer_doc.get("vehiculo", {}) or {}
                    vehiculo_marca = vehiculo.get("marca")
                    vehiculo_modelo = vehiculo.get("modelo")
            except Exception:
                pass
        resultado.append({
            "trip_id": v.get("trip_id"),
            "status": v.get("status"),
            "request_address": v.get("request_address") or "Sin dirección",
            "dropoff_address": v.get("dropoff_address") or "Sin dirección",
            "distance_km": float(v.get("distance_km") or 0),
            "duration_secs": int(v.get("duration_secs") or 0),
            "total_fare": float(v.get("total_fare") or 0),
            "vehicle_type": v.get("vehicle_type", "basico"),
            "currency": v.get("currency", "CUP"),
            "completed_at": str(v.get("completed_at") or v.get("requested_at") or ""),
            "driver_id": driver_id,
            "driver_name": chofer_nombre,
            "vehicle_brand": vehiculo_marca,
            "vehicle_model": vehiculo_modelo,
        })
    return resultado


@router.get("/trips/client/{client_id}/resumen")
async def api_resumen_viajes_cliente(client_id: str):
    """Conteos por estado de los viajes del cliente, para su Perfil.

    No viaja la lista completa: son los NUMEROS que ve el pasajero en
    "Mi perfil" (pedidos, realizados, cancelados y lo gastado). Con un solo
    GROUP BY basta; pedir `/trips/history` solo para contar seria pesado.

    `pedidos` = todos los registros (incluidos los que no se aceptaron),
    `realizados` = status `completed`, y el resto de estados sale crudo para
    que la app no dependa de nombres que pueden variar.
    """
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            """
            SELECT status, COUNT(*)::int AS cantidad
            FROM trips WHERE client_id = %s GROUP BY status;
            """,
            (client_id,),
        )
        conteos = {r["status"]: int(r["cantidad"]) for r in cur.fetchall()}
        cur.execute(
            """
            SELECT
                COUNT(*)::int AS realizados,
                COALESCE(SUM(distance_km), 0)::float8 AS kilometros,
                COALESCE(SUM(total_fare), 0)::float8 AS gastado
            FROM trips
            WHERE client_id = %s AND status = 'completed';
            """,
            (client_id,),
        )
        fila = cur.fetchone() or {}
        cur.close()
    total = sum(conteos.values())
    return {
        "client_id": client_id,
        "pedidos": total,
        "realizados": int(fila.get("realizados") or 0),
        "cancelados": conteos.get("cancelled", 0),
        "por_estado": conteos,
        "kilometros": float(fila.get("kilometros") or 0),
        "total_gastado": float(fila.get("gastado") or 0),
    }


@router.get("/trips/driver/{driver_id}")
async def api_get_trips_by_driver(driver_id: str, limit: int = Query(50, le=200)):
    viajes = get_trips_by_driver(driver_id, limit)
    # Se lee una sola vez y se reparte: `leer_promocion` va a la base y esta
    # llamada se hace en cada sondeo del chofer, no en cada uno de los viajes.
    cortesia = _cortesia_minutos_actual()
    for viaje in viajes:
        viaje["tiempo_espera_cortesia_minutos"] = cortesia
    return viajes


@router.get("/trips/status/{status}")
async def api_get_trips_by_status(status: str, limit: int = Query(50, le=200)):
    return get_trips_by_status(status, limit)


@router.get("/drivers/nearby")
async def find_nearby_drivers(
    lat: float,
    lng: float,
    radius_km: float = Query(3.0, ge=0.5, le=50)
):
    """
    Retorna conductores disponibles cercanos a una coordenada,
    usando la cache en tiempo real de Garnet y perfiles de MongoDB.
    """
    nearby = await get_nearby_drivers(lng, lat, radius_km)
    drivers = []
    for driver_id, dist in nearby:
        # Solo los que estan 'available'
        status = await get_driver_status(driver_id)
        if status != "available":
            continue

        doc = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
        if not doc:
            continue

        # --- Extraer nombre tolerando distintos esquemas ---
        profile = doc.get("profile") or {}
        name = (
            profile.get("name")
            or doc.get("name")
            or doc.get("Nombre")
            or doc.get("nombre")
        )
        if name:
            apellidos = doc.get("Apellidos") or doc.get("apellidos") or ""
            full_name = f"{name} {apellidos}".strip()
        else:
            full_name = None

        # --- Rating tolerando variantes ---
        rating = (
            profile.get("rating")
            or doc.get("rating")
            or doc.get("Rating")
            or 5.0
        )

        # --- Vehiculo tolerando variantes ---
        vehicle = doc.get("vehicle") or {}
        if isinstance(vehicle, dict) and vehicle:
            vtype = _driver_vehicle_type(doc) or "basico"
            brand = vehicle.get("Marca") or vehicle.get("brand") or ""
            model = vehicle.get("model") or ""
            plate = vehicle.get("chapa") or vehicle.get("plate") or ""
            vehicle_str = f"{brand} {model} ({plate}) [{vtype}]".strip()
        else:
            vehicle_str = _driver_vehicle_type(doc) or "desconocido"

        drivers.append({
            "driver_id": driver_id,
            "name": full_name,
            "vehicle": vehicle_str,
            "rating": rating,
            "distance_km": round(dist, 2),
        })
    return drivers


@router.get("/drivers/{driver_id}/earnings")
async def api_driver_earnings(
    driver_id: str,
    from_date: Optional[date] = None,
    to_date: Optional[date] = None,
    scope: str = "all",
    days: int = 0,
):
    """Ganancias del chofer.

    * sin parametros      -> total historico
    * `scope=today`       -> solo el dia de hoy en Cuba
    * `days=N`            -> ultimos N dias + desglose por dia
    * `from_date/to_date` -> rango explicito (inclusive)

    El dia lo decide SIEMPRE el servidor con `tiempo_cuba`: el reloj del
    telefono puede estar mal (Cuba no retraso la hora en 2026) y antes eso
    mezclaba viajes de ayer con los de hoy.
    """
    hoy = fecha_cuba()
    desde: Optional[date] = None
    hasta: Optional[date] = None

    if days and days > 0:
        days = min(days, 31)
        desde = hoy - timedelta(days=days - 1)
        hasta = hoy
    elif scope == "today":
        desde = hasta = hoy
    elif from_date or to_date:
        desde = from_date or to_date
        hasta = to_date or from_date

    row = get_driver_earnings(driver_id, desde, hasta)
    by_day = get_driver_earnings_por_dia(driver_id, desde, hasta) if desde and hasta else []

    # Los agregados de Postgres vienen como Decimal; la app espera float.
    return {
        "total_trips": int(row.get("total_trips") or 0),
        "total_earnings": float(row.get("total_earnings") or 0),
        "avg_fare": float(row.get("avg_fare") or 0),
        "total_distance_km": float(row.get("total_distance_km") or 0),
        "total_duration_secs": int(row.get("total_duration_secs") or 0),
        "from_date": desde.isoformat() if desde else None,
        "to_date": hasta.isoformat() if hasta else None,
        "by_day": by_day,
        # El cliente usa esto para corregir el desfase de su reloj.
        "server_time": ahora_cuba().isoformat(),
        "utc_offset_hours": offset_cuba(),
    }


@router.post("/drivers/{driver_id}/bonus")
async def api_apply_daily_bonus(driver_id: str):
    try:
        result = apply_daily_bonus(driver_id)
        return result
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@router.get("/drivers/{driver_id}/daily-trip-count")
async def api_daily_trip_count(driver_id: str):
    count = get_daily_trip_count(driver_id)
    return {"driver_id": driver_id, "daily_trips": count, "threshold": BONIFICATION_THRESHOLD}


# ===================== ENDPOINTS: TRANSACTIONS =====================

@router.post("/transactions", status_code=201)
async def api_create_transaction(body: TransactionCreate):
    try:
        txn_id = create_transaction(
            trip_id=body.trip_id,
            user_id=body.user_id,
            user_type=body.user_type,
            amount=body.amount,
            transaction_type=body.transaction_type,
            payment_gateway=body.payment_gateway,
            gateway_reference=body.gateway_reference,
        )
        return {"transaction_id": txn_id, "message": "Transaccion creada correctamente"}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@router.patch("/transactions/{transaction_id}/status")
async def api_update_transaction_status(transaction_id: str, body: TransactionStatusUpdate):
    try:
        ok = update_transaction_status(transaction_id, body.status)
        if not ok:
            raise HTTPException(status_code=404, detail="Transaccion no encontrada")
        return {"message": f"Estado de transaccion actualizado a '{body.status}'"}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@router.get("/transactions/{transaction_id}")
async def api_get_transaction(transaction_id: str):
    txn = get_transaction(transaction_id)
    if not txn:
        raise HTTPException(status_code=404, detail="Transaccion no encontrada")
    return txn


@router.get("/transactions/trip/{trip_id}")
async def api_get_transactions_by_trip(trip_id: str):
    return get_transactions_by_trip(trip_id)


@router.get("/transactions/user/{user_id}")
async def api_get_transactions_by_user(user_id: str, user_type: str = Query("client", pattern="^(client|driver)$"), limit: int = Query(50, le=200)):
    return get_transactions_by_user(user_id, user_type, limit)


# ===================== ENDPOINTS: FONDO Y TRANSFERENCIAS =====================

@router.get("/drivers/{driver_id}/fondo")
async def api_get_driver_fondo(driver_id: str):
    try:
        doc = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
    except Exception:
        doc = None
    if not doc:
        raise HTTPException(status_code=404, detail="Chofer no encontrado")
    return {
        "driver_id": driver_id,
        "email": doc.get("email"),
        "telefono": _telefono_visible(doc.get("numero_de_telefono")),
        "nombre": doc.get("Nombre"),
        "apellidos": doc.get("Apellidos"),
        "fondo": float(doc.get("Fondo") or doc.get("fondo") or 0),
    }


@router.post("/drivers/{driver_id}/transfer")
async def api_transfer_fondo(driver_id: str, body: TransferCreate):
    amount = round(float(body.amount), 2)
    if amount <= 0:
        raise HTTPException(status_code=400, detail="El monto debe ser mayor que 0")

    try:
        sender = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
    except Exception:
        sender = None
    if not sender:
        raise HTTPException(status_code=404, detail="Chofer no encontrado")

    recipient_email = (body.to_driver_email or "").strip().lower()
    recipient_phone = (body.to_driver_phone or "").strip()
    if not recipient_email and not recipient_phone:
        raise HTTPException(
            status_code=400,
            detail="Telefono (o email) del destinatario requerido")

    if recipient_phone:
        recipient = _buscar_por_telefono(chofer_coleccion, recipient_phone)
    else:
        recipient = chofer_coleccion.find_one({"email": recipient_email})
    if not recipient:
        raise HTTPException(status_code=404, detail="Chofer destino no encontrado")

    recipient_id = from_mongo_id(recipient["_id"])
    if recipient_id == driver_id:
        raise HTTPException(status_code=400, detail="No puedes transferirte a ti mismo")

    sender_fondo = float(sender.get("Fondo") or sender.get("fondo") or 0)
    if sender_fondo < amount:
        raise HTTPException(status_code=400, detail="Fondo insuficiente")

    try:
        chofer_coleccion.update_one(
            {"_id": to_mongo_id(driver_id)}, {"$inc": {"Fondo": -amount}})
        chofer_coleccion.update_one(
            {"_id": to_mongo_id(recipient_id)}, {"$inc": {"Fondo": amount}})

        txn_out = create_transaction(
            None, driver_id, "driver", -amount, "transfer",
            payment_gateway="fondo_transfer", gateway_reference=recipient_id)
        txn_in = create_transaction(
            None, recipient_id, "driver", amount, "transfer",
            payment_gateway="fondo_transfer", gateway_reference=driver_id)
        update_transaction_status(txn_out, "completed")
        update_transaction_status(txn_in, "completed")
    except Exception:
        # Compensar si falla cualquier paso posterior a los debitos creditos
        chofer_coleccion.update_one(
            {"_id": to_mongo_id(driver_id)}, {"$inc": {"Fondo": amount}})
        chofer_coleccion.update_one(
            {"_id": to_mongo_id(recipient_id)}, {"$inc": {"Fondo": -amount}})
        raise HTTPException(status_code=500, detail="No se pudo completar la transferencia")

    return {
        "ok": True,
        "amount": amount,
        "to_driver_email": recipient.get("email"),
        "to_driver_phone": _telefono_visible(recipient.get("numero_de_telefono")),
        "fondo_restante": round(sender_fondo - amount, 2),
        "transaction_out": txn_out,
        "transaction_in": txn_in,
    }


# ===================== HISTORIALES (TELEFONO COMO IDENTIFICADOR) =====================

def _nombre_doc(doc: dict) -> Optional[str]:
    nombre = " ".join(filter(None, [
        doc.get("Nombre"), doc.get("Apellidos")])).strip()
    return nombre or None


@router.get("/drivers/{driver_id}/historial/comisiones")
async def api_driver_commission_history(
        driver_id: str, limit: int = Query(200, le=500)):
    """Comisiones cobradas al chofer, carrera por carrera.

    El identificador de cada carrera es el telefono del pasajero (nunca el
    correo). El monto que ve el chofer es lo que pago el pasajero y, aparte,
    la comision que se le retuvo en esa carrera.
    """
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            """
            SELECT trip_id, client_id, completed_at, total_fare,
                   descuento_cliente, descuento_bono_cliente,
                   descuento_referido,
                   descuento_primer_viaje, comision_nominal,
                   comision_cobrada, comision_billetera,
                   recargo_transferencia, payment_method, currency
            FROM trips
            WHERE driver_id = %s AND status = 'completed'
            ORDER BY completed_at DESC NULLS LAST
            LIMIT %s;
            """,
            (driver_id, limit),
        )
        filas = [dict(r) for r in cur.fetchall()]
        cur.close()

    ids = []
    for fila in filas:
        oid = to_mongo_id(fila.get("client_id") or "")
        if oid and oid not in ids:
            ids.append(oid)
    clientes = {}
    if ids:
        for doc in cliente_coleccion.find({"_id": {"$in": ids}}):
            clientes[str(doc["_id"])] = doc

    items = []
    total_facturado = 0.0
    total_comision = 0.0
    for fila in filas:
        metodo = fila.get("payment_method") or "Efectivo"
        nominal = float(fila.get("comision_nominal") or 0)
        cobrada = fila.get("comision_cobrada")
        descuento = float(fila.get("descuento_cliente") or 0)
        descuento_bono = float(fila.get("descuento_bono_cliente") or 0)
        descuento_ref = float(fila.get("descuento_referido") or 0)
        descuento_primer = float(fila.get("descuento_primer_viaje") or 0)
        if cobrada is not None:
            # Viajes cerrados con la regla nueva: se guarda exactamente lo que
            # salio del Fondo.
            comision = float(cobrada)
        elif metodo == "Billetera":
            comision = float(fila.get("comision_billetera") or 0)
        elif metodo == "Transferencia":
            comision = 0.0
        else:
            # Viajes anteriores a `comision_cobrada`: se reconstruye con la
            # regla vieja (la plataforma absorbia los descuentos).
            comision = max(0.0, nominal - descuento - descuento_bono - descuento_ref)
        monto = float(fila.get("total_fare") or 0)
        cliente = clientes.get(str(fila.get("client_id") or ""), {})
        completado = fila.get("completed_at")
        items.append({
            "trip_id": fila.get("trip_id"),
            "fecha": completado.isoformat() if completado else None,
            "cliente_nombre": _nombre_doc(cliente),
            "cliente_telefono": _telefono_visible(
                cliente.get("numero_de_telefono")),
            "metodo_pago": metodo,
            "monto_total": round(monto, 2),
            "comision": round(comision, 2),
            "comision_nominal": round(nominal, 2),
            "descuento_cliente": round(descuento, 2),
            "descuento_bono_cliente": round(descuento_bono, 2),
            "descuento_referido": round(descuento_ref, 2),
            "descuento_primer_viaje": round(descuento_primer, 2),
            "recargo_transferencia": round(
                float(fila.get("recargo_transferencia") or 0), 2),
            "currency": fila.get("currency") or "CUP",
        })
        total_facturado += monto
        total_comision += comision

    chofer = None
    try:
        chofer = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
    except Exception:
        chofer = None
    return {
        "driver_id": driver_id,
        "telefono": _telefono_visible(
            (chofer or {}).get("numero_de_telefono")),
        "nombre": _nombre_doc(chofer or {}),
        "items": items,
        "total_viajes": len(items),
        "total_facturado": round(total_facturado, 2),
        "total_comision": round(total_comision, 2),
        "currency": "CUP",
    }


@router.get("/drivers/{driver_id}/historial/transferencias")
async def api_driver_transfer_history(
        driver_id: str, limit: int = Query(200, le=500)):
    """Entradas y salidas de dinero del Fondo del chofer.

    Incluye las transferencias entre choferes y los pagos que los pasajeros
    hicieron con billetera (ese dinero entra al Fondo del chofer). Todas las
    contrapartes se identifican por telefono.
    """
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            """
            SELECT transaction_id, trip_id, amount, transaction_type,
                   payment_gateway, gateway_reference, created_at
            FROM transactions
            WHERE user_id = %s AND user_type = 'driver'
              AND transaction_type IN ('transfer', 'wallet_income',
                                       'commission_charge')
            ORDER BY created_at DESC
            LIMIT %s;
            """,
            (driver_id, limit),
        )
        filas = [dict(r) for r in cur.fetchall()]
        cur.close()

    # Telefonos de las contrapartes: choferes (transfer) y clientes (viajes).
    otros_ids = []
    trip_ids = []
    for fila in filas:
        if fila.get("transaction_type") == "transfer":
            oid = to_mongo_id(fila.get("gateway_reference") or "")
            if oid and oid not in otros_ids:
                otros_ids.append(oid)
        elif fila.get("trip_id"):
            trip_ids.append(fila["trip_id"])
    choferes = {}
    if otros_ids:
        for doc in chofer_coleccion.find({"_id": {"$in": otros_ids}}):
            choferes[str(doc["_id"])] = doc

    clientes_por_viaje = {}
    if trip_ids:
        with get_connection() as conn:
            cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
            cur.execute(
                "SELECT trip_id, client_id FROM trips WHERE trip_id = ANY(%s)",
                (trip_ids,))
            viajes = [dict(r) for r in cur.fetchall()]
            cur.close()
        ids_cli = []
        for v in viajes:
            oid = to_mongo_id(v.get("client_id") or "")
            if oid and oid not in ids_cli:
                ids_cli.append(oid)
        docs_cli = {}
        if ids_cli:
            for doc in cliente_coleccion.find({"_id": {"$in": ids_cli}}):
                docs_cli[str(doc["_id"])] = doc
        for v in viajes:
            clientes_por_viaje[v["trip_id"]] = docs_cli.get(
                str(v.get("client_id") or ""), {})

    items = []
    total_recibido = 0.0
    total_enviado = 0.0
    for fila in filas:
        monto = float(fila.get("amount") or 0)
        tipo_txn = fila.get("transaction_type")
        if tipo_txn == "transfer":
            otro = choferes.get(str(fila.get("gateway_reference") or ""), {})
            concepto = ("Transferencia enviada" if monto < 0
                        else "Transferencia recibida")
            contraparte = _telefono_visible(otro.get("numero_de_telefono"))
            contraparte_nombre = _nombre_doc(otro)
        elif tipo_txn == "commission_charge":
            otro = clientes_por_viaje.get(fila.get("trip_id") or "", {})
            concepto = "Comisión de viaje (Fondo)"
            contraparte = _telefono_visible(otro.get("numero_de_telefono"))
            contraparte_nombre = _nombre_doc(otro)
        else:
            otro = clientes_por_viaje.get(fila.get("trip_id") or "", {})
            concepto = "Pago de viaje (billetera)"
            contraparte = _telefono_visible(otro.get("numero_de_telefono"))
            contraparte_nombre = _nombre_doc(otro)
        if monto >= 0:
            total_recibido += monto
        else:
            total_enviado += abs(monto)
        creado = fila.get("created_at")
        items.append({
            "transaction_id": fila.get("transaction_id"),
            "trip_id": fila.get("trip_id"),
            "concepto": concepto,
            "monto": round(monto, 2),
            "contraparte_telefono": contraparte,
            "contraparte_nombre": contraparte_nombre,
            "metodo": fila.get("payment_gateway") or "fondo_transfer",
            "fecha": creado.isoformat() if creado else None,
        })

    chofer = None
    try:
        chofer = chofer_coleccion.find_one({"_id": to_mongo_id(driver_id)})
    except Exception:
        chofer = None
    return {
        "driver_id": driver_id,
        "telefono": _telefono_visible(
            (chofer or {}).get("numero_de_telefono")),
        "nombre": _nombre_doc(chofer or {}),
        "items": items,
        "total_recibido": round(total_recibido, 2),
        "total_enviado": round(total_enviado, 2),
        "currency": "CUP",
    }


@router.get("/clients/{client_id}/historial/transferencias")
async def api_client_transfer_history(
        client_id: str, limit: int = Query(200, le=500)):
    """Pagos realizados por el cliente: viajes con billetera/transferencia y
    transferencias de billetera a billetera.

    Cada entrada trae el MONTO TOTAL que pago el cliente y la contraparte
    identificada por telefono.
    """
    with get_connection() as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        cur.execute(
            """
            SELECT trip_id, driver_id, total_fare, payment_method,
                   recargo_transferencia, completed_at, currency
            FROM trips
            WHERE client_id = %s AND status = 'completed'
              AND payment_method IN ('Billetera', 'Transferencia')
            ORDER BY completed_at DESC NULLS LAST
            LIMIT %s;
            """,
            (client_id, limit),
        )
        viajes = [dict(r) for r in cur.fetchall()]
        cur.execute(
            """
            SELECT transaction_id, amount, gateway_reference, created_at
            FROM transactions
            WHERE user_id = %s AND user_type = 'client'
              AND transaction_type = 'transfer'
            ORDER BY created_at DESC
            LIMIT %s;
            """,
            (client_id, limit),
        )
        transferencias = [dict(r) for r in cur.fetchall()]
        cur.close()

    driver_ids = []
    for v in viajes:
        oid = to_mongo_id(v.get("driver_id") or "")
        if oid and oid not in driver_ids:
            driver_ids.append(oid)
    choferes = {}
    if driver_ids:
        for doc in chofer_coleccion.find({"_id": {"$in": driver_ids}}):
            choferes[str(doc["_id"])] = doc

    otros_ids = []
    for t in transferencias:
        oid = to_mongo_id(t.get("gateway_reference") or "")
        if oid and oid not in otros_ids:
            otros_ids.append(oid)
    otros_clientes = {}
    if otros_ids:
        for doc in cliente_coleccion.find({"_id": {"$in": otros_ids}}):
            otros_clientes[str(doc["_id"])] = doc

    items = []
    total_pagado = 0.0
    total_viajes = 0.0
    total_transferido = 0.0
    for v in viajes:
        monto = float(v.get("total_fare") or 0)
        chofer = choferes.get(str(v.get("driver_id") or ""), {})
        completado = v.get("completed_at")
        items.append({
            "tipo": "viaje",
            "trip_id": v.get("trip_id"),
            "concepto": "Pago de viaje",
            "monto": round(monto, 2),
            "metodo": v.get("payment_method"),
            "recargo_transferencia": round(
                float(v.get("recargo_transferencia") or 0), 2),
            "contraparte_telefono": _telefono_visible(
                chofer.get("numero_de_telefono")),
            "contraparte_nombre": _nombre_doc(chofer),
            "fecha": completado.isoformat() if completado else None,
            "currency": v.get("currency") or "CUP",
        })
        total_pagado += monto
        total_viajes += monto

    for t in transferencias:
        monto = float(t.get("amount") or 0)
        otro = otros_clientes.get(str(t.get("gateway_reference") or ""), {})
        creado = t.get("created_at")
        items.append({
            "tipo": "transferencia",
            "transaction_id": t.get("transaction_id"),
            "concepto": ("Transferencia enviada" if monto < 0
                         else "Transferencia recibida"),
            "monto": round(monto, 2),
            "metodo": "Billetera",
            "recargo_transferencia": 0.0,
            "contraparte_telefono": _telefono_visible(
                otro.get("numero_de_telefono")),
            "contraparte_nombre": _nombre_doc(otro),
            "fecha": creado.isoformat() if creado else None,
            "currency": "CUP",
        })
        if monto < 0:
            total_pagado += abs(monto)
            total_transferido += abs(monto)

    items.sort(key=lambda i: i.get("fecha") or "", reverse=True)

    cliente = None
    try:
        cliente = cliente_coleccion.find_one({"_id": to_mongo_id(client_id)})
    except Exception:
        cliente = None
    return {
        "client_id": client_id,
        "telefono": _telefono_visible(
            (cliente or {}).get("numero_de_telefono")),
        "nombre": _nombre_doc(cliente or {}),
        "items": items,
        "total_pagado": round(total_pagado, 2),
        "total_viajes": round(total_viajes, 2),
        "total_transferido": round(total_transferido, 2),
        "currency": "CUP",
    }


@router.get("/clients/{client_id}/fondo")
async def api_get_client_fondo(client_id: str):
    try:
        doc = cliente_coleccion.find_one({"_id": to_mongo_id(client_id)})
    except Exception:
        doc = None
    if not doc:
        raise HTTPException(status_code=404, detail="Cliente no encontrado")
    return {
        "client_id": client_id,
        "nombre": _nombre_doc(doc),
        "telefono": _telefono_visible(doc.get("numero_de_telefono")),
        "fondo": float(doc.get("Fondo") or 0),
    }


@router.post("/clients/{client_id}/transfer")
async def api_transfer_client_fondo(client_id: str, body: ClientTransferCreate):
    """Transferencia de billetera a billetera entre pasajeros.

    Igual que el chofer: el destino se identifica por telefono y las dos
    partes quedan en el libro de `transactions` para el historial.
    """
    amount = round(float(body.amount), 2)
    if amount <= 0:
        raise HTTPException(status_code=400, detail="El monto debe ser mayor que 0")

    try:
        sender = cliente_coleccion.find_one({"_id": to_mongo_id(client_id)})
    except Exception:
        sender = None
    if not sender:
        raise HTTPException(status_code=404, detail="Cliente no encontrado")

    recipient = _buscar_por_telefono(
        cliente_coleccion, body.to_client_phone or "")
    if not recipient:
        raise HTTPException(
            status_code=404, detail="Cliente destino no encontrado")
    recipient_id = from_mongo_id(recipient["_id"])
    if recipient_id == client_id:
        raise HTTPException(
            status_code=400, detail="No puedes transferirte a ti mismo")

    sender_fondo = float(sender.get("Fondo") or 0)
    if sender_fondo + 0.009 < amount:
        raise HTTPException(status_code=400, detail="Fondo insuficiente")

    try:
        cliente_coleccion.update_one(
            {"_id": to_mongo_id(client_id)}, {"$inc": {"Fondo": -amount}})
        cliente_coleccion.update_one(
            {"_id": recipient["_id"]}, {"$inc": {"Fondo": amount}})
        txn_out = create_transaction(
            None, client_id, "client", -amount, "transfer",
            payment_gateway="fondo_transfer", gateway_reference=recipient_id)
        txn_in = create_transaction(
            None, recipient_id, "client", amount, "transfer",
            payment_gateway="fondo_transfer", gateway_reference=client_id)
        update_transaction_status(txn_out, "completed")
        update_transaction_status(txn_in, "completed")
    except Exception:
        cliente_coleccion.update_one(
            {"_id": to_mongo_id(client_id)}, {"$inc": {"Fondo": amount}})
        cliente_coleccion.update_one(
            {"_id": recipient["_id"]}, {"$inc": {"Fondo": -amount}})
        raise HTTPException(
            status_code=500, detail="No se pudo completar la transferencia")

    return {
        "ok": True,
        "amount": amount,
        "to_client_phone": _telefono_visible(
            recipient.get("numero_de_telefono")),
        "to_client_name": _nombre_doc(recipient),
        "fondo_restante": round(sender_fondo - amount, 2),
    }


# ===================== ENDPOINTS: DRIVER PAYOUTS =====================

@router.post("/driver-payouts", status_code=201)
async def api_create_payout(body: DriverPayoutCreate):
    try:
        payout_id = create_driver_payout(
            driver_id=body.driver_id,
            period_start=body.period_start,
            period_end=body.period_end,
            total_earnings=body.total_earnings,
            commission=body.commission,
            net_amount=body.net_amount,
        )
        return {"payout_id": payout_id, "message": "Liquidacion creada correctamente"}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@router.patch("/driver-payouts/{payout_id}/status")
async def api_update_payout_status(payout_id: str, body: PayoutStatusUpdate):
    try:
        ok = update_payout_status(payout_id, body.status)
        if not ok:
            raise HTTPException(status_code=404, detail="Liquidacion no encontrada")
        return {"message": f"Estado de liquidacion actualizado a '{body.status}'"}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@router.get("/driver-payouts/{payout_id}")
async def api_get_payout(payout_id: str):
    payout = get_payout(payout_id)
    if not payout:
        raise HTTPException(status_code=404, detail="Liquidacion no encontrada")
    return payout


@router.get("/driver-payouts/driver/{driver_id}")
async def api_get_payouts_by_driver(driver_id: str, limit: int = Query(50, le=200)):
    return get_payouts_by_driver(driver_id, limit)


@router.get("/driver-payouts/pending")
async def api_get_pending_payouts(limit: int = Query(50, le=200)):
    return get_pending_payouts(limit)


# ===================== ENDPOINT: INICIALIZAR BD =====================

@router.post("/init-db")
async def api_init_db():
    init_db()
    return {"message": "Base de datos inicializada correctamente"}


class DriverLocation(BaseModel):
    lat: float
    lng: float
    # Rumbo del vehiculo (0 = norte, sentido horario). Lo envia la app del
    # chofer con cada fix del GPS: el cliente lo usa para inclinar y orientar
    # el mapa hacia adelante, como la vista 3D del chofer.
    bearing: Optional[float] = None
    # Velocidad en km/h. Decide el zoom dinamico de la camara 3D del cliente
    # (mas horizonte al acelerar) y viaja tambien por WebSocket.
    speed: Optional[float] = None

class DriverStatusUpdate(BaseModel):
    status: str  # available | busy | on_trip | offline

@router.post("/drivers/{driver_id}/location")
async def api_set_driver_location(driver_id: str, body: DriverLocation):
    await update_driver_location(driver_id, body.lng, body.lat)
    if body.bearing is not None:
        try:
            await garnet.set(
                f"driver:bearing:{driver_id}",
                str(round(float(body.bearing) % 360, 1)),
                ex=120,
            )
        except Exception:
            logger.exception("No se pudo guardar el rumbo de %s", driver_id)
    if body.speed is not None:
        try:
            await garnet.set(
                f"driver:speed:{driver_id}",
                str(round(float(body.speed), 1)),
                ex=120,
            )
        except Exception:
            logger.exception("No se pudo guardar la velocidad de %s", driver_id)
    # Envia la posicion a Traccar para ir tejiendo la ruta del viaje.
    asyncio.create_task(
        asyncio.to_thread(_forward_driver_position_to_traccar, driver_id, body.lat, body.lng)
    )
    return {"message": "Ubicacion actualizada", "driver_id": driver_id}


@router.get("/trips/{trip_id}/driver-route")
async def api_trip_driver_route(trip_id: str):
    """Ultimo trazado compartido por el chofer para este viaje.

    El evento WS `trip_route_updated` solo llega a quien estaba suscrito en
    ese instante. Si al pasajero se le cayo el socket (o manda la app a medio
    recalculo), aqui puede recuperar el trazado vigente sin pedir a OSRM la
    ruta PLANIFICADA vieja. Devuelve `found: false` si el chofer no compartio
    nada todavia (la app del cliente sigue con su plan propia).
    """
    raw = None
    try:
        raw = await garnet.get(f"trip:ruta:{trip_id}")
    except Exception:
        logger.exception("No se pudo leer la ruta del chofer %s", trip_id)
    if not raw:
        return {"trip_id": trip_id, "found": False, "points": []}
    try:
        datos = json.loads(raw) if isinstance(raw, (str, bytes)) else raw
        coords = (((datos or {}).get("geometry") or {}).get("coordinates")) or []
    except (TypeError, ValueError):
        return {"trip_id": trip_id, "found": False, "points": []}
    return {
        "trip_id": trip_id,
        "found": bool(coords) and len(coords) >= 2,
        "points": [
            {"lat": c[1], "lng": c[0]}
            for c in coords
            if isinstance(c, (list, tuple)) and len(c) >= 2
        ],
    }


@router.get("/trips/{trip_id}/route")
async def api_trip_route(trip_id: str):
    """Devuelve la ruta recorrida (posiciones registradas en Traccar)
    durante el viaje, para dibujarla en los mapas de chofer y cliente."""
    trip = get_trip(trip_id)
    if not trip:
        raise HTTPException(status_code=404, detail="Viaje no encontrado")
    driver_id = trip.get("driver_id")
    start = trip.get("started_at")
    points: list[dict] = []
    if driver_id and start:
        end = trip.get("completed_at") or datetime.now(timezone.utc)
        points = await asyncio.to_thread(_get_traccar_route, driver_id, start, end)
    return {"trip_id": trip_id, "points": points}

@router.post("/drivers/{driver_id}/status")
async def api_set_driver_status(driver_id: str, body: DriverStatusUpdate):
    await set_driver_status(driver_id, body.status)
    return {"message": f"Estado = {body.status}", "driver_id": driver_id}


# ===================== MAIN =====================

#if __name__ == "__main__":
    #init_pool()
    #init_db()
    #print("Base de datos inicializada correctamente.")

    #print("\nVerificando usuarios en MongoDB...")
    #for c in cliente_coleccion.find():
     #   print(f"  Cliente: {from_mongo_id(c['_id'])} - {c.get('Nombre', 'N/A')} {c.get('Apellidos', '')}")
    #for d in chofer_coleccion.find():
    #    print(f"  Conductor: {from_mongo_id(d['_id'])} - {d.get('Nombre', 'N/A')} {d.get('Apellidos', '')}")

    #import uvicorn
    #uvicorn.run(app, host="0.0.0.0", port=8000)
