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


def _peticion(accuracies=(3, 200, 10)):
    return routing.MatchRequest(
        fixes=[
            routing.FixGps(lat=23.138158, lng=-82.360317, accuracy=a)
            for a in accuracies
        ]
    )


class MatchTrazaTest(unittest.IsolatedAsyncioTestCase):
    def _capturar(self, respuesta):
        """Sustituye `_get_osrm` y devuelve la lista donde cae la URL pedida."""
        urls = []

        async def falso(url, timeout=routing._TIMEOUT_S):
            urls.append(url)
            return respuesta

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


if __name__ == "__main__":
    unittest.main()
