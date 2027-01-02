"""Actualizaciones OTA de las apps.

Tres endpoints:

* `GET /healthz`  -> *liveness*. 200 mientras el proceso viva. No toca la BD:
  Render puede reiniciar el contenedor sin esperar a Postgres.
* `GET /readyz`   -> *readiness*. 200 solo si la BD principal responde. Render
  no manda trafico a una instancia que aun no esta lista, y no la tumba por un
  fallo transitorio de Mongo.
* `GET /app/version` -> decide si la app que pregunta necesita un parche
  ligero (`patch`), el APK completo (`apk`) o nada (`none`).

## Cliente: sin OTA

La app del pasajero se distribuye solo por Google Play: `?app=client` responde
siempre `none`. Play gestiona las actualizaciones.

## Chofer: APK universal

El APK del chofer es universal (`arm64-v8a` + `armeabi-v7a` en un solo
archivo), asi que no hay APK por ABI ni parches separados por arquitectura.

El estado vive en `static/ota_driver.json`:

```json
{
  "app": "driver",
  "latest": {"version": "1.0.53", "version_code": 6063,
             "apk": "RapiTaxi_Chofer.apk"},
  "releases": [
    {"version": "1.0.53", "version_code": 6063},
    {"version": "1.0.52", "version_code": 6062}
  ],
  "patches": [
    {"version": "1.0.53-p1", "target_version_code": 6062,
     "file": "patch_chofer_6062.zip", "md5": "..."}
  ],
  "force_update_below": 0
}
```

Reglas (estrictas):

* app == latest                       -> `none`
* `force_update_below` > 0 y `versionCode` instalado por debajo del umbral
                                       -> `apk` (cierre de transicion)
* con `force_update_below` en 0, una version desconocida mas vieja -> `none`
  (modo transicion: la flota vieja, de otro paquete y firma, sigue trabajando)
* app hasta `_MAX_PATCH_DISTANCE` versiones por detras:
    * si hay un parche compilado para SU `versionCode` -> `patch`
    * si no hay parche para ese APK base             -> `apk`
* app mas atras que `_MAX_PATCH_DISTANCE`           -> `apk`
* version desconocida y mas nueva que `latest` -> `none` (no degradar)

Se conservan solo la version actual y la inmediatamente anterior: los parches
se generan unicamente desde la anterior. Mas atras, APK completo.

El parche se ata al `versionCode` del APK instalado (`target_version_code`).
Asi un parche construido para la 1.0.52 nunca se aplica sobre la 1.0.51.

Un parche solo se sirve si lleva a la version ACTUAL (`version` empieza por
`latest.version + '-'`). Si se sirviera uno viejo, la app quedaria marcada
como parcheada en una version intermedia y no volveria a actualizarse.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any
from urllib.parse import quote

from fastapi import APIRouter, Header, HTTPException, Query, Request, Response
from pydantic import BaseModel

router = APIRouter(tags=["ota"])

STATIC_DIR = Path(__file__).resolve().parent.parent / "static"

# Alias aceptados por el parametro `app`.
_APP_ALIASES = {
    "client": "client",
    "cliente": "client",
    "taxi_client": "client",
    "pasajero": "client",
    "driver": "driver",
    "chofer": "driver",
    "taxi_driver": "driver",
    "conductor": "driver",
}

_MANIFEST_FILES = {
    "client": "ota_client.json",
    "driver": "ota_driver.json",
}

_DEFAULT_APKS = {
    "client": "app_latest.apk",
    "driver": "RapiTaxi_Chofer.apk",
}

# APK por arquitectura. El del chofer es universal: el mismo archivo sirve
# para telefonos de 32 y 64 bits. El cliente ya no usa OTA.
_APKS_POR_ABI = {
    "driver": {"32": "RapiTaxi_Chofer.apk", "64": "RapiTaxi_Chofer.apk"},
}

# Cuantas versiones atras se acepta un parche. Solo existe parche para la
# version inmediatamente anterior; dos o mas atras, APK completo.
_MAX_PATCH_DISTANCE = 1


class VersionRequest(BaseModel):
    """Cuerpo alternativo para clientes que prefieran POST."""

    version_actual: str
    app: str = "client"
    version_codigo: int | None = None
    abi: str | None = None


# --------------------------------------------------------------------------
# Utilidades
# --------------------------------------------------------------------------


def _normalizar_app(app: str) -> str:
    clave = (app or "").strip().lower()
    normalizada = _APP_ALIASES.get(clave)
    if normalizada is None:
        raise HTTPException(
            status_code=400,
            detail=f"App desconocida: {app!r}. Usa 'client' o 'driver'.",
        )
    return normalizada


def _base_publica(request: Request) -> str:
    """URL publica del backend, sin barra final.

    En Render la peticion llega por el proxy interno, asi que el esquema y el
    host reales vienen en `X-Forwarded-Proto` / `X-Forwarded-Host`. Sin esto la
    URL de descarga saldria en `http://` y Android bloquea el trafico en claro:
    el APK y el parche no se podrian bajar. `PUBLIC_BASE_URL` sigue mandando si
    esta definido (util si algun dia hay CDN delante).
    """
    base = (os.getenv("PUBLIC_BASE_URL") or "").strip().rstrip("/")
    if base:
        return base
    esquema = (
        request.headers.get("x-forwarded-proto") or request.url.scheme or "https"
    ).split(",")[0].strip()
    host = (
        request.headers.get("x-forwarded-host")
        or request.headers.get("host")
        or request.url.netloc
    ).split(",")[0].strip()
    return f"{esquema}://{host}".rstrip("/")


def _url_estatica(request: Request, archivo: str) -> str:
    # quote() protege nombres con espacios aunque los manifiestos solo usen
    # nombres ASCII simples ("RapiTaxi_Chofer.apk", "patch_chofer_6062.zip").
    return f"{_base_publica(request)}/static/{quote(archivo)}"


def _version_limpia(valor: str) -> str:
    """Normaliza lo que reporta la app: `1.0.26+3` -> `1.0.26`, `1.0.26-p1` -> `1.0.26`.

    Tras aplicar un parche la app reporta la version del parche (`-p1`) pero
    conserva el `versionCode` del APK base. Sin quitar el sufijo ese telefono
    no coincidia con ninguna release del historial y el backend lo trataba como
    una instalacion desconocida.
    """
    limpia = (valor or "").strip().split("+", 1)[0].strip()
    return limpia.split("-", 1)[0].strip()


def _clave_version(valor: str) -> tuple:
    """Ordena versiones tipo `1.0.2`. Los tramos no numericos comparan como 0.

    No se usa `packaging` para no agregar una dependencia solo por esto, y las
    versiones de estas apps son siempre `mayor.menor.parche`.
    """
    limpia = _version_limpia(valor)
    partes: list[Any] = []
    for tramo in limpia.split("."):
        try:
            partes.append(int(tramo))
        except ValueError:
            partes.append(0)
    # Rellenar a 3 tramos para que 1.2 y 1.2.0 sean iguales.
    while len(partes) < 3:
        partes.append(0)
    return tuple(partes[:3])


def _leer_manifiesto(app_key: str) -> dict[str, Any]:
    """Lee el manifiesto de `static/`. Si no existe, usa variables de entorno."""
    ruta = STATIC_DIR / _MANIFEST_FILES[app_key]
    if ruta.exists():
        try:
            with ruta.open("r", encoding="utf-8") as fh:
                datos = json.load(fh)
            if isinstance(datos, dict) and "latest" in datos:
                return datos
        except Exception:
            # Un manifiesto corrupto no debe tumbar la API: se cae al respaldo
            # por variables de entorno y los clientes recibiran el APK.
            pass

    sufijo = app_key.upper()
    ultima = os.getenv(f"OTA_{sufijo}_LATEST_VERSION", "1.0.0")
    codigo = int(os.getenv(f"OTA_{sufijo}_LATEST_VERSION_CODE", "1"))
    anterior = os.getenv(f"OTA_{sufijo}_PREVIOUS_VERSION")
    releases = [{"version": ultima, "version_code": codigo}]
    if anterior:
        releases.append(
            {
                "version": anterior,
                "version_code": max(codigo - 1, 1),
            }
        )
    return {
        "app": app_key,
        "latest": {
            "version": ultima,
            "version_code": codigo,
            "apk": os.getenv(f"OTA_{sufijo}_APK", _DEFAULT_APKS[app_key]),
        },
        "releases": releases,
        "patches": [],
    }


def _abi_es_32(abi: str | None, codigo: int | None) -> bool:
    """`true` si el APK instalado es de 32 bits.

    La app manda su ABI cuando puede. Si no, se deduce del `versionCode`:
    `flutter build apk --split-per-abi` desplaza armeabi-v7a +1000 (3xxx) y
    arm64-v8a +2000 (4xxx) sobre la base 2xxx.
    """
    abi_norm = (abi or "").strip().lower()
    if abi_norm:
        return "armeabi" in abi_norm or "armv7" in abi_norm
    return codigo is not None and 3000 <= codigo < 4000


def _apk_file(app_key: str, codigo: int | None, abi: str | None,
              por_defecto: str) -> str:
    if app_key not in _APKS_POR_ABI:
        return por_defecto
    return _APKS_POR_ABI[app_key]["32" if _abi_es_32(abi, codigo) else "64"]


def _abi_del_apk(codigo: int | None, abi: str | None) -> str:
    """ABI del APK **instalado**, que es la que debe tener el parche.

    Manda el `versionCode` (3xxx = 32 bits, 4xxx = 64 bits), porque un telefono
    de 64 bits puede tener instalado el APK de 32 bits: ahi el ABI del telefono
    (`abi`) no sirve para elegir el parche y hacia que la app cayera al APK
    completo. Solo si el codigo no dice nada se usa el ABI reportado.
    """
    if codigo is not None:
        if 3000 <= codigo < 4000:
            return "armeabi-v7a"
        if 4000 <= codigo < 5000:
            return "arm64-v8a"
    return (abi or "").strip().lower()


def _buscar_parche(manifiesto: dict, codigo_base: int | None,
                   version_ultima: str, abi: str | None) -> dict | None:
    """Parche compatible con el APK instalado, o `None`.

    Exige el `versionCode` exacto (un parche solo sirve para el APK base con
    el que se compilo), que lleve a la version actual y, si el manifiesto lo
    declara, el ABI del APK instalado (no el del telefono).
    """
    if not codigo_base:
        return None
    abi_apk = _abi_del_apk(codigo_base, abi)
    for parche in manifiesto.get("patches") or []:
        if not isinstance(parche, dict) or not parche.get("file"):
            continue
        try:
            if int(parche.get("target_version_code", -1)) != codigo_base:
                continue
        except (TypeError, ValueError):
            continue
        if not str(parche.get("version") or "").startswith(
                version_ultima + "-"):
            continue
        parche_abi = str(parche.get("abi") or "").strip().lower()
        if parche_abi and abi_apk and parche_abi != abi_apk:
            continue
        return parche
    return None


def _respuesta_parche(request: Request, comun: dict, parche: dict) -> dict:
    patch_url = _url_estatica(request, str(parche["file"]))
    destino = int(parche.get("target_version_code") or 0)
    return {
        **comun,
        "tipo_actualizacion": "patch",
        "url": patch_url,
        "patch_url": patch_url,
        "patch_version": str(parche.get("version") or ""),
        "patch_md5": str(parche.get("md5") or ""),
        "target_version_code": destino,
        "patch": {
            "version": str(parche.get("version") or ""),
            "patch_url": patch_url,
            "md5": str(parche.get("md5") or ""),
            "target_version_code": destino,
        },
        "mensaje": "Parche ligero disponible. Se aplicara al reabrir.",
    }


def _respuesta_apk(comun: dict, mensaje: str) -> dict:
    return {
        **comun,
        "tipo_actualizacion": "apk",
        "url": comun["url_apk"],
        "mensaje": mensaje,
    }


def _respuesta_version(
    request: Request,
    app_key: str,
    version_actual: str,
    version_codigo: int | None,
    abi: str | None,
) -> dict[str, Any]:
    if not _version_limpia(version_actual):
        raise HTTPException(status_code=400, detail="version_actual es obligatoria")

    # El pasajero se distribuye por Google Play. El backend solo avisa que
    # hay version nueva; la instalacion real la hace la tienda.
    if app_key == "client":
        manifiesto = _leer_manifiesto(app_key)
        latest = manifiesto.get("latest") or {}
        version_ultima = _version_limpia(str(latest.get("version", "1.0.0")))
        codigo_ultima = int(latest.get("version_code", 1))
        version_actual_limpia = _version_limpia(version_actual)

        if version_actual_limpia == version_ultima:
            return {
                "app": "client",
                "version_actual": version_actual_limpia,
                "version_ultima": version_ultima,
                "version_codigo_ultima": codigo_ultima,
                "tipo_actualizacion": "none",
                "url": None,
                "url_apk": None,
                "mensaje": "La app esta al dia.",
            }

        return {
            "app": "client",
            "version_actual": version_actual_limpia,
            "version_ultima": version_ultima,
            "version_codigo_ultima": codigo_ultima,
            "tipo_actualizacion": "apk",
            "url": None,
            "url_apk": None,
            "mensaje": "Hay una version nueva en Google Play.",
        }

    manifiesto = _leer_manifiesto(app_key)
    latest = manifiesto.get("latest") or {}
    version_ultima = str(latest.get("version", "1.0.0"))
    codigo_ultima = int(latest.get("version_code", 1))
    apk_manifiesto = str(latest.get("apk") or _DEFAULT_APKS[app_key])

    releases = [
        r
        for r in (manifiesto.get("releases") or [])
        if isinstance(r, dict) and r.get("version")
    ]
    if not releases:
        releases = [{"version": version_ultima, "version_code": codigo_ultima}]

    version_actual_limpia = _version_limpia(version_actual)
    clave_actual = _clave_version(version_actual_limpia)

    # Indice de la version de la app dentro del historial (0 = ultima).
    indice: int | None = None
    for i, release in enumerate(releases):
        if _version_limpia(str(release["version"])) == version_actual_limpia:
            indice = i
            break

    # `versionCode` instalado: lo manda la app; si no, se toma del historial.
    codigo_instalado = version_codigo
    if codigo_instalado is None and indice is not None:
        codigo_instalado = int(releases[indice].get("version_code", 0) or 0)

    # APK completo segun el ABI. Los telefonos de 32 bits rechazan el de 64.
    apk_file = _apk_file(app_key, codigo_instalado, abi, apk_manifiesto)
    url_apk = _url_estatica(request, apk_file)

    comun = {
        "app": app_key,
        "version_actual": version_actual_limpia,
        "version_ultima": _version_limpia(version_ultima),
        "version_codigo_ultima": codigo_ultima,
        "url_apk": url_apk,
    }

    # Al dia.
    if version_actual_limpia == _version_limpia(version_ultima):
        return {**comun, "tipo_actualizacion": "none", "url": None}

    # La app va por delante del backend (build de pruebas o version retirada):
    # no se degrada a la fuerza.
    if indice is None and clave_actual > _clave_version(version_ultima):
        return {**comun, "tipo_actualizacion": "none", "url": None}

    # Cierre de la transicion: la flota vieja (paquete y firma anteriores) no
    # puede actualizarse encima; mientras el umbral este en 0 sigue trabajando
    # con `none`. Cuando se suba `force_update_below` por encima de su
    # versionCode, recibe el APK nuevo y su dialogo la manda a instalarlo.
    umbral = int(manifiesto.get("force_update_below") or 0)
    if umbral > 0 and codigo_instalado is not None and codigo_instalado < umbral:
        return _respuesta_apk(
            comun, "Tu version ya no es compatible. Instala la nueva app.")

    # Parche ligero si existe uno compilado para el `versionCode` EXACTO del
    # APK instalado. La busqueda se hace ANTES del chequeo de transicion:
    # el manifiesto solo conserva las 2 ultimas versiones y, al publicar una
    # nueva, las bases anteriores (p.ej. 1.0.60 tras publicar la 1.0.62)
    # quedan fuera del historial. Sin este orden, esas flotas quedaban sin
    # ninguna via de actualizacion (`none`) aunque hubiera un parche seguro
    # para su versionCode exacto — el patch va atado al APK base y no puede
    # corromper una instalacion distinta.
    parche = _buscar_parche(
        manifiesto, codigo_instalado, version_ultima, abi)

    # Modo transicion abierto: una version desconocida mas vieja (la flota de
    # `com.taxirapid.taxi_driver` 1.0.42) no se bloquea ni se degrada — a no
    # ser que exista un parche para su versionCode exacto, que es la forma
    # correcta de mover esa base.
    if umbral == 0 and indice is None and parche is None:
        return {**comun, "tipo_actualizacion": "none", "url": None}

    # Un parche solo se aplica a su versionCode base EXACTO, asi que es seguro
    # servirlo aunque la version haya quedado fuera del historial reciente:
    # evita que telefonos atrasados (p.ej. 1.0.60/6070) caigan al APK completo.
    if parche is not None:
        return _respuesta_parche(request, comun, parche)

    # Sin parche compatible (instalacion anterior al sistema OTA) o salto
    # demasiado grande: APK completo.
    if indice is not None and indice > _MAX_PATCH_DISTANCE:
        return _respuesta_apk(
            comun, "Tu version esta demasiado atrasada. Instala el APK.")
    return _respuesta_apk(
        comun, "No hay parche para esta instalacion. Instala el APK.")


# --------------------------------------------------------------------------
# Endpoints de salud
# --------------------------------------------------------------------------


@router.get("/healthz")
def healthz() -> dict[str, str]:
    """Liveness: el proceso esta vivo. Nunca consulta la BD."""
    return {"status": "ok"}


@router.get("/readyz")
def readyz(response: Response) -> dict[str, Any]:
    """Readiness: Postgres responde. Mongo se informa pero no bloquea.

    El core de la app (viajes, tarifas, billetera) vive en Postgres. Si Mongo
    falla, el proceso sigue sirviendo y se recupera solo; por eso no se marca
    la instancia como no lista y Render no la reinicia en bucle.
    """
    checks: dict[str, str] = {}
    listo = True

    try:
        from routers.Solicitud_de_viajes_v4 import get_connection

        with get_connection() as conn:
            cur = conn.cursor()
            cur.execute("SELECT 1")
            cur.fetchone()
            cur.close()
        checks["postgres"] = "ok"
    except Exception as exc:  # noqa: BLE001 - se reporta el tipo, no el stack
        checks["postgres"] = f"error: {type(exc).__name__}"
        listo = False

    try:
        from routers.Solicitud_de_viajes_v4 import mongo_client

        mongo_client.admin.command("ping")
        checks["mongodb"] = "ok"
    except Exception as exc:  # noqa: BLE001
        checks["mongodb"] = f"error: {type(exc).__name__}"

    if not listo:
        response.status_code = 503
        return {"status": "not_ready", "checks": checks}
    return {"status": "ready", "checks": checks}


# --------------------------------------------------------------------------
# Version de las apps
# --------------------------------------------------------------------------


def _ip_cliente(request: Request) -> str:
    """IP real del telefono (Render va detras de un proxy)."""
    forwarded = request.headers.get("x-forwarded-for")
    if forwarded:
        return forwarded.split(",")[0].strip()
    return request.client.host if request.client else "?"


def _registrar_ping(app_key: str, version_actual: str,
                    version_codigo: int | None, abi: str | None,
                    driver_id: str | None, ip: str) -> None:
    """Deja constancia de cada consulta de version (sin identidad, salvo que
    la app la mande). Alimenta `GET /admin/app/versiones`.

    NUNCA debe romper el OTA: si Mongo falla, la consulta sigue igual.
    """
    try:
        from db.Chofer.connection import chofer_db
        from tiempo_cuba import ahora_cuba

        chofer_db.ota_ping.insert_one({
            "app": app_key,
            "version": _version_limpia(version_actual),
            "version_codigo": version_codigo,
            "abi": abi or None,
            "ip": ip,
            "driver_id": str(driver_id) if driver_id else None,
            "ts": ahora_cuba(),
        })
    except Exception:
        import logging
        logging.getLogger(__name__).debug(
            "ota: no se pudo registrar el ping de version", exc_info=True)


@router.get("/app/version")
def app_version_get(
    request: Request,
    response: Response,
    version_actual: str = Query(..., min_length=1),
    app: str = Query("client"),
    version_codigo: int | None = Query(None),
    abi: str | None = Query(None),
    driver_id: str | None = Query(None),
) -> dict[str, Any]:
    """Consulta de version. Ver las reglas en el docstring del modulo."""
    response.headers["Cache-Control"] = "no-store"
    app_key = _normalizar_app(app)
    if app_key == "driver":
        _registrar_ping(app_key, version_actual, version_codigo, abi,
                        driver_id, _ip_cliente(request))
    return _respuesta_version(
        request=request,
        app_key=app_key,
        version_actual=version_actual,
        version_codigo=version_codigo,
        abi=abi,
    )


@router.post("/app/version")
def app_version_post(
    request: Request,
    response: Response,
    body: VersionRequest,
) -> dict[str, Any]:
    """Misma logica que GET, para clientes que prefieran enviar JSON."""
    response.headers["Cache-Control"] = "no-store"
    return _respuesta_version(
        request=request,
        app_key=_normalizar_app(body.app),
        version_actual=body.version_actual,
        version_codigo=body.version_codigo,
        abi=body.abi,
    )


# --------------------------------------------------------------------------
# Panel: cuantos choferes han actualizado
# --------------------------------------------------------------------------


@router.get("/admin/app/versiones")
def app_versiones_admin(
    request: Request,
    authorization: str | None = Header(default=None),
    dias: int = Query(7, ge=1, le=90),
) -> dict[str, Any]:
    """Cuantos telefonos de chofer van en cada version de la app.

    Fuente: los pings de `GET /app/version` (ota_ping). Sin identidad por
    telefono (la app no la manda aun): se cuentan IPs distintas en la
    ventana. Un telefono con IP movil cambiante puede contar doble; es una
    aproximacion, no un censo.
    """
    from datetime import timedelta

    from db.Administración.auth import verify_token as verify_admin_token
    from db.Chofer.connection import chofer_db
    from tiempo_cuba import ahora_cuba

    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="Token requerido")
    if not verify_admin_token(authorization.split(" ", 1)[1].strip()):
        raise HTTPException(status_code=401, detail="Token invalido")

    desde = ahora_cuba() - timedelta(days=dias)
    pings = list(
        chofer_db.ota_ping.find(
            {"app": "driver", "ts": {"$gte": desde}},
            {"_id": 0, "version": 1, "version_codigo": 1, "ip": 1,
             "abi": 1, "ts": 1, "driver_id": 1},
        ).sort("ts", -1).limit(20000)
    )

    # Identidad del telefono: driver_id cuando la app lo manda (>= 1.0.61);
    # antes de eso, la IP como respaldo (aproximacion).
    def _identidad(p: dict) -> str:
        did = p.get("driver_id")
        if did:
            return "chofer:%s" % did
        return "ip:%s" % (p.get("ip") or "?")

    # Datos de los choferes identificados (nombre y telefono).
    choferes: dict[str, dict] = {}
    ids_unicos = {p.get("driver_id") for p in pings if p.get("driver_id")}
    if ids_unicos:
        from routers.Solicitud_de_viajes_v4 import (
            _telefono_visible, to_mongo_id)

        for doc in chofer_db.users.find(
                {"_id": {"$in": [to_mongo_id(str(i)) for i in ids_unicos
                                 if to_mongo_id(str(i))]}},
                {"Nombre": 1, "Apellidos": 1, "numero_de_telefono": 1,
                 "phone": 1, "email": 1}):
            choferes[str(doc["_id"])] = doc

    resumen: dict[str, dict] = {}
    identidades_vistas: dict[str, dict] = {}
    for p in pings:
        version = str(p.get("version") or "?")
        identidad = _identidad(p)
        entry = resumen.setdefault(version, {
            "version": version,
            "version_codigo": p.get("version_codigo"),
            "identidades": set(),
            "pings": 0,
            "ultimo": None,
        })
        entry["identidades"].add(identidad)
        entry["pings"] += 1
        if entry["ultimo"] is None or (p.get("ts") and p["ts"] > entry["ultimo"]):
            entry["ultimo"] = p.get("ts")

        if p.get("driver_id") and p["driver_id"] not in identidades_vistas:
            identidades_vistas[p["driver_id"]] = p

    filas = []
    for entry in resumen.values():
        identificados = [i for i in entry["identidades"]
                         if i.startswith("chofer:")]
        filas.append({
            "version": entry["version"],
            "version_codigo": entry["version_codigo"],
            "telefonos": len(entry["identidades"]),
            "identificados": len(identificados),
            "anonimos": len(entry["identidades"]) - len(identificados),
            "pings": entry["pings"],
            "ultimo_ping": entry["ultimo"],
        })
    filas.sort(key=lambda e: _clave_version(e["version"]), reverse=True)

    detalle_identificados = []
    for did, p in identidades_vistas.items():
        doc = choferes.get(str(did) or "")
        nombre = " ".join(filter(None, [
            (doc or {}).get("Nombre"), (doc or {}).get("Apellidos")])).strip()
        detalle_identificados.append({
            "driver_id": did,
            "nombre": nombre or (doc or {}).get("email") or "-",
            "telefono": _telefono_visible(
                (doc or {}).get("numero_de_telefono")
                or (doc or {}).get("phone")) if doc else None,
            "version": p.get("version"),
            "version_codigo": p.get("version_codigo"),
            "ultimo_ping": p.get("ts"),
        })
    detalle_identificados.sort(
        key=lambda e: str(e.get("version") or ""), reverse=True)

    return {
        "ventana_dias": dias,
        "pings": len(pings),
        "telefonos_aprox_total": len({
            _identidad(p) for p in pings}),
        "resumen": filas,
        "identificados": detalle_identificados,
        "nota": "Exacto solo para apps >= 1.0.61 (mandan driver_id); las "
                "anteriores se aproximan por IP.",
    }
