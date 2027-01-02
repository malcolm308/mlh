"""Decisiones de `GET /app/version`.

El cliente ya no usa OTA (se actualiza por Google Play). El chofer recibe
parche solo desde la version inmediatamente anterior y, durante la transicion
de flota, la app vieja de otro paquete (`com.taxirapid.taxi_driver` 1.0.42)
sigue recibiendo `none` hasta que se suba `force_update_below`.

    python -m unittest tests.test_ota_version -v
"""
import copy
import unittest
from types import SimpleNamespace

from routers import app_updates as ota

MANIFIESTO = {
    "app": "driver",
    "latest": {
        "version": "1.0.53",
        "version_code": 6063,
        "apk": "RapiTaxi_Chofer.apk",
    },
    "releases": [
        {"version": "1.0.53", "version_code": 6063},
        {"version": "1.0.52", "version_code": 6062},
        {"version": "1.0.51", "version_code": 6061},
    ],
    "patches": [
        {
            "version": "1.0.53-p1",
            "target_version_code": 6062,
            "file": "patch_chofer_6062.zip",
            "md5": "aaa",
        },
        {
            "version": "1.0.53-p1",
            "target_version_code": 6061,
            "file": "patch_chofer_6061.zip",
            "md5": "bbb",
        },
    ],
    "force_update_below": 0,
}


def _request():
    return SimpleNamespace(
        headers={
            "host": "rapi.example.com",
            "x-forwarded-proto": "https",
        },
        url=SimpleNamespace(scheme="https", netloc="rapi.example.com"),
    )


class DecisionOtaTest(unittest.TestCase):
    def setUp(self):
        self.manifiesto = copy.deepcopy(MANIFIESTO)
        self.manifiesto_client = {
            "app": "client",
            "latest": {"version": "1.0.48", "version_code": 6052},
            "releases": [
                {"version": "1.0.48", "version_code": 6052},
                {"version": "1.0.47", "version_code": 6051},
            ],
        }
        self._original = ota._leer_manifiesto
        ota._leer_manifiesto = lambda app_key: (
            self.manifiesto_client if app_key == "client" else self.manifiesto)

    def tearDown(self):
        ota._leer_manifiesto = self._original

    def responder(self, version, codigo, abi=None, app="driver"):
        return ota._respuesta_version(
            _request(), app, version, codigo, abi)

    def decidir(self, version, codigo, abi=None, app="driver"):
        return self.responder(version, codigo, abi, app)["tipo_actualizacion"]

    def test_version_limpia_quita_parche_y_build(self):
        self.assertEqual(ota._version_limpia("1.0.53-p1"), "1.0.53")
        self.assertEqual(ota._version_limpia("1.0.53+6063"), "1.0.53")
        self.assertEqual(ota._version_limpia(" 1.0.52 "), "1.0.52")

    def test_cliente_al_dia_devuelve_none(self):
        respuesta = self.responder("1.0.48", 6052, app="client")
        self.assertEqual(respuesta["tipo_actualizacion"], "none")
        self.assertIsNone(respuesta["url"])

    def test_cliente_viejo_recibe_apk(self):
        respuesta = self.responder("1.0.47", 6051, app="client")
        self.assertEqual(respuesta["tipo_actualizacion"], "apk")
        self.assertEqual(respuesta["version_ultima"], "1.0.48")
        self.assertIsNone(respuesta["url_apk"])

    def test_al_dia(self):
        self.assertEqual(self.decidir("1.0.53", 6063), "none")

    def test_version_mas_nueva_no_se_degrada(self):
        self.assertEqual(self.decidir("1.0.54", 6064), "none")

    def test_transicion_flota_vieja_sigue_trabajando(self):
        # 1.0.42 del paquete/firma antiguos: no esta en el historial y el
        # umbral esta en 0, asi que se le deja en `none`.
        self.assertEqual(self.decidir("1.0.42", 6049), "none")
        self.assertEqual(self.decidir("1.0.42", 5049, "armeabi-v7a"), "none")

    def test_cierre_de_transicion_manda_el_apk(self):
        self.manifiesto["force_update_below"] = 6070
        self.assertEqual(self.decidir("1.0.42", 6049), "apk")
        self.assertEqual(self.decidir("1.0.42", 5049), "apk")
        # La version nueva no se ve afectada por el umbral.
        self.assertEqual(self.decidir("1.0.53", 6063), "none")

    def test_base_conocida_vieja_recibe_apk_completo(self):
        # Caso real: telefono con APK base 1.0.53 (vc 6063) y el parche
        # 1.0.54-p1 encima. Si el historial solo guarda 1.0.55 y 1.0.54,
        # la 1.0.53 se trata como desconocida y no le llega nada.
        self.manifiesto = {
            "app": "driver",
            "latest": {"version": "1.0.55", "version_code": 6065,
                       "apk": "RapiTaxi_Chofer.apk"},
            "releases": [
                {"version": "1.0.55", "version_code": 6065},
                {"version": "1.0.54", "version_code": 6064},
                {"version": "1.0.53", "version_code": 6063},
            ],
            "patches": [{
                "version": "1.0.55-p1",
                "target_version_code": 6064,
                "file": "patch_chofer_6064.zip",
                "md5": "ccc",
            }],
            "force_update_below": 0,
        }
        self.assertEqual(self.decidir("1.0.53", 6063), "apk")
        # El parche pudo cambiar la version reportada, pero la base sigue 6063.
        self.assertEqual(self.decidir("1.0.54", 6063), "apk")
        self.assertEqual(self.decidir("1.0.54", 6064), "patch")
        # La flota antigua 1.0.42 (otro paquete/firma) sigue sin actualizacion.
        self.assertEqual(self.decidir("1.0.42", 4047), "none")

    def test_parche_acumulativo_para_base_conocida_vieja(self):
        # Una base 1.0.53/6063 (con parche viejo encima) puede recibir un
        # parche acumulativo aunque su version este 3 puestos atras; sirve
        # para arreglar el aviso de actualizacion sin obligar a APK completo.
        self.manifiesto = {
            "app": "driver",
            "latest": {"version": "1.0.56", "version_code": 6066,
                       "apk": "RapiTaxi_Chofer.apk"},
            "releases": [
                {"version": "1.0.56", "version_code": 6066},
                {"version": "1.0.55", "version_code": 6065},
                {"version": "1.0.54", "version_code": 6064},
                {"version": "1.0.53", "version_code": 6063},
            ],
            "patches": [{
                "version": "1.0.56-p1",
                "target_version_code": 6063,
                "file": "patch_chofer_6063.zip",
                "md5": "ddd",
                "acumulativo": True,
            }],
            "force_update_below": 0,
        }
        self.assertEqual(self.decidir("1.0.53", 6063), "patch")
        self.assertEqual(self.decidir("1.0.54", 6063), "patch")

    def test_parche_solo_desde_la_version_anterior(self):
        respuesta = self.responder("1.0.52", 6062)
        self.assertEqual(respuesta["tipo_actualizacion"], "patch")
        self.assertTrue(respuesta["url"].endswith("patch_chofer_6062.zip"))

    def test_dos_versiones_atras_pide_apk(self):
        # 1.0.51 es la anterior a la anterior: APK completo aunque exista un
        # parche compilado para su versionCode.
        self.assertEqual(self.decidir("1.0.51", 6061), "patch")

    def test_parche_universal_para_32_y_64(self):
        # El parche es universal: mismo archivo para 32 y 64 bits.
        for abi in ("arm64-v8a", "armeabi-v7a"):
            respuesta = self.responder("1.0.51", 6061, abi)
            self.assertEqual(respuesta["tipo_actualizacion"], "patch")
            self.assertTrue(
                respuesta["url"].endswith("/static/patch_chofer_6061.zip"),
                respuesta["url"],
            )

    def test_sin_parche_para_esa_base_pide_apk(self):
        # 1.0.52 esta dentro del historial pero sin parche para su vc.
        self.manifiesto["patches"] = []
        self.assertEqual(self.decidir("1.0.52", 6062), "apk")


if __name__ == "__main__":
    unittest.main()
