"""`POST /api/routing/match`: proxy a OSRM `/match` con la traza encajada.

Se prueba con `_get_osrm` sustituido: aqui interesa el contrato de la
respuesta (puntos encajados, steps, nodos y `radiuses`), no la red.

    python -m unittest tests.test_routing_match -v
"""
import unittest
from unittest import mock

from fastapi import HTTPException

from routers import routing


# Respuesta minima de OSRM `/match`. `tracepoints` va en la RAIZ del cuerpo,
# al mismo nivel que `matchings`; ese detalle es justo el que se vigila.
RESPUESTA_OSRM = {
    "code": "Ok",
    "tracepoints": [
        {
            "location": [-82.360317, 23.138158],
            "name": "Consulado",
            "waypoint_index": 0,
            "alternatives_count": 0,
            "matchings_index": 0,
        },
        None,
        {
            "location": [-82.360120, 23.139200],
            "name": "Consulado",
            "waypoint_index": 0,
            "alternatives_count": 1,
            "matchings_index": 0,
        },
    ],
    "matchings": [
        {
            "confidence": 0.75,
            "distance": 120.5,
            "duration": 18.0,
            "geometry": {
                "type": "LineString",
                "coordinates": [
                    [-82.360317, 23.138158],
                    [-82.360120, 23.139200],
                ],
            },
            "legs": [
                {
                    "annotation": {"nodes": [11, 12, 13]},
                    "steps": [
                        {
                            "name": "Consulado",
                            "distance": 120.5,
                            "duration": 18.0,
                            "maneuver": {
                                "type": "depart",
                                "modifier": "left",
                                "location": [-82.360317, 23.138158],
                            },
                            "geometry": {
                                "type": "LineString",
                                "coordinates": [
                                    [-82.360317, 23.138158],
                                    [-82.360120, 23.139200],
                                ],
                            },
                            "annotation": {"nodes": [11, 12]},
                        }
                    ],
                }
            ],
        }
    ],
}


def _peticion(accuracies=(3, 200, 10), tiempos=None):
    return routing.MatchRequest(
        fixes=[
            routing.FixGps(
                lat=23.138158 + i * 0.0001,
                lng=-82.360317,
                accuracy=a,
                timestamp=(tiempos[i] if tiempos else None),
            )
            for i, a in enumerate(accuracies)
        ]
    )


def _cuerpo_simple(encajados, total, distancia=100.0):
    """Respuesta de OSRM con `encajados` fixes resueltos y el resto en null."""
    tracepoints = [
        {
            "location": [-82.3601, 23.1390],
            "name": "Consulado",
            "waypoint_index": 0,
            "alternatives_count": 0,
        }
        for _ in range(encajados)
    ]
    tracepoints += [None] * (total - encajados)
    return {
        "code": "Ok",
        "tracepoints": tracepoints,
        "matchings": [
            {
                "confidence": 0.5,
                "distance": distancia,
                "duration": 10.0,
                "geometry": {
                    "type": "LineString",
                    "coordinates": [[-82.3601, 23.1390], [-82.3601, 23.1400]],
                },
                "legs": [],
            }
        ],
    }


class MatchTrazaTest(unittest.IsolatedAsyncioTestCase):
    def _capturar(self, respuesta):
        """Sustituye `_get_osrm` y devuelve la lista donde cae la URL pedida.

        `respuesta` puede ser el cuerpo fijo o una funcion `url -> cuerpo`, para
        simular un primer intento con `timestamps` y otro sin ellos.
        """
        urls = []

        async def falso(url, timeout=routing._TIMEOUT_S):
            urls.append(url)
            return respuesta(url) if callable(respuesta) else respuesta

        parche = mock.patch.object(routing, "_get_osrm", falso)
        parche.start()
        self.addCleanup(parche.stop)
        return urls

    async def test_puntos_salen_de_los_tracepoints_de_la_raiz(self):
        self._capturar(RESPUESTA_OSRM)
        cuerpo = await routing.match_traza(_peticion())

        self.assertTrue(cuerpo["ok"])
        self.assertEqual(cuerpo["origen"], "osrm:match")
        self.assertEqual(cuerpo["confianza"], 0.75)

        puntos = cuerpo["puntos"]
        self.assertEqual(len(puntos), 3, "un punto por fix de la ventana")
        self.assertTrue(puntos[0]["encajado"])
        self.assertAlmostEqual(puntos[0]["lat"], 23.138158, places=6)
        self.assertAlmostEqual(puntos[0]["lng"], -82.360317, places=6)
        self.assertEqual(puntos[0]["nombre"], "Consulado")
        # Un fix sin calle conserva su indice pero no se da por encajado.
        self.assertFalse(puntos[1]["encajado"])
        self.assertNotIn("lat", puntos[1])
        self.assertEqual(puntos[2]["indice"], 2)
        self.assertEqual(puntos[2]["alternativas"], 1)

    async def test_steps_y_nodos(self):
        self._capturar(RESPUESTA_OSRM)
        cuerpo = await routing.match_traza(_peticion())

        self.assertEqual(len(cuerpo["steps"]), 1)
        paso = cuerpo["steps"][0]
        self.assertEqual(paso["nombre"], "Consulado")
        self.assertEqual(paso["tipo_maniobra"], "depart")
        self.assertAlmostEqual(paso["distancia_metros"], 120.5)
        self.assertEqual(paso["nodos"], [11, 12])
        self.assertIn(11, cuerpo["nodos"])
        self.assertIn(13, cuerpo["nodos"])

    async def test_radiuses_se_acotan_a_la_incertidumbre_real(self):
        urls = self._capturar(RESPUESTA_OSRM)
        await routing.match_traza(_peticion(accuracies=(3, 200, 10)))

        url = urls[0]
        # 3 m sube al minimo (8), 200 m baja al tope por defecto (60).
        self.assertIn("radiuses=8.0;60.0;10.0", url)
        self.assertIn("gaps=ignore", url)
        self.assertIn("steps=true", url)
        self.assertIn("annotations=nodes", url)

    async def test_sin_matchings_da_404(self):
        self._capturar({"code": "NoMatch", "matchings": [], "tracepoints": []})
        with self.assertRaises(HTTPException) as ctx:
            await routing.match_traza(_peticion())
        self.assertEqual(ctx.exception.status_code, 404)

    async def test_ventana_demasiado_corta_da_400(self):
        req = routing.MatchRequest(fixes=[routing.FixGps(lat=23.1, lng=-82.3)])
        with self.assertRaises(HTTPException) as ctx:
            await routing.match_traza(req)
        self.assertEqual(ctx.exception.status_code, 400)

    async def test_ventana_demasiado_larga_da_400(self):
        req = routing.MatchRequest(
            fixes=[
                routing.FixGps(lat=23.1 + i * 0.0001, lng=-82.3)
                for i in range(routing._MAX_FIXES_MATCH + 1)
            ]
        )
        with self.assertRaises(HTTPException) as ctx:
            await routing.match_traza(req)
        self.assertEqual(ctx.exception.status_code, 400)

    async def test_timestamps_van_en_segundos_enteros(self):
        urls = self._capturar(_cuerpo_simple(4, 4))
        req = _peticion(
            accuracies=(7, 7, 7, 7),
            tiempos=(1765826000.4, 1765826009.6, 1765826018.2, 1765826027.9),
        )
        await routing.match_traza(req)

        url = urls[0]
        self.assertIn(
            "timestamps=1765826000;1765826010;1765826018;1765826028", url)
        # El servidor publico devuelve 400 con decimales ("...000.000").
        self.assertNotIn("1765826000.000", url)

    async def test_timestamps_repetidos_no_se_mandan(self):
        urls = self._capturar(_cuerpo_simple(3, 3))
        req = _peticion(
            accuracies=(7, 7, 7),
            tiempos=(1765826000.1, 1765826000.4, 1765826009.0),
        )
        await routing.match_traza(req)

        self.assertNotIn("timestamps=", urls[0])

    async def test_reintenta_sin_tiempos_si_se_cae_la_ventana(self):
        def respuesta(url):
            if "timestamps=" in url:
                return _cuerpo_simple(2, 6, distancia=900.0)
            return _cuerpo_simple(6, 6, distancia=120.0)

        urls = self._capturar(respuesta)
        req = _peticion(
            accuracies=(7,) * 6,
            tiempos=tuple(1765826000 + i * 9 for i in range(6)),
        )
        cuerpo = await routing.match_traza(req)

        self.assertEqual(len(urls), 2, "un intento con tiempos y otro sin ellos")
        self.assertIn("timestamps=", urls[0])
        self.assertNotIn("timestamps=", urls[1])
        # Se queda la respuesta que encaja todos los fixes.
        self.assertEqual(len(cuerpo["puntos"]), 6)
        self.assertTrue(all(p["encajado"] for p in cuerpo["puntos"]))
        self.assertAlmostEqual(cuerpo["distancia_m"], 120.0)

    async def test_no_reintenta_si_encajan_todos(self):
        urls = self._capturar(_cuerpo_simple(6, 6))
        req = _peticion(
            accuracies=(7,) * 6,
            tiempos=tuple(1765826000 + i * 9 for i in range(6)),
        )
        await routing.match_traza(req)
        self.assertEqual(len(urls), 1)

    async def test_sin_timestamps_no_hay_reintento(self):
        urls = self._capturar(_cuerpo_simple(2, 6))
        req = _peticion(accuracies=(7,) * 6)
        await routing.match_traza(req)
        self.assertEqual(len(urls), 1)


class SerieTiemposTest(unittest.TestCase):
    def test_redondea_a_segundos(self):
        self.assertEqual(
            routing._serie_tiempos([1.4, 2.6, 4.0]), [1, 3, 4])

    def test_rechaza_segundos_repetidos(self):
        self.assertEqual(routing._serie_tiempos([1.0, 1.2, 3.0]), [])

    def test_rechaza_serie_no_creciente(self):
        self.assertEqual(routing._serie_tiempos([5.0, 3.0]), [])

    def test_rechaza_si_falta_alguno(self):
        self.assertEqual(routing._serie_tiempos([1.0, None, 3.0]), [])
        self.assertEqual(routing._serie_tiempos([]), [])


if __name__ == "__main__":
    unittest.main()
