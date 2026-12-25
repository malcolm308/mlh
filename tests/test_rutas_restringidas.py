"""Rutas de moto/triciclo: evitar 5ta Avenida y el Tunel de la Bahia.

OSRM publico usa el perfil de coche y no respeta `motorcycle=no`. El proxy del
backend detecta el paso por esas vias y fuerza un rodeo por 1ra/3ra Avenida.
"""
from __future__ import annotations

import asyncio
import json
import unittest
from pathlib import Path
from unittest import mock

from fastapi import HTTPException

from routers import routing
from routers import vias_restringidas as vr


def _ruta(steps, distance=3000.0):
    return {
        "distance": distance,
        "duration": distance / 8.0,
        "geometry": {"type": "LineString", "coordinates": []},
        "legs": [{
            "annotation": {"nodes": [1, 2, 3]},
            "steps": steps,
        }],
    }


def _paso(nombre, coords_lonlat, distancia=1000.0, tipo="turn",
          modifier="straight"):
    return {
        "name": nombre,
        "distance": distancia,
        "duration": distancia / 8.0,
        "geometry": {"type": "LineString", "coordinates": coords_lonlat},
        "maneuver": {"type": tipo, "modifier": modifier,
                     "location": coords_lonlat[0]},
    }


def _datos_via(nombre):
    datos = json.loads(
        (Path(vr.__file__).with_name("vias_restringidas_moto.json"))
        .read_text(encoding="utf-8")
    )
    via = next(v for v in datos["vias"] if v["nombre"] == nombre)
    return [[p[1], p[0]] for p in via["puntos"]]


def _datos_5ta():
    return _datos_via("5ta Avenida")


class TestViasRestringidas(unittest.TestCase):
    def test_contiene_5ta_y_tunel(self):
        datos = vr._datos()
        nombres = set((datos.get("vias") or {}).keys())
        self.assertIn("5ta avenida", nombres)
        self.assertIn("tunel de la bahia de la habana", nombres)
        self.assertTrue(datos.get("desvios", {}).get("1ra"))
        self.assertTrue(datos.get("desvios", {}).get("3ra"))

    def test_coche_no_toca_la_ruta(self):
        coords = _datos_5ta()
        ruta = _ruta([_paso("5ta Avenida", coords, 1500.0)])
        malos = vr.pasos_prohibidos(
            ruta, (23.1290, -82.4130), (23.1130, -82.4320), "basico")
        self.assertEqual(malos, [])
        self.assertFalse(vr.es_vehiculo_restringido("confort"))

    def test_moto_detecta_5ta_avenida(self):
        coords = _datos_5ta()
        ruta = _ruta([_paso("5ta Avenida", coords, 1500.0)])
        malos = vr.pasos_prohibidos(
            ruta, (23.1290, -82.4130), (23.1130, -82.4320), "moto")
        self.assertEqual(len(malos), 1)
        self.assertEqual(malos[0]["nombre"], "5ta Avenida")
        self.assertTrue(vr.es_vehiculo_restringido("triciclo"))

    def test_moto_pide_rodeo_cuando_la_ruta_usa_5ta(self):
        coords = _datos_5ta()
        ruta_mala = _ruta(
            [_paso("5ta Avenida", coords, 1500.0)], distance=2000.0)
        ruta_buena = _ruta(
            [_paso("1ra Avenida", [[-82.42, 23.12], [-82.421, 23.121]], 1500.0)],
            distance=4000.0)
        urls = []

        async def falso_osrm(url, timeout=10.0):
            urls.append(url)
            if len(urls) == 1:
                return {"routes": [ruta_mala]}
            return {"routes": [ruta_buena]}

        with mock.patch.object(routing, "_get_osrm", side_effect=falso_osrm), \
             mock.patch.object(vr, "vias_desvio",
                               return_value={"1ra": [(23.122, -82.424)]}):
            resultado = asyncio.run(routing._ruta_para_vehiculo(
                routing.Punto(lat=23.1290, lng=-82.4130),
                routing.Punto(lat=23.1130, lng=-82.4320),
                "driving", "moto"))

        self.assertIs(resultado, ruta_buena)
        self.assertEqual(len(urls), 2)
        # La segunda peticion lleva un waypoint intermedio (mas de 2 puntos).
        self.assertGreater(urls[1].count(";"), 1)

    def test_tunel_rodea_bahia_por_avenida_del_puerto(self):
        ruta_mala = _ruta([
            _paso("Túnel de la Bahía de La Habana",
                  _datos_via("Túnel de la Bahía de La Habana"), 750.0),
        ], distance=2600.0)
        ruta_buena = _ruta([
            _paso("Avenida del Puerto (Desamparados)",
                  [[-82.352, 23.130], [-82.353, 23.126]], 2000.0),
        ], distance=30000.0)
        urls = []

        async def falso_osrm(url, timeout=10.0):
            urls.append(url)
            if len(urls) == 1:
                return {"routes": [ruta_mala]}
            return {"routes": [ruta_buena]}

        with mock.patch.object(routing, "_get_osrm", side_effect=falso_osrm):
            resultado = asyncio.run(routing._ruta_para_vehiculo(
                routing.Punto(lat=23.1375, lng=-82.3555),
                routing.Punto(lat=23.1525, lng=-82.3500),
                "driving", "moto"))

        self.assertIs(resultado, ruta_buena)
        self.assertEqual(len(urls), 2)
        self.assertGreater(urls[1].count(";"), 1)
        self.assertTrue(vr.es_paso_tunel("Acceso al Túnel"))
        self.assertTrue(vr.es_paso_tunel("Túnel de la Bahía de La Habana"))

    def test_prefiere_3ra_avenida_para_evitar_5ta(self):
        coords = _datos_5ta()
        ruta_mala = _ruta(
            [_paso("5ta Avenida", coords, 1500.0)], distance=2000.0)
        ruta_3ra = _ruta(
            [_paso("3ra Avenida", [[-82.42, 23.12], [-82.421, 23.121]], 1500.0)],
            distance=4000.0)
        urls = []

        async def falso_osrm(url, timeout=10.0):
            urls.append(url)
            if len(urls) == 1:
                return {"routes": [ruta_mala]}
            return {"routes": [ruta_3ra]}

        with mock.patch.object(routing, "_get_osrm", side_effect=falso_osrm), \
             mock.patch.object(vr, "vias_desvio", return_value={
                 "3ra": [(23.122, -82.424)],
                 "1ra": [(23.121, -82.425)],
             }):
            resultado = asyncio.run(routing._ruta_para_vehiculo(
                routing.Punto(lat=23.1290, lng=-82.4130),
                routing.Punto(lat=23.1130, lng=-82.4320),
                "driving", "moto"))

        self.assertIs(resultado, ruta_3ra)
        self.assertEqual(len(urls), 2)
        self.assertIn("-82.424,23.122", urls[1])

    def test_moto_sin_alternativa_devuelve_404(self):
        coords = _datos_5ta()
        ruta_mala = _ruta([_paso("5ta Avenida", coords, 1500.0)])

        async def siempre_mala(url, timeout=10.0):
            return {"routes": [ruta_mala]}

        req = routing.RecalcularRequest(
            origin=routing.Punto(lat=23.1290, lng=-82.4130),
            destination=routing.Punto(lat=23.1130, lng=-82.4320),
            vehicle_type="moto",
        )
        with mock.patch.object(routing, "_get_osrm", side_effect=siempre_mala), \
             mock.patch.object(vr, "vias_desvio", return_value={}):
            with self.assertRaises(HTTPException) as ctx:
                asyncio.run(routing.recalcular(req))
        self.assertEqual(ctx.exception.status_code, 404)

    def test_pasos_intermedios_no_muestran_llegada_falsa(self):
        ruta = {
            "legs": [
                {
                    "annotation": {"nodes": [1, 2]},
                    "steps": [
                        _paso("Calle 0", [[-82.41, 23.12], [-82.411, 23.121]],
                              100.0, "depart"),
                        _paso("3ra A", [[-82.411, 23.121], [-82.412, 23.122]],
                              300.0, "turn"),
                        _paso("3ra A", [[-82.412, 23.122]], 0.0, "arrive"),
                    ],
                },
                {
                    "annotation": {"nodes": [2, 3]},
                    "steps": [
                        _paso("3ra A", [[-82.412, 23.122]], 0.0, "depart"),
                        _paso("Calle 10", [[-82.412, 23.122], [-82.413, 23.123]],
                              400.0, "turn"),
                        _paso("Calle 10", [[-82.413, 23.123]], 0.0, "arrive"),
                    ],
                },
            ]
        }
        pasos, _nodos = routing._steps_y_nodos(ruta)
        tipos = [p["tipo_maniobra"] for p in pasos]
        self.assertEqual(tipos, ["depart", "turn", "turn", "arrive"])


if __name__ == "__main__":
    unittest.main()
