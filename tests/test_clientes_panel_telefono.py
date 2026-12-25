"""Pruebas del telefono de los pasajeros en la tabla del panel.

La pestana Clientes muestra la columna Telefono con el prefijo internacional
(`+53 59295207`), aunque en la base el numero este guardado sin el, con
espacios o con el 53 pegado. El buscador tambien debe encontrar la cuenta
cuando el administrador escribe el numero tal como lo ve en la tabla.
"""
from __future__ import annotations

import asyncio
import re
import unittest

from bson import ObjectId

from routers import users
from services.telefono import formato_telefono


class _FakeCursor:
    def __init__(self, docs):
        self._docs = list(docs)

    def sort(self, *args, **kwargs):
        return self

    def skip(self, n):
        self._docs = self._docs[n:]
        return self

    def limit(self, n):
        self._docs = self._docs[:n]
        return self

    def __iter__(self):
        return iter(self._docs)


class _FakeUsersCollection:
    """Lo minimo de Mongo para `buscar_clientes`: filtro con `$or`/`$regex`."""

    def __init__(self, docs=()):
        self.docs = list(docs)

    @staticmethod
    def _cumple(doc, filtro):
        for clave, valor in filtro.items():
            if clave == "$or":
                if not any(_FakeUsersCollection._cumple(doc, cond)
                           for cond in valor):
                    return False
                continue
            if isinstance(valor, dict):
                if "$regex" in valor:
                    if not re.search(valor["$regex"],
                                     str(doc.get(clave) or ""),
                                     re.IGNORECASE):
                        return False
                    continue
                if "$ne" in valor:
                    if doc.get(clave) == valor["$ne"]:
                        return False
                    continue
            if doc.get(clave) != valor:
                return False
        return True

    def count_documents(self, filtro):
        return sum(1 for d in self.docs if self._cumple(d, filtro))

    def find(self, filtro, projection=None):
        return _FakeCursor([d for d in self.docs if self._cumple(d, filtro)])


class TestTelefonoVisible(unittest.TestCase):

    def test_formatos_que_llegan_de_la_base(self):
        casos = {
            # Sin prefijo y 8 digitos: local cubano.
            "59295207": "+53 59295207",
            "05359295207": "+53 59295207",
            "+53 5929 5207": "+53 59295207",
            # Prefijos que traiga cada registro se respetan tal cual.
            "+5359295207": "+53 59295207",
            "5359295207": "+53 59295207",
            "0053 59295207": "+53 59295207",
            "+53 59295207": "+53 59295207",
            "(53) 592-952.07": "+53 59295207",
            "+1 3051234567": "+1 3051234567",
            "+1 (305) 123-4567": "+1 3051234567",
            "+1 305-123-4567": "+1 3051234567",
            "13051234567": "+1 3051234567",
            "+34 612 345 678": "+34 612345678",
            "+34612345678": "+34 612345678",
            "34612345678": "+34 612345678",
            "+52 55 1234 5678": "+52 5512345678",
            "+525512345678": "+52 5512345678",
            "+44 7700 900123": "+44 7700900123",
            "+447700900123": "+44 7700900123",
            "+211 921 234 567": "+211 921234567",
            "+880 1712 345678": "+880 1712345678",
        }
        for crudo, esperado in casos.items():
            with self.subTest(crudo=crudo):
                self.assertEqual(formato_telefono(crudo), esperado)

    def test_vacio_o_none(self):
        self.assertIsNone(formato_telefono(None))
        self.assertIsNone(formato_telefono("   "))


class TestClientePublico(unittest.TestCase):

    def test_incluye_prefijo_en_la_columna_telefono(self):
        fila = users._cliente_publico({
            "_id": ObjectId(),
            "Nombre": "Ana",
            "Apellidos": "Pérez",
            "email": "ana@correo.com",
            "numero_de_telefono": "59295207",
        })
        self.assertEqual(fila["telefono"], "+53 59295207")

    def test_usa_phone_si_falta_numero_de_telefono(self):
        fila = users._cliente_publico({
            "_id": ObjectId(),
            "Nombre": "Luis",
            "phone": "5359295208",
        })
        self.assertEqual(fila["telefono"], "+53 59295208")

    def test_respeta_el_prefijo_registrado_de_cada_cliente(self):
        fila = users._cliente_publico({
            "_id": ObjectId(),
            "Nombre": "John",
            "numero_de_telefono": "+1 305-123-4567",
        })
        self.assertEqual(fila["telefono"], "+1 3051234567")
        fila = users._cliente_publico({
            "_id": ObjectId(),
            "Nombre": "María",
            "numero_de_telefono": "+34 612 345 678",
        })
        self.assertEqual(fila["telefono"], "+34 612345678")

    def test_sin_telefono_queda_none(self):
        fila = users._cliente_publico({"_id": ObjectId(), "Nombre": "Eva"})
        self.assertIsNone(fila["telefono"])


class TestContactosWhatsapp(unittest.TestCase):

    def test_telefono_whatsapp_respeta_prefijo(self):
        from services.telefono import telefono_whatsapp
        self.assertEqual(telefono_whatsapp("59295207"), "5359295207")
        self.assertEqual(telefono_whatsapp("+53 5929 5207"), "5359295207")
        self.assertEqual(telefono_whatsapp("+1 305-123-4567"), "13051234567")
        self.assertEqual(telefono_whatsapp("+34 612 345 678"), "34612345678")
        self.assertIsNone(telefono_whatsapp(""))

    def test_endpoint_contactos_exporta_whatsapp(self):
        docs = [
            {"_id": ObjectId(), "Nombre": "Ana", "Apellidos": "Perez",
             "email": "ana@test.com", "numero_de_telefono": "59295207",
             "Enable": True, "eliminado": False},
            {"_id": ObjectId(), "Nombre": "Luis", "Apellidos": "Gomez",
             "email": "luis@test.com", "numero_de_telefono": "+5359295208",
             "Enable": False, "eliminado": False},
            {"_id": ObjectId(), "Nombre": "Baja", "eliminado": True},
        ]
        original = users.users_coleccion
        users.users_coleccion = _FakeUsersCollection(docs)
        try:
            res = asyncio.run(users.contactos_clientes(
                q="", admin={"id": "admin"}))
        finally:
            users.users_coleccion = original
        self.assertEqual(res["total"], 2)
        por_nombre = {c["nombre"]: c for c in res["contactos"]}
        self.assertEqual(por_nombre["Ana Perez"]["whatsapp"], "5359295207")
        self.assertEqual(por_nombre["Ana Perez"]["telefono"], "+53 59295207")
        self.assertEqual(por_nombre["Luis Gomez"]["whatsapp"], "5359295208")


class TestBuscarClientes(unittest.TestCase):

    def setUp(self):
        self.doc_a = {
            "_id": ObjectId(), "Nombre": "Ana", "Apellidos": "Pérez",
            "email": "ana@correo.com", "numero_de_telefono": "59295207",
            "Enable": True, "created_at": None,
        }
        self.doc_b = {
            "_id": ObjectId(), "Nombre": "Luis", "Apellidos": "Gómez",
            "email": "luis@correo.com", "numero_de_telefono": "+5359295208",
            "Enable": True, "created_at": None,
        }
        self._original = users.users_coleccion
        users.users_coleccion = _FakeUsersCollection(
            [self.doc_a, self.doc_b])

    def tearDown(self):
        users.users_coleccion = self._original

    def _buscar(self, q):
        return asyncio.run(users.buscar_clientes(
            q=q, limit=300, skip=0, incluir_eliminados=False,
            admin={"id": "admin"}))

    def test_resultado_trae_telefono_con_prefijo(self):
        datos = self._buscar("")
        self.assertEqual(datos["total"], 2)
        telefonos = sorted(c["telefono"] for c in datos["clientes"])
        self.assertEqual(telefonos, ["+53 59295207", "+53 59295208"])

    def test_busca_escribiendo_el_numero_con_prefijo(self):
        datos = self._buscar("+53 59295208")
        self.assertEqual(datos["total"], 1)
        self.assertEqual(datos["clientes"][0]["nombre"], "Luis Gómez")

    def test_busca_por_nombre(self):
        datos = self._buscar("Ana")
        self.assertEqual(datos["total"], 1)
        self.assertEqual(datos["clientes"][0]["telefono"], "+53 59295207")


if __name__ == "__main__":
    unittest.main()
