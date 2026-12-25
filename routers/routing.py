"""Ruteo y map-matching del conductor.

El endpoint existe por dos razones:

  1. El movil no sale a internet de forma fiable. Todo lo que necesite la
     navegacion pasa por el backend, que a su vez habla con OSRM.
  2. Centraliza los parametros. Si el umbral de desvio o el perfil cambian,
     se cambian aqui y no en cada instalacion de la app.

Formato de la respuesta: identico al que ya devuelve el servicio de routing de
la app, para que `OsrmRoute` pueda leerlo sin cambios. La geometria va en
GeoJSON (`LineString`), que es lo que entiende la capa del mapa.

Desde la version 1.0.53 se anade `POST /match`: un proxy a OSRM `/match`
(HMM/Viterbi sobre la red OSM) que recibe la ventana de fixes GPS con su
precision y devuelve la traza encajada, las aristas/steps y los nodos. El
cliente usa ese resultado como decision LOGICA de calle; el marcador se sigue
dibujando en tiempo real con el filtro local.
"""
import os
import sys

sys.path.insert(0, "E:\\Taxi_Rapid")

from fastapi import APIRouter, HTTPException
from pydantic import BaseModel, Field
from typing import Any, Dict, List, Optional

import httpx

from routers import vias_restringidas

router = APIRouter(prefix="/api/routing", tags=["Routing"])

# El mismo servidor que usa la app para la ruta inicial. Se deja configurable
# por entorno para poder apuntar a una instancia propia sin tocar codigo.
OSRM_BASE = os.getenv(
    "OSRM_ROUTE_BASE", "https://router.project-osrm.org/route/v1/driving"
)
# Servicio de map-matching de traza (`/match`). Es el mismo motor OSRM, pero
# con el plugin de matching (HMM/Viterbi sobre la red): recibe una secuencia de
# puntos con su radio de incertidumbre y devuelve la traza encajada.
OSRM_MATCH = os.getenv(
    "OSRM_MATCH_BASE", "https://router.project-osrm.org/match/v1/driving"
)

# Perfiles que acepta OSRM en el path. La app solo usa `driving`; el resto se
# permite por si el taxi necesita otro perfil mas adelante.
_PERFILES = {"driving", "cycling", "walking"}

# Cortafuegos de OSRM: rechaza peticiones demasiado seguidas. Con estos valores
# se puede atender un desvio por conductor sin acercarse al limite.
_TIMEOUT_S = 10.0

# El matching de una ventana de 8 fixes tarda mas que una ruta normal. Se le da
# un margen mayor para que un OSRM lento no devuelva 504 en cada interseccion.
_TIMEOUT_MATCH_S = 12.0

# Radio maximo que se le pasa a OSRM por fix, en metros. `radiuses` acota la
# busqueda de OSRM a la incertidumbre real del GPS; un tope evita que una
# accuracy absurda (200 m) convierta el matching en una loteria.
_RADIO_MATCH_MAX_M = 60.0
_RADIO_MATCH_MIN_M = 8.0

# Numero maximo de fixes que acepta una ventana de matching.
_MAX_FIXES_MATCH = 12


class Punto(BaseModel):
    """Coordenada en el orden que espera la app: latitud primero."""
    lat: float
    lng: float


class RecalcularRequest(BaseModel):
    """Peticion de recalculo.

    `previous_route_id` es opcional y va para traza: el backend no guarda
    rutas, asi que hoy no lo usa para nada. Se acepta para que el contrato no
    cambie cuando se implemente el historial.
    """
    origin: Punto
    destination: Punto
    profile: str = Field(default="driving")
    # Tipo de vehiculo activo del chofer (`moto`/`triciclo` evitan las vias
    # donde OSM marca motorcycle=no, como el tunel y 5ta Avenida).
    vehicle_type: Optional[str] = None
    previous_route_id: Optional[str] = None


class RecalcularResponse(BaseModel):
    route: Dict[str, Any]
    distance_meters: float
    duration_seconds: float
    geometry: Dict[str, Any]
    # Los steps y los nodos son ADITIVOS: una app vieja que solo lee
    # `geometry` sigue funcionando igual.
    steps: List[Dict[str, Any]] = Field(default_factory=list)
    nodes: List[int] = Field(default_factory=list)


class FixGps(BaseModel):
    """Un fix de la ventana de matching."""
    lat: float
    lng: float
    accuracy: Optional[float] = None
    timestamp: Optional[float] = None
    # Rumbo del GPS en grados (0 = norte) si la app lo tiene. OSRM no lo usa,
    # se devuelve en la respuesta para que el cliente pueda diagnosticar.
    bearing: Optional[float] = None


class MatchRequest(BaseModel):
    """Ventana de fixes para el map-matching de traza."""
    fixes: List[FixGps]
    profile: str = Field(default="driving")
    radio_max_m: float = Field(default=_RADIO_MATCH_MAX_M, ge=5, le=200)


def _perfil_valido(perfil: str) -> str:
    p = (perfil or "driving").lower()
    if p not in _PERFILES:
        raise HTTPException(
            status_code=400,
            detail=f"Perfil no soportado: {perfil}. Use uno de {sorted(_PERFILES)}.",
        )
    return p


async def _get_osrm(url: str, timeout: float = _TIMEOUT_S) -> Dict[str, Any]:
    """GET a OSRM con los errores ya traducidos a HTTPException."""
    try:
        async with httpx.AsyncClient(timeout=timeout) as cliente:
            resp = await cliente.get(url)
    except httpx.TimeoutException:
        raise HTTPException(status_code=504, detail="OSRM no respondio a tiempo.")
    except httpx.HTTPError as e:
        raise HTTPException(status_code=502, detail=f"No se pudo contactar OSRM: {e}")

    if resp.status_code != 200:
        raise HTTPException(status_code=502, detail=f"OSRM devolvio {resp.status_code}.")
    try:
        return resp.json()
    except ValueError:
        raise HTTPException(status_code=502, detail="OSRM devolvio una respuesta ilegible.")


def _coords_linea(geometria: Any) -> List[List[float]]:
    """Normaliza una LineString GeoJSON a [[lng, lat], ...]."""
    if not isinstance(geometria, dict):
        return []
    if geometria.get("type") != "LineString":
        return []
    coords = geometria.get("coordinates") or []
    salida: List[List[float]] = []
    for par in coords:
        if isinstance(par, (list, tuple)) and len(par) >= 2:
            try:
                salida.append([float(par[0]), float(par[1])])
            except (TypeError, ValueError):
                continue
    return salida


def _nodos_de(paso: Dict[str, Any]) -> List[int]:
    """Nodos OSM de union de un step.

    OSRM con `annotations=nodes` deja los nodos en `step.annotation.nodes` y en
    `leg.annotation.nodes`. Se prefiere el del step; si falta, se devuelve la
    lista vacia en vez de inventar indices.
    """
    anot = paso.get("annotation") or {}
    nodos = anot.get("nodes")
    if isinstance(nodos, list):
        return [int(n) for n in nodos if isinstance(n, (int, float))]
    return []


def _paso_a_dict(paso: Dict[str, Any]) -> Dict[str, Any]:
    maniobra = paso.get("maneuver") or {}
    loc = maniobra.get("location") or [None, None]
    lng_m, lat_m = (loc + [None, None])[:2]
    geometria = paso.get("geometry")
    coords = _coords_linea(geometria)
    nodos = _nodos_de(paso)
    nombre = (paso.get("name") or "").strip()
    return {
        "nombre": nombre,
        "tipo_maniobra": str(maniobra.get("type") or ""),
        "modificador": str(maniobra.get("modifier") or ""),
        "distancia_metros": float(paso.get("distance") or 0),
        "duracion_segundos": float(paso.get("duration") or 0),
        "coordenada": (
            {"lat": float(lat_m), "lng": float(lng_m)}
            if lng_m is not None and lat_m is not None
            else None
        ),
        "geometria": {"type": "LineString", "coordinates": coords} if coords else None,
        "nodos": nodos,
    }


def _steps_y_nodos(ruta: Dict[str, Any]) -> tuple[List[Dict[str, Any]], List[int]]:
    pasos: List[Dict[str, Any]] = []
    nodos: List[int] = []
    etapas = ruta.get("legs", [])
    for i_etapa, etapa in enumerate(etapas):
        anot = etapa.get("annotation") or {}
        nodos_etapa = anot.get("nodes") or []
        if isinstance(nodos_etapa, list):
            nodos.extend(int(n) for n in nodos_etapa if isinstance(n, (int, float)))
        steps = etapa.get("steps", [])
        for i_paso, paso in enumerate(steps):
            tipo = (paso.get("maneuver") or {}).get("type")
            # OSRM parte la ruta en una etapa por cada waypoint intermedio y
            # agrega un `arrive`/`depart` en el punto de paso. No son
            # maniobras reales: mostrarlas diria "Llegó a su destino" a mitad
            # del recorrido.
            if len(etapas) > 1:
                if (i_paso == len(steps) - 1 and i_etapa < len(etapas) - 1
                        and tipo == "arrive"):
                    continue
                if i_paso == 0 and i_etapa > 0 and tipo == "depart":
                    continue
            pasos.append(_paso_a_dict(paso))
    return pasos, nodos


def _serie_tiempos(tiempos: List[Optional[float]]) -> List[int]:
    """Timestamps en segundos enteros y estrictamente crecientes, o `[]`.

    OSRM exige una serie monotona: si dos fixes caen en el mismo segundo (o la
    app manda el mismo `timestamp` repetido), la peticion entera se rechaza,
    asi que en ese caso es mejor resolver el matching sin tiempos.

    Van como enteros porque el servidor publico responde 400 si lleva
    decimales (`...6000.000`), y entonces el endpoint devolvia 502.
    """
    if not tiempos or any(t is None for t in tiempos):
        return []
    try:
        serie = [int(round(float(t))) for t in tiempos]  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return []
    if all(b > a for a, b in zip(serie, serie[1:])):
        return serie
    return []


def _encajados(cuerpo: Dict[str, Any]) -> int:
    """Cuantos fixes de la ventana encajo OSRM (`tracepoints` no nulos)."""
    return sum(1 for tp in (cuerpo.get("tracepoints") or []) if tp)


def _instruccion(tipo: str, modificador: Optional[str], nombre: str) -> str:
    nombre = (nombre or "").strip()
    calle = f" por {nombre}" if nombre else ""
    segun_mod = {
        "left": "Gire a la izquierda%s" % calle,
        "right": "Gire a la derecha%s" % calle,
        "slight left": "Ligero cambio a la izquierda%s" % calle,
        "slight right": "Ligero cambio a la derecha%s" % calle,
        "sharp left": "Giro fuerte a la izquierda%s" % calle,
        "sharp right": "Giro fuerte a la derecha%s" % calle,
        "straight": "Siga recto%s" % calle,
        "uturn": "De la vuelta en U%s" % calle,
    }
    switch = {
        "depart": "Salga%s" % calle,
        "straight": "Continúe recto%s" % calle,
        "turn": segun_mod.get(modificador, "Gire%s" % calle),
        "new name": "Continúe%s" % calle,
        "merge": "Incorpórese%s" % calle,
        "on ramp": "Tome el acceso%s" % calle,
        "off ramp": "Tome la salida%s" % calle,
        "end of road": segun_mod.get(modificador, "Al final de la calle gire%s" % calle),
        "roundabout": "Rotonda: prepárese para girar%s" % calle,
        "rotary": "Roseta: prepárese para girar%s" % calle,
        "exit roundabout": "Salga de la rotonda%s" % calle,
        "fork": segun_mod.get(modificador, "Manténgase en la bifurcación%s" % calle),
        "arrive": "Llegó a su destino",
    }
    texto = switch.get(tipo)
    if not texto and modificador:
        texto = segun_mod.get(modificador)
    return texto or "Continúe hacia su destino"


def _url_ruta_puntos(puntos: List[tuple[float, float]],
                     alternatives: bool = False) -> str:
    """URL de OSRM para una lista de (lat, lng)."""
    coords = ";".join(f"{lng},{lat}" for lat, lng in puntos)
    alt = "true" if alternatives else "false"
    return (
        f"{OSRM_BASE}/{coords}"
        f"?overview=full&geometries=geojson&steps=true"
        f"&alternatives={alt}&annotations=nodes"
    )


async def _ruta_para_vehiculo(origin: Punto, destination: Punto,
                              perfil: str, vehicle_type: Optional[str]
                              ) -> Optional[Dict[str, Any]]:
    """Ruta de OSRM respetando las vias prohibidas de moto/triciclo.

    Para coches devuelve la primera ruta sin tocar nada. Para moto/triciclo,
    si la ruta directa usa una via con `motorcycle=no` (5ta Avenida, Tunel de
    la Bahia, etc.) fuerza un rodeo con waypoints por 1ra/3ra Avenida.
    Devuelve None si no existe ninguna ruta legal entre los puntos.
    """
    origen = (origin.lat, origin.lng)
    destino = (destination.lat, destination.lng)
    cuerpo = await _get_osrm(_url_ruta_puntos([origen, destino]))
    rutas = cuerpo.get("routes") or []
    if not rutas:
        return None
    ruta = rutas[0]
    if (perfil != "driving"
            or not vias_restringidas.es_vehiculo_restringido(vehicle_type)):
        return ruta
    malos = vias_restringidas.pasos_prohibidos(
        ruta, origen, destino, vehicle_type)
    if not malos:
        return ruta

    # 1. Tunel de la Bahia: rodear la bahia por Avenida del Puerto, Anillo
    #    del Puerto, Via Blanca y Via Monumental (sin cruzar el tunel).
    if any(vias_restringidas.es_paso_tunel(m.get("nombre")) for m in malos):
        for vias in vias_restringidas.vias_desvio_tunel():
            try:
                respuesta = await _get_osrm(
                    _url_ruta_puntos([origen] + vias + [destino]))
            except HTTPException:
                continue
            for candidata in respuesta.get("routes") or []:
                if not vias_restringidas.pasos_prohibidos(
                        candidata, origen, destino, vehicle_type):
                    return candidata

    # 2. 5ta Avenida: rodear por 3ra Avenida (Miramar/Playa). Si 3ra va en
    #    sentido contrario en algun tramo, se usa 1ra Avenida como respaldo.
    desvios = vias_restringidas.vias_desvio(malos)
    for grupo in ("3ra", "1ra"):
        vias = desvios.get(grupo) or []
        if not vias:
            continue
        try:
            respuesta = await _get_osrm(
                _url_ruta_puntos([origen] + vias + [destino]))
        except HTTPException:
            continue
        for candidata in respuesta.get("routes") or []:
            if not vias_restringidas.pasos_prohibidos(
                    candidata, origen, destino, vehicle_type):
                return candidata
    return None


def _ruta_legal_o_404(ruta: Optional[Dict[str, Any]],
                      req: RecalcularRequest) -> Dict[str, Any]:
    if ruta is not None:
        return ruta
    if vias_restringidas.es_vehiculo_restringido(req.vehicle_type):
        raise HTTPException(
            status_code=404,
            detail=("No hay ruta permitida para ese vehiculo sin usar vias "
                    "restringidas."),
        )
    raise HTTPException(status_code=404, detail="No hay ruta entre esos puntos.")


@router.post("/recalculate", response_model=RecalcularResponse)
async def recalcular(req: RecalcularRequest):
    """Recalcula la ruta entre origen y destino.

    Devuelve 502 si OSRM no responde o no encuentra ninguna ruta, que es lo
    que la app necesita distinguir de un error de red propio.
    """
    perfil = _perfil_valido(req.profile)

    ruta = _ruta_legal_o_404(
        await _ruta_para_vehiculo(
            req.origin, req.destination, perfil, req.vehicle_type),
        req,
    )
    geometria = ruta.get("geometry")
    if not isinstance(geometria, dict) or geometria.get("type") != "LineString":
        raise HTTPException(status_code=502, detail="OSRM devolvio una geometria inesperada.")

    pasos, nodos = _steps_y_nodos(ruta)
    for paso in pasos:
        paso["instruccion"] = _instruccion(
            paso.get("tipo_maniobra", ""),
            paso.get("modificador") or None,
            paso.get("nombre") or "",
        )

    return RecalcularResponse(
        route={
            "geometry": geometria,
            "distance": ruta.get("distance", 0.0),
            "duration": ruta.get("duration", 0.0),
            "steps": pasos,
            "nodes": nodos,
        },
        distance_meters=float(ruta.get("distance", 0.0)),
        duration_seconds=float(ruta.get("duration", 0.0)),
        geometry=geometria,
        steps=pasos,
        nodes=nodos,
    )


@router.post("/navegacion")
async def navegacion(req: RecalcularRequest):
    """Ruta con INDICACIONES paso a paso, para el asistente del chofer.

    Same path que `/recalculate` pero pidiendo `steps=true` a OSRM. A cada paso
    se le entrega ya traducido y tipado, en este orden:

        instruccion     texto humano ("Gire a la derecha en San Lazaro")
        tipo_maniobra   turn_left | turn_right | straight | roundabout | ...
        distancia_metros
        coordenada      {lat, lng} del punto donde ocurre la maniobra (para
                        que el asistente anote "pase por aki" por radio)
        geometria       LineString del step, para encajar la posicion contra
                        la calle exacta y no contra la polilinea entera
        nodos           nodos OSM de union, alineados con `geometria`
    """
    perfil = _perfil_valido(req.profile)
    ruta = _ruta_legal_o_404(
        await _ruta_para_vehiculo(
            req.origin, req.destination, perfil, req.vehicle_type),
        req,
    )

    pasos, nodos = _steps_y_nodos(ruta)
    for paso in pasos:
        paso["instruccion"] = _instruccion(
            paso.get("tipo_maniobra", ""),
            paso.get("modificador") or None,
            paso.get("nombre") or "",
        )

    return {
        "origin": {"lat": req.origin.lat, "lng": req.origin.lng},
        "destination": {"lat": req.destination.lat, "lng": req.destination.lng},
        "geometry": ruta.get("geometry"),
        "distance_meters": float(ruta.get("distance") or 0),
        "duration_seconds": float(ruta.get("duration") or 0),
        "steps": pasos,
        "nodes": nodos,
    }


@router.post("/match")
async def match_traza(req: MatchRequest):
    """Map-matching de una ventana de fixes GPS contra la red OSM.

    Sustituye la eleccion heuristica de calle por el HMM/Viterbi de OSRM:

      * entrada: 5–8 fixes con `accuracy` (radio de incertidumbre) y, si se
        puede, `timestamp`;
      * `radiuses` = accuracy real de cada fix, acotada a
        [_RADIO_MATCH_MIN_M, _RADIO_MATCH_MAX_M];
      * `gaps=ignore` deja fuera los fixes imposibles sin romper la traza;
      * devuelve la geometria encajada, los steps con nombre/sentido, los
        nodos OSM de union y el punto encajado de cada fix.

    El cliente NO debe usar la respuesta para mover el marcador: la decision
    es logica (calle/arista/progreso). El dibujo en tiempo real lo lleva el
    filtro local.
    """
    _perfil_valido(req.profile)
    if len(req.fixes) < 2:
        raise HTTPException(status_code=400, detail="Se necesitan al menos 2 fixes.")
    if len(req.fixes) > _MAX_FIXES_MATCH:
        raise HTTPException(
            status_code=400,
            detail=f"Demasiados fixes: maximo {_MAX_FIXES_MATCH}.",
        )

    coords = ";".join(f"{f.lng},{f.lat}" for f in req.fixes)
    radios = ";".join(
        f"{min(max(float(f.accuracy or _RADIO_MATCH_MIN_M), _RADIO_MATCH_MIN_M), req.radio_max_m):.1f}"
        for f in req.fixes
    )

    query = (
        "?overview=full&geometries=geojson&steps=true&gaps=ignore"
        "&tidy=false&annotations=nodes"
        f"&radiuses={radios}"
    )
    url = f"{OSRM_MATCH}/{coords}{query}"

    # `timestamps` solo si TODOS los fixes traen uno y la serie, ya en
    # segundos enteros, sigue siendo estrictamente creciente: OSRM rechaza la
    # peticion entera si no lo es.
    serie = _serie_tiempos([f.timestamp for f in req.fixes])
    url_tiempos = (
        f"{url}&timestamps=" + ";".join(str(t) for t in serie) if serie else None
    )

    cuerpo = await _get_osrm(url_tiempos or url, timeout=_TIMEOUT_MATCH_S)

    # Con `timestamps`, OSRM descarta los fixes que no caben en el tiempo
    # disponible: una calle de un solo sentido obliga a rodear la manzana y el
    # hueco entre dos fixes no alcanza, asi que media ventana se queda sin
    # encajar. Si se cae mas de la mitad, se repite sin tiempos. Para decidir
    # la calle interesa que encajen todos los fixes, no la velocidad.
    if url_tiempos and _encajados(cuerpo) * 2 < len(req.fixes):
        sin_tiempos = await _get_osrm(url, timeout=_TIMEOUT_MATCH_S)
        if _encajados(sin_tiempos) > _encajados(cuerpo):
            cuerpo = sin_tiempos
    matchings = cuerpo.get("matchings") or []
    if not matchings:
        raise HTTPException(
            status_code=404,
            detail="OSRM no pudo encajar la traza en ninguna calle.",
        )

    m = matchings[0]
    geometria = m.get("geometry")
    pasos, nodos = _steps_y_nodos(m)

    # Punto encajado de cada fix. `tracepoints[i]` puede ser null cuando OSRM
    # no encontro calle para ese fix; se conserva el indice para no desalinear
    # la ventana del cliente.
    #
    # OJO: en la respuesta de OSRM `/match` la lista `tracepoints` va en la
    # RAIZ del cuerpo, al mismo nivel que `matchings`, no dentro de cada
    # matching. Leerla de `m` devolvia siempre una lista vacia.
    puntos: List[Dict[str, Any]] = []
    tracepoints = cuerpo.get("tracepoints") or []
    for i, tp in enumerate(tracepoints):
        if not tp:
            puntos.append({"indice": i, "encajado": False})
            continue
        loc = tp.get("location") or [None, None]
        lng_t, lat_t = (loc + [None, None])[:2]
        puntos.append({
            "indice": i,
            "encajado": lat_t is not None and lng_t is not None,
            "lat": float(lat_t) if lat_t is not None else None,
            "lng": float(lng_t) if lng_t is not None else None,
            "nombre": tp.get("name"),
            "indice_step": tp.get("waypoint_index"),
            "alternativas": tp.get("alternatives_count"),
        })

    return {
        "ok": True,
        "confianza": float(m.get("confidence") or 0.0),
        "geometria": geometria,
        "distancia_m": float(m.get("distance") or 0),
        "duracion_s": float(m.get("duration") or 0),
        "steps": pasos,
        "nodos": nodos,
        "puntos": puntos,
        "origen": "osrm:match",
    }


@router.get("/salud")
async def salud():
    """Comprueba si OSRM responde, para diagnostico."""
    url = f"{OSRM_BASE}/-82.3666,23.1136;-82.35,23.12?overview=false"
    try:
        async with httpx.AsyncClient(timeout=_TIMEOUT_S) as cliente:
            resp = await cliente.get(url)
        return {"osrm": "ok" if resp.status_code == 200 else f"http_{resp.status_code}"}
    except httpx.HTTPError as e:
        raise HTTPException(status_code=502, detail=f"OSRM inaccesible: {e}")
