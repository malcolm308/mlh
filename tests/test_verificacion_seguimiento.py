"""Pruebas de verificacion de cliente (Telegram) y seguimiento publico del viaje."""
from __future__ import annotations

import asyncio
import unittest
from types import SimpleNamespace

from bson import ObjectId

from services import verificacion_cliente as verif
from routers import seguimiento


class _Cursor:
    def __init__(self, docs):
        self._docs = list(docs)

    def sort(self, campo, orden=-1):
        self._docs.sort(key=lambda d: d.get(campo), reverse=orden < 0)
        return self

    def limit(self, n):
        self._docs = self._docs[:n]
        return self

    def __iter__(self):
        return iter(self._docs)


class _FakeCol:
    def __init__(self):
        self.docs = {}

    @staticmethod
    def _match(doc, filtro):
        for k, v in filtro.items():
            if isinstance(v, dict):
                if "$gt" in v and not (doc.get(k) is not None
                                       and doc.get(k) > v["$gt"]):
                    return False
                if "$ne" in v and doc.get(k) == v["$ne"]:
                    return False
            elif doc.get(k) != v:
                return False
        return True

    def create_index(self, *a, **k):
        return "ok"

    def insert_one(self, doc):
        self.docs[doc["_id"]] = dict(doc)
        return SimpleNamespace(inserted_id=doc["_id"])

    def find_one(self, filtro):
        for d in self.docs.values():
            if self._match(d, filtro):
                return d
        return None

    def find(self, filtro):
        return _Cursor([d for d in self.docs.values()
                        if self._match(d, filtro)])

    def update_one(self, filtro, update):
        doc = self.find_one(filtro)
        if not doc:
            return SimpleNamespace(matched_count=0, modified_count=0)
        doc.update(update.get("$set") or {})
        return SimpleNamespace(matched_count=1, modified_count=1)

    def update_many(self, filtro, update):
        n = 0
        for d in self.docs.values():
            if self._match(d, filtro):
                d.update(update.get("$set") or {})
                n += 1
        return SimpleNamespace(matched_count=n, modified_count=n)

    def delete_many(self, filtro):
        borrados = [k for k, d in self.docs.items()
                    if self._match(d, filtro)]
        for k in borrados:
            del self.docs[k]
        return SimpleNamespace(deleted_count=len(borrados))


class _FakeUsers(_FakeCol):
    pass


class TestVerificacionCliente(unittest.TestCase):
    def setUp(self):
        self.usuarios = _FakeUsers()
        self.sesiones = _FakeCol()
        self._orig_col = verif._coleccion
        self._orig_users = verif._users
        verif._coleccion = lambda: self.sesiones
        verif._users = lambda: self.usuarios
        self.oid = ObjectId()
        self.usuarios.insert_one({
            "_id": self.oid, "Nombre": "Ana", "Apellidos": "Pérez",
            "numero_de_telefono": "59295207", "telefono_verificado": False,
        })
        self.client_id = str(self.oid)

    def tearDown(self):
        verif._coleccion = self._orig_col
        verif._users = self._orig_users

    def test_flujo_completo_codigo_verifica_la_cuenta(self):
        datos = verif.crear_sesion(self.client_id)
        sesion = datos["sesion"]
        self.assertTrue(verif.sesion_por_token(sesion))
        # El bot recibe /start verif_ y luego el contacto compartido.
        verif.registrar_chat(sesion, 555)
        generado = verif.generar_codigo_para_chat(555, "+53 5929 5207")
        self.assertTrue(generado["ok"])
        codigo = generado["codigo"]
        self.assertEqual(len(codigo), 6)
        self.assertTrue(verif.estado(self.client_id)["codigo_enviado"])
        # Codigo incorrecto no verifica y descuenta intentos.
        malo = verif.confirmar_codigo(self.client_id, "000000")
        self.assertFalse(malo["ok"])
        self.assertEqual(malo["motivo"], "incorrecto")
        # Codigo correcto.
        ok = verif.confirmar_codigo(self.client_id, codigo)
        self.assertTrue(ok["ok"])
        self.assertTrue(verif.telefono_verificado(self.client_id))
        self.assertFalse(verif.sesion_por_token(sesion))

    def test_contacto_con_otro_telefono_no_genera_codigo(self):
        datos = verif.crear_sesion(self.client_id)
        verif.registrar_chat(datos["sesion"], 556)
        res = verif.generar_codigo_para_chat(556, "+53 55555555")
        self.assertFalse(res["ok"])
        self.assertEqual(res["motivo"], "telefono_no_coincide")

    def test_codigo_vencido_y_formato(self):
        datos = verif.crear_sesion(self.client_id)
        verif.registrar_chat(datos["sesion"], 557)
        verif.generar_codigo_para_chat(557, "59295207")
        from datetime import datetime, timedelta
        self.sesiones.docs[datos["sesion"]]["codigo_expira_at"] = (
            datetime.utcnow() - timedelta(seconds=1))
        r = verif.confirmar_codigo(self.client_id, "123456")
        self.assertFalse(r["ok"])
        self.assertEqual(r["motivo"], "expirado")
        self.assertEqual(verif.confirmar_codigo(self.client_id, "12")["motivo"],
                         "formato")


class TestSeguimientoViaje(unittest.TestCase):
    def setUp(self):
        self.col = _FakeCol()
        self._orig_col = seguimiento._coleccion
        self._orig_get = seguimiento.get_trip
        self._orig_api = seguimiento.api_get_trip
        self._orig_ruta = seguimiento._ruta_guardada
        seguimiento._coleccion = lambda: self.col
        self.trip_id = "T1"
        self.client_id = str(ObjectId())
        self.trip = {
            "trip_id": self.trip_id, "client_id": self.client_id,
            "driver_id": None, "status": "in_progress",
            "pickup_location": "POINT(-82.36 23.14)",
            "dropoff_location": "POINT(-82.35 23.15)",
        }
        self.enriched = dict(
            self.trip, status="in_progress",
            driver_vehicle_model="Lada 2105", driver_vehicle_plate="P060213",
            driver_lat=23.141, driver_lng=-82.359, driver_bearing=90.0,
            driver_speed=30.0,
        )
        seguimiento.get_trip = lambda tid: self.trip if tid == self.trip_id else None

        async def _enriched(tid):
            return self.enriched
        seguimiento.api_get_trip = _enriched

        async def _ruta(tid):
            return [[23.14, -82.36], [23.15, -82.35]]
        seguimiento._ruta_guardada = _ruta

    def tearDown(self):
        seguimiento._coleccion = self._orig_col
        seguimiento.get_trip = self._orig_get
        seguimiento.api_get_trip = self._orig_api
        seguimiento._ruta_guardada = self._orig_ruta

    def test_crear_publico_revocar_y_datos_minimos(self):
        class _Req:
            headers = {}
            url = SimpleNamespace(scheme="https", netloc="api.test")
        creado = asyncio.run(seguimiento.crear_seguimiento(
            self.trip_id, _Req(), admin={"id": self.client_id}))
        token = creado["token"]
        self.assertIn("/seguir/", creado["url"])
        datos = asyncio.run(seguimiento.datos_seguimiento(token))
        self.assertEqual(datos["estado"], "in_progress")
        self.assertEqual(datos["vehiculo"]["matricula"], "P060213")
        self.assertEqual(datos["chofer"]["lat"], 23.141)
        self.assertNotIn("telefono", str(datos).lower())
        self.assertNotIn("client_name", datos)
        self.assertEqual(datos["origen"], {"lng": -82.36, "lat": 23.14})
        # Posicion del cliente como respaldo opcional.
        asyncio.run(seguimiento.posicion_cliente_seguimiento(
            self.trip_id, seguimiento.PosicionClienteIn(lat=23.145, lng=-82.355),
            admin={"id": self.client_id}))
        datos2 = asyncio.run(seguimiento.datos_seguimiento(token))
        self.assertEqual(datos2["cliente"]["lat"], 23.145)
        # Revocar deja el enlace inutil.
        asyncio.run(seguimiento.revocar_seguimiento(
            self.trip_id, admin={"id": self.client_id}))
        with self.assertRaises(Exception) as ctx:
            asyncio.run(seguimiento.datos_seguimiento(token))
        self.assertEqual(getattr(ctx.exception, "status_code", None), 404)

    def test_no_permite_compartir_viaje_de_otro_cliente(self):
        with self.assertRaises(Exception) as ctx:
            asyncio.run(seguimiento.crear_seguimiento(
                self.trip_id, SimpleNamespace(headers={}, url=SimpleNamespace(
                    scheme="https", netloc="x")),
                admin={"id": str(ObjectId())}))
        self.assertEqual(getattr(ctx.exception, "status_code", None), 403)


if __name__ == "__main__":
    unittest.main()
