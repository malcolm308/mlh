"""Vias restringidas para motos y triciclos en La Habana.

OSRM publico usa el perfil `driving` de coche y no respeta las etiquetas
`motorcycle=no` de OpenStreetMap. Este modulo guarda esas vias (5ta Avenida
en Miramar/Playa, Tunel de la Bahia, tunel y accesos de 5ta, etc.) para que
el proxy de ruteo detecte cuando una ruta las usa y pueda pedir una
alternativa por calles paralelas permitidas.

Los poligonos salen de OpenStreetMap (ways con `motorcycle=no` en La Habana)
y las calles de desvio (3ra Avenida y 1ra Avenida) se usan para forzar el
rodeo con waypoints intermedios de OSRM.
"""
from __future__ import annotations

import json
import math
import unicodedata
from functools import lru_cache
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

_DATOS = Path(__file__).with_name("vias_restringidas_moto.json")

# Mismos ejes locales que usa el resto del backend para distancias cortas.
_LAT0 = 23.12
_LON0 = -82.38
_KX = 111320.0 * math.cos(math.radians(_LAT0))
_KY = 110540.0

_VEHICULOS_RESTRINGIDOS = {"moto", "triciclo", "motocicleta"}
_RADIO_PROHIBIDO_M = 20.0
_MAX_TRAMO_EXTREMO_M = 500.0
_MAX_DIST_DESVIO_M = 900.0
_PASO_MUESTREO_M = 300.0

# Rodeo de la Bahia de La Habana cuando la ruta directa de moto/triciclo usa
# el Tunel de la Bahia: Avenida del Puerto -> Anillo del Puerto -> Via Blanca
# -> Via Monumental, sin cruzar el tunel. Se prueba en ambos sentidos porque
# el origen puede estar a cualquiera de los dos lados de la bahia.
_DESVIO_TUNEL: List[Tuple[float, float]] = [
    (23.130, -82.352),  # Avenida del Puerto
    (23.118, -82.359),  # Anillo del Puerto
    (23.108, -82.360),  # Via Blanca / Fabrica
    (23.103, -82.370),  # Via Blanca sur
    (23.102, -82.340),  # Via Blanca (Guanabacoa)
    (23.115, -82.320),  # Via Blanca (Alamar)
    (23.140, -82.320),  # Via Monumental
]


def _norm(texto: Any) -> str:
    return "".join(
        c for c in unicodedata.normalize("NFKD", str(texto or ""))
        if not unicodedata.combining(c)
    ).lower().strip()


def _xy(lat: float, lon: float) -> Tuple[float, float]:
    return ((lon - _LON0) * _KX, (lat - _LAT0) * _KY)


def _ll(x: float, y: float) -> Tuple[float, float]:
    return (_LAT0 + y / _KY, _LON0 + x / _KX)


def _dist_m(a: Tuple[float, float], b: Tuple[float, float]) -> float:
    return math.hypot(a[0] - b[0], a[1] - b[1])


def _seg_dist(px: float, py: float, ax: float, ay: float,
              bx: float, by: float) -> float:
    dx, dy = bx - ax, by - ay
    if dx == 0 and dy == 0:
        return math.hypot(px - ax, py - ay)
    t = ((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy)
    t = max(0.0, min(1.0, t))
    return math.hypot(px - (ax + t * dx), py - (ay + t * dy))


def _proyectar_xy(x: float, y: float, ax: float, ay: float,
                  bx: float, by: float) -> Tuple[float, float]:
    dx, dy = bx - ax, by - ay
    if dx == 0 and dy == 0:
        return ax, ay
    t = ((x - ax) * dx + (y - ay) * dy) / (dx * dx + dy * dy)
    t = max(0.0, min(1.0, t))
    return ax + t * dx, ay + t * dy


@lru_cache(maxsize=1)
def _datos() -> Dict[str, Any]:
    try:
        bruto = json.loads(_DATOS.read_text(encoding="utf-8"))
    except Exception:  # noqa: BLE001 - sin datos no se rompe el ruteo normal
        return {"vias": [], "desvios": {}}
    por_nombre: Dict[str, List[List[Tuple[float, float]]]] = {}
    for via in bruto.get("vias", []):
        nombre = _norm(via.get("nombre"))
        pts = [_xy(float(p[0]), float(p[1]))
               for p in via.get("puntos", []) if len(p) >= 2]
        if not nombre or len(pts) < 2:
            continue
        por_nombre.setdefault(nombre, []).append(pts)
    desvios: Dict[str, List[List[Tuple[float, float]]]] = {}
    for via in bruto.get("desvios", []):
        grupo = str(via.get("grupo") or "").strip().lower()
        pts = [_xy(float(p[0]), float(p[1]))
               for p in via.get("puntos", []) if len(p) >= 2]
        if grupo and len(pts) >= 2:
            desvios.setdefault(grupo, []).append(pts)
    return {"vias": por_nombre, "desvios": desvios}


def es_vehiculo_restringido(vehicle_type: Optional[str]) -> bool:
    return _norm(vehicle_type) in _VEHICULOS_RESTRINGIDOS


def _punto_cerca_de_via(x: float, y: float,
                        polilineas: List[List[Tuple[float, float]]],
                        radio: float) -> bool:
    for pts in polilineas:
        for i in range(len(pts) - 1):
            if _seg_dist(x, y, pts[i][0], pts[i][1],
                         pts[i + 1][0], pts[i + 1][1]) <= radio:
                return True
    return False


def es_paso_tunel(nombre: Any) -> bool:
    """True si el paso pertenece al Tunel de la Bahia o sus accesos."""
    n = _norm(nombre)
    return ("tunel de la bahia" in n or "acceso al tunel" in n
            or n == "acceso a zulueta")


def vias_desvio_tunel() -> List[List[Tuple[float, float]]]:
    """Waypoints del rodeo costero por Avenida del Puerto, en ambos sentidos."""
    return [list(_DESVIO_TUNEL), list(reversed(_DESVIO_TUNEL))]


def _coords_paso(paso: Dict[str, Any]) -> List[Tuple[float, float]]:
    geometria = paso.get("geometry") or {}
    if not isinstance(geometria, dict):
        return []
    coords = geometria.get("coordinates") or []
    salida: List[Tuple[float, float]] = []
    for par in coords:
        if isinstance(par, (list, tuple)) and len(par) >= 2:
            try:
                salida.append((float(par[1]), float(par[0])))
            except (TypeError, ValueError):
                continue
    if not salida:
        loc = (paso.get("maneuver") or {}).get("location") or [None, None]
        if loc[0] is not None and loc[1] is not None:
            salida.append((float(loc[1]), float(loc[0])))
    return salida


def pasos_prohibidos(ruta: Dict[str, Any], origen: Tuple[float, float],
                     destino: Tuple[float, float],
                     vehicle_type: Optional[str]) -> List[Dict[str, Any]]:
    """Pasos de la ruta que recorren una via prohibida para este vehiculo.

    Se permite el tramo final de acceso al origen/destino (hasta 200 m)
    cuando la recogida o el destino caen sobre la via restringida: sin eso
    seria imposible llegar a una direccion de 5ta Avenida.
    """
    if not es_vehiculo_restringido(vehicle_type):
        return []
    datos = _datos()
    por_nombre = datos.get("vias") or {}
    if not por_nombre:
        return []
    malos: List[Dict[str, Any]] = []
    origen_xy = _xy(*origen)
    destino_xy = _xy(*destino)
    for etapa in ruta.get("legs", []):
        for paso in etapa.get("steps", []):
            nombre = _norm(paso.get("name"))
            if nombre not in por_nombre:
                continue
            distancia = float(paso.get("distance") or 0.0)
            pts = _coords_paso(paso)
            loc = (paso.get("maneuver") or {}).get("location") or [None, None]
            coord = ((float(loc[1]), float(loc[0]))
                     if loc[0] is not None and loc[1] is not None else None)
            if distancia <= _MAX_TRAMO_EXTREMO_M and coord:
                cxy = _xy(*coord)
                if (min(_dist_m(cxy, origen_xy), _dist_m(cxy, destino_xy))
                        <= _MAX_TRAMO_EXTREMO_M):
                    continue
            muestras = pts
            if len(muestras) > 5:
                paso_m = max(1, len(muestras) // 4)
                muestras = muestras[::paso_m] + [muestras[-1]]
            if not any(
                _punto_cerca_de_via(*_xy(lat, lon), por_nombre[nombre],
                                    _RADIO_PROHIBIDO_M)
                for lat, lon in muestras
            ):
                continue
            malos.append({
                "nombre": paso.get("name") or nombre,
                "distancia": distancia,
                "puntos": pts,
            })
    return malos


def _muestrear_polilinea(pts: List[Tuple[float, float]],
                         paso_m: Optional[float] = None
                         ) -> List[Tuple[float, float]]:
    if not pts:
        return []
    paso_m = float(paso_m or _PASO_MUESTREO_M)
    pts_xy = [_xy(*p) for p in pts]
    salida = [pts[0]]
    acumulado = 0.0
    siguiente = paso_m
    for i in range(len(pts_xy) - 1):
        a, b = pts_xy[i], pts_xy[i + 1]
        seg = _dist_m(a, b)
        if seg <= 0:
            continue
        while acumulado + seg >= siguiente:
            t = (siguiente - acumulado) / seg
            x = a[0] + t * (b[0] - a[0])
            y = a[1] + t * (b[1] - a[1])
            salida.append(_ll(x, y))
            siguiente += paso_m
        acumulado += seg
    if _dist_m(_xy(*salida[-1]), _xy(*pts[-1])) > 20:
        salida.append(pts[-1])
    return salida


def _punto_mas_cercano(x: float, y: float,
                       polilineas: List[List[Tuple[float, float]]],
                       max_dist: float) -> Optional[Tuple[float, float]]:
    mejor: Optional[Tuple[float, float]] = None
    mejor_d = max_dist
    for pts in polilineas:
        for i in range(len(pts) - 1):
            px, py = _proyectar_xy(x, y, pts[i][0], pts[i][1],
                                   pts[i + 1][0], pts[i + 1][1])
            d = math.hypot(x - px, y - py)
            if d < mejor_d:
                mejor_d = d
                mejor = _ll(px, py)
    return mejor


def vias_desvio(pasos: List[Dict[str, Any]]) -> Dict[str, List[Tuple[float, float]]]:
    """Waypoints sobre 3ra Avenida y 1ra Avenida para rodear la 5ta.

    Devuelve un diccionario por grupo de calle paralela. Cada grupo se prueba
    por separado porque en Miramar son parejas de un solo sentido: 3ra sirve
    en un sentido y 1ra en el contrario.
    """
    datos = _datos()
    grupos = datos.get("desvios") or {}
    salida: Dict[str, List[Tuple[float, float]]] = {}
    for grupo, polilineas in grupos.items():
        vias: List[Tuple[float, float]] = []
        for paso in pasos:
            for lat, lon in _muestrear_polilinea(paso.get("puntos") or []):
                x, y = _xy(lat, lon)
                p = _punto_mas_cercano(x, y, polilineas, _MAX_DIST_DESVIO_M)
                if p is None:
                    continue
                if vias and _dist_m(_xy(*p), _xy(*vias[-1])) < 50:
                    continue
                vias.append(p)
                if len(vias) >= 32:
                    break
            if len(vias) >= 32:
                break
        if vias:
            salida[grupo] = vias
    return salida
