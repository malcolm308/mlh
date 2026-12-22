"""La tabla de viajes del panel incluye pasajero y telefono, tambien cancelados."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

from bson import ObjectId

from routers import admin_panel

WEB_ADMIN = Path(__file__).resolve().parents[1] / "web_admin"
if str(WEB_ADMIN) not in sys.path:
    sys.path.insert(0, str(WEB_ADMIN))


class _FakeClientes:
    def __init__(self, docs):
        self.docs = {str(d["_id"]): d for d in docs}

    def find_one(self, query, projection=None):
        return self.docs.get(str(query.get("_id")))


class TestViajesConCliente(unittest.TestCase):
    def setUp(self):
        self.orig = admin_panel.cliente_coleccion
        self.cliente = ObjectId()
        self.otro = ObjectId()
        admin_panel.cliente_coleccion = _FakeClientes([
            {"_id": self.cliente, "Nombre": "Ana", "Apellidos": "Pérez",
             "numero_de_telefono": "59295207"},
            {"_id": self.otro, "nombre": "Luis", "apellidos": "Gómez",
             "phone": "+5359295208"},
        ])

    def tearDown(self):
        admin_panel.cliente_coleccion = self.orig

    def test_nombre_y_telefono_en_completados_y_cancelados(self):
        rows = [
            {"trip_id": "T1", "client_id": str(self.cliente),
             "status": "completed"},
            {"trip_id": "T2", "client_id": str(self.cliente),
             "status": "cancelled"},
            {"trip_id": "T3", "client_id": str(self.otro),
             "status": "expired"},
            {"trip_id": "T4", "client_id": None, "status": "cancelled"},
            {"trip_id": "T5", "client_id": "no-es-id", "status": "cancelled"},
        ]
        admin_panel._agregar_cliente_a_viajes(rows)

        self.assertEqual(rows[0]["client_name"], "Ana Pérez")
        self.assertEqual(rows[0]["client_phone"], "+53 59295207")
        # Aunque el viaje se cancele, el pasajero sigue en la fila.
        self.assertEqual(rows[1]["client_name"], "Ana Pérez")
        self.assertEqual(rows[1]["client_phone"], "+53 59295207")
        self.assertEqual(rows[2]["client_name"], "Luis Gómez")
        self.assertEqual(rows[2]["client_phone"], "+53 59295208")
        self.assertIsNone(rows[3]["client_name"])
        self.assertIsNone(rows[4]["client_name"])

    def test_la_tabla_del_panel_pinta_cliente_y_telefono(self):
        from tabs.viajes import _fila_detalle

        fila = _fila_detalle({
            "status": "cancelled",
            "client_name": "Ana Pérez",
            "client_phone": "+53 59295207",
            "request_address": "Calle A",
            "dropoff_address": "Calle B",
        })
        self.assertEqual(fila["Cliente"], "Ana Pérez")
        self.assertEqual(fila["Teléfono"], "+53 59295207")

        vacia = _fila_detalle({"status": "cancelled"})
        self.assertEqual(vacia["Cliente"], "—")
        self.assertEqual(vacia["Teléfono"], "—")


if __name__ == "__main__":
    unittest.main()
