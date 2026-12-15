"""Pruebas de la recarga grupal de la billetera (choferes y clientes).

No se toca Mongo ni PostgreSQL: se sustituyen las colecciones y el libro de
movimientos por dobles en memoria. Lo que se comprueba es el contrato del
endpoint que consume el panel:

* aplica el monto a cada id de la seleccion;
* descarta ids repetidos o vacios;
* un id que no existe queda en `fallidos` sin tumbar a los demas;
* el metodo invalido se rechaza antes de tocar ninguna cuenta.
"""
from __future__ import annotations

import asyncio
import re
import types
import unittest
from contextlib import contextmanager

from bson import ObjectId
from fastapi import HTTPException

import routers.billetera as billetera


class _FakeCollection:
    def __init__(self):
        self.docs = {}

    def add(self, doc):
        self.docs[str(doc["_id"])] = doc
        return doc

    def find_one(self, query):
        return self.docs.get(str(query.get("_id")))

    def update_one(self, query, update):
        doc = self.docs.get(str(query["_id"]))
        if doc is None:
            return types.SimpleNamespace(matched_count=0, modified_count=0)
        doc["Fondo"] = float(doc.get("Fondo") or 0) + float(
            update["$inc"]["Fondo"])
        return types.SimpleNamespace(matched_count=1, modified_count=1)


class _FakeConn:
    def __init__(self):
        self.commits = 0
        self.rollbacks = 0

    def commit(self):
        self.commits += 1

    def rollback(self):
        self.rollbacks += 1


class _FakeCursor:
    """Cursor minimo: `sort(...).limit(...)` y luego iteracion."""

    def __init__(self, docs):
        self._docs = list(docs)

    def sort(self, clave, *_args, **_kwargs):
        campos = ([c for c, _ in clave] if isinstance(clave, (list, tuple))
                  else [clave])
        self._docs.sort(key=lambda d: tuple(str(d.get(c) or "")
                                           for c in campos))
        return self

    def limit(self, n):
        self._docs = self._docs[:n]
        return self

    def __iter__(self):
        return iter(self._docs)


class _FakeListCollection:
    """Coleccion con `find`, para probar los listados del buscador.

    Aplica el `$or` con `$regex` como Mongo, para que la prueba del texto
    escapado (por ejemplo "[" o "(") sea real y no un adorno.
    """

    def __init__(self, docs=()):
        self.docs = list(docs)

    def find(self, query, projection=None):
        docs = self.docs
        condiciones = (query or {}).get("$or")
        if condiciones:
            def coincide(doc):
                for cond in condiciones:
                    for campo, regla in cond.items():
                        patron = regla.get("$regex")
                        if patron is not None and re.search(
                                patron, str(doc.get(campo) or ""),
                                re.IGNORECASE):
                            return True
                return False
            docs = [d for d in docs if coincide(d)]
        return _FakeCursor(docs)


class TestListadoBilletera(unittest.TestCase):
    """El panel necesita la lista completa para «aplicar a todos»."""

    def setUp(self):
        self.originales = (
            billetera.chofer_coleccion, billetera.cliente_coleccion)

    def tearDown(self):
        (billetera.chofer_coleccion,
         billetera.cliente_coleccion) = self.originales

    def test_listado_choferes_devuelve_mas_de_50(self):
        coleccion = _FakeListCollection()
        for i in range(70):
            coleccion.docs.append({
                "_id": ObjectId(),
                "Nombre": "Chofer %02d" % i,
                "Apellidos": "Pérez",
                "email": "chofer%d@correo.com" % i,
                "Fondo": i,
            })
        billetera.chofer_coleccion = coleccion

        filas = asyncio.run(
            billetera.listar_choferes(admin={"id": "admin"}))

        self.assertEqual(len(filas), 70)
        self.assertEqual(filas[0]["nombre"], "Chofer 00 Pérez")
        self.assertEqual(filas[-1]["nombre"], "Chofer 69 Pérez")
        self.assertEqual(filas[0]["saldo"], 0)

    def test_listado_choferes_no_rompe_con_regex_invalido(self):
        coleccion = _FakeListCollection([
            {"_id": ObjectId(), "Nombre": "Ana", "Apellidos": "Díaz",
             "email": "ana@correo.com", "Fondo": 10},
        ])
        billetera.chofer_coleccion = coleccion

        # Sin `re.escape`, el "[" haria que Mongo rechazara la consulta.
        filas = asyncio.run(
            billetera.listar_choferes(q="[", admin={"id": "admin"}))

        self.assertEqual(filas, [])

    def test_listado_clientes_devuelve_mas_de_50(self):
        coleccion = _FakeListCollection()
        for i in range(70):
            coleccion.docs.append({
                "_id": ObjectId(),
                "Nombre": "Cliente %02d" % i,
                "Apellidos": "Gómez",
                "numero_de_telefono": "5%07d" % i,
                "Fondo": 5,
            })
        billetera.cliente_coleccion = coleccion

        filas = asyncio.run(
            billetera.listar_clientes(admin={"id": "admin"}))

        self.assertEqual(len(filas), 70)
        self.assertEqual(filas[0]["nombre"], "Cliente 00 Gómez")
        self.assertEqual(filas[0]["saldo"], 5)


class TestRecargaGrupal(unittest.TestCase):

    def setUp(self):
        self.choferes = _FakeCollection()
        self.clientes = _FakeCollection()
        self.conn = _FakeConn()
        self.movimientos = []

        self.originales = (
            billetera.chofer_coleccion, billetera.cliente_coleccion,
            billetera._registrar_movimiento, billetera._espejo_wallet,
            billetera.get_connection,
        )
        billetera.chofer_coleccion = self.choferes
        billetera.cliente_coleccion = self.clientes

        def registrar(conn, driver_id, admin, tipo, monto, anterior, nuevo,
                      metodo, referencia, nota, user_type="driver"):
            self.movimientos.append((driver_id, user_type, monto, metodo))
            return len(self.movimientos)

        billetera._registrar_movimiento = registrar
        billetera._espejo_wallet = lambda *a, **k: None

        @contextmanager
        def conexion():
            yield self.conn

        billetera.get_connection = conexion

        self.admin = {"id": "admin-id", "email": "admin@correo.com"}
        self.chofer_a = ObjectId()
        self.chofer_b = ObjectId()
        self.chofer_c = ObjectId()
        self.cliente_a = ObjectId()
        self.cliente_b = ObjectId()

        for oid, nombre in ((self.chofer_a, "Ana"),
                            (self.chofer_b, "Beto")):
            self.choferes.add({
                "_id": oid, "Nombre": nombre, "Apellidos": "Pérez",
                "email": "%s@correo.com" % nombre.lower(), "Fondo": 100,
            })
        for oid, nombre in ((self.cliente_a, "Carla"),
                            (self.cliente_b, "Dan")):
            self.clientes.add({
                "_id": oid, "Nombre": nombre, "Apellidos": "Gómez",
                "numero_de_telefono": "5%07d" % len(str(oid)),
                "Fondo": 50,
            })

    def tearDown(self):
        (billetera.chofer_coleccion, billetera.cliente_coleccion,
         billetera._registrar_movimiento, billetera._espejo_wallet,
         billetera.get_connection) = self.originales

    def test_recarga_grupal_choferes_aplica_y_deduplica(self):
        body = billetera.RecargaGrupalIn(
            driver_ids=[str(self.chofer_a), str(self.chofer_b),
                        str(self.chofer_a), "  "],
            monto=250, metodo="efectivo", nota="Promo",
        )
        resultado = asyncio.run(
            billetera.recargar_grupal(body, admin=self.admin))

        self.assertTrue(resultado["ok"])
        self.assertEqual(resultado["total"], 2)
        self.assertEqual(len(resultado["aplicados"]), 2)
        self.assertEqual(resultado["fallidos"], [])
        self.assertEqual(resultado["monto_total"], 500)
        self.assertEqual(self.choferes.docs[str(self.chofer_a)]["Fondo"], 350)
        self.assertEqual(self.choferes.docs[str(self.chofer_b)]["Fondo"], 350)
        self.assertEqual(self.conn.commits, 2)
        self.assertEqual(len(self.movimientos), 2)

    def test_recarga_grupal_choferes_separa_los_que_fallan(self):
        body = billetera.RecargaGrupalIn(
            driver_ids=[str(self.chofer_a), str(self.chofer_c)],
            monto=100,
        )
        resultado = asyncio.run(
            billetera.recargar_grupal(body, admin=self.admin))

        self.assertFalse(resultado["ok"])
        self.assertEqual(len(resultado["aplicados"]), 1)
        self.assertEqual(len(resultado["fallidos"]), 1)
        self.assertEqual(resultado["fallidos"][0]["driver_id"],
                         str(self.chofer_c))
        self.assertIn("no encontrado", resultado["fallidos"][0]["error"])
        self.assertEqual(self.choferes.docs[str(self.chofer_a)]["Fondo"], 200)
        self.assertNotIn(str(self.chofer_c), self.choferes.docs)

    def test_recarga_grupal_rechaza_metodo_invalido(self):
        body = billetera.RecargaGrupalIn(
            driver_ids=[str(self.chofer_a)], monto=100, metodo="bitcoin")
        with self.assertRaises(HTTPException) as ctx:
            asyncio.run(billetera.recargar_grupal(body, admin=self.admin))
        self.assertEqual(ctx.exception.status_code, 400)
        self.assertEqual(self.choferes.docs[str(self.chofer_a)]["Fondo"], 100)

    def test_recarga_grupal_clientes(self):
        body = billetera.RecargaGrupalClientesIn(
            client_ids=[str(self.cliente_a), str(self.cliente_b)],
            monto=75, metodo="transferencia",
        )
        resultado = asyncio.run(
            billetera.recargar_clientes_grupal(body, admin=self.admin))

        self.assertTrue(resultado["ok"])
        self.assertEqual(resultado["total"], 2)
        self.assertEqual(resultado["monto_total"], 150)
        self.assertEqual(self.clientes.docs[str(self.cliente_a)]["Fondo"], 125)
        self.assertEqual(self.clientes.docs[str(self.cliente_b)]["Fondo"], 125)
        self.assertEqual([m[1] for m in self.movimientos], ["client", "client"])
        self.assertEqual(self.conn.commits, 2)

    def test_recarga_grupal_clientes_separa_los_que_fallan(self):
        body = billetera.RecargaGrupalClientesIn(
            client_ids=[str(self.cliente_a), str(ObjectId())], monto=10)
        resultado = asyncio.run(
            billetera.recargar_clientes_grupal(body, admin=self.admin))

        self.assertFalse(resultado["ok"])
        self.assertEqual(len(resultado["aplicados"]), 1)
        self.assertEqual(len(resultado["fallidos"]), 1)
        self.assertIn("client_id", resultado["fallidos"][0])


if __name__ == "__main__":
    unittest.main()
