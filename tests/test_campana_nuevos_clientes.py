"""Campana masiva: cubre a los clientes que se registran despues del lanzamiento.

Antes `POST /admin/promos/lanzar` solo hacia `update_many` sobre los clientes
existentes. Quien se registraba despues no recibia saldo promocional ni el
bono del chofer, y por tanto tampoco se le pagaba el bono al chofer cuando
pagaba el viaje con saldo promocional.
"""
from __future__ import annotations

import asyncio
import types
import unittest
from datetime import datetime, timedelta, timezone
from unittest import mock

from bson import ObjectId

from db.Cliente.models import CLIENTE
from routers import campana_promocional as campana
from routers import CRUD_MONGODB as crud


def _ahora():
    return datetime.now(timezone.utc).replace(tzinfo=None)


class _FakeClientes:
    def __init__(self, docs=()):
        self.docs = list(docs)
        self.updates = []

    def find_one(self, query, *_args, **_kwargs):
        if not query:
            return self.docs[0] if self.docs else None
        if "email" in query:
            return next((d for d in self.docs
                         if d.get("email") == query["email"]), None)
        if "_id" in query:
            return next((d for d in self.docs
                         if str(d.get("_id")) == str(query["_id"])), None)
        return None

    def find(self, *_args, **_kwargs):
        return _FakeCursor([])

    def insert_one(self, doc):
        doc["_id"] = ObjectId()
        self.docs.append(doc)
        return types.SimpleNamespace(inserted_id=doc["_id"])

    def update_one(self, query, update):
        self.updates.append((query, update))
        doc = self.find_one(query)
        if doc is None:
            return types.SimpleNamespace(matched_count=0, modified_count=0)
        doc.update(update.get("$set", {}))
        return types.SimpleNamespace(matched_count=1, modified_count=1)


class _FakeCursor:
    def __init__(self, docs):
        self._docs = list(docs)

    def limit(self, *_args, **_kwargs):
        return self

    def __iter__(self):
        return iter(self._docs)


class _FakeCampanas:
    def __init__(self, doc):
        self.doc = doc

    def find_one(self, query):
        if query.get("_id") == campana.CAMPANA_ID:
            return dict(self.doc) if self.doc else None
        return None


class TestCampanaNuevosClientes(unittest.TestCase):
    def setUp(self):
        self.ahora = _ahora()
        self.expira = self.ahora + timedelta(hours=24)
        self.campana_doc = {
            "_id": campana.CAMPANA_ID,
            "monto_cliente": 100.0,
            "monto_bono_chofer": 50.0,
            "titulo_promo": "Promo de prueba",
            "fecha_expiracion": self.expira,
        }
        self.clientes = _FakeClientes()
        self.campanas = _FakeCampanas(self.campana_doc)
        self.orig_campana_clientes = campana._clientes
        self.orig_campana_campanas = campana._campanas
        self.orig_crud_clientes = crud.cliente_coleccion
        campana._clientes = self.clientes
        campana._campanas = self.campanas
        crud.cliente_coleccion = self.clientes

    def tearDown(self):
        campana._clientes = self.orig_campana_clientes
        campana._campanas = self.orig_campana_campanas
        crud.cliente_coleccion = self.orig_crud_clientes

    def test_cliente_nuevo_recibe_campos_de_la_campana_al_registrarse(self):
        datos = CLIENTE(
            Nombre="Ana", Apellidos="Perez", email="ana@example.com",
            numero_de_telefono="59295207", password="clave123")
        with mock.patch.object(campana, "_ahora_utc", return_value=self.ahora):
            creado = asyncio.run(crud.create_cliente(datos))

        guardado = self.clientes.docs[0]
        self.assertEqual(guardado["saldo_promocional"], 100.0)
        self.assertEqual(guardado["monto_bono_chofer_campana"], 50.0)
        self.assertEqual(guardado["titulo_promo"], "Promo de prueba")
        self.assertEqual(
            guardado["fecha_expiracion_promocional"],
            self.expira.isoformat() + "Z")
        # La respuesta del alta tambien expone ya la campana.
        self.assertEqual(creado["saldo_promocional"], 100.0)
        self.assertEqual(
            creado["fecha_expiracion_promocional"],
            self.expira.isoformat() + "Z")
        self.assertIsInstance(creado["fecha_expiracion_promocional"], str)
        self.assertTrue(creado["telefono_verificado"])

    def test_cliente_que_ya_gasto_la_campana_no_se_rellena(self):
        doc = {
            "_id": ObjectId(),
            "saldo_promocional": 0.0,
            "fecha_expiracion_promocional": self.expira,
            "monto_bono_chofer_campana": 50.0,
            "titulo_promo": "Promo de prueba",
        }
        with mock.patch.object(campana, "_ahora_utc", return_value=self.ahora):
            campana.aplicar_campana_a_cliente(doc)
        self.assertEqual(doc["saldo_promocional"], 0.0)
        self.assertEqual(self.clientes.updates, [])

    def test_campana_vencida_no_cubre_nuevos_registros(self):
        self.campanas.doc["fecha_expiracion"] = self.ahora - timedelta(minutes=1)
        doc = {"_id": ObjectId()}
        with mock.patch.object(campana, "_ahora_utc", return_value=self.ahora):
            campana.aplicar_campana_a_cliente(doc)
        self.assertNotIn("saldo_promocional", doc)
        self.assertEqual(self.clientes.updates, [])

    def test_bono_chofer_pagado_con_saldo_promocional_en_cualquier_metodo(self):
        from routers import Solicitud_de_viajes_v4 as sv

        doc = {"_id": ObjectId(), "Fondo": 0.0}
        with mock.patch.object(campana, "_ahora_utc", return_value=self.ahora):
            campana.aplicar_campana_a_cliente(doc)

        for metodo in ("Efectivo", "Transferencia", "Billetera"):
            cliente = dict(doc)
            if metodo == "Billetera":
                cliente["Fondo"] = 100.0
            mixto = sv.calcular_pago_mixto(150.0, cliente, metodo)
            self.assertEqual(mixto["saldo_promocional_usado"], 100.0,
                             metodo)
            self.assertEqual(mixto["bono_chofer_campana"], 50.0, metodo)
            esperado = 200.0 if metodo == "Billetera" else 150.0
            self.assertEqual(
                mixto["monto_billetera_chofer"], esperado, metodo)


if __name__ == "__main__":
    unittest.main()
