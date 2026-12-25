"""Busqueda por telefono en la seccion Choferes del panel."""
from __future__ import annotations

import asyncio
import re
import unittest

from bson import ObjectId

from routers import admin_panel


class _FakeCursor:
    def __init__(self, docs):
        self._docs = list(docs)

    def sort(self, *args, **kwargs):
        return self

    def __iter__(self):
        return iter(self._docs)


class _FakeChoferes:
    def __init__(self, docs):
        self.docs = list(docs)

    @staticmethod
    def _cumple(doc, filtro):
        for clave, valor in filtro.items():
            if clave == "$or":
                if not any(_FakeChoferes._cumple(doc, cond) for cond in valor):
                    return False
                continue
            if isinstance(valor, dict) and "$regex" in valor:
                if not re.search(valor["$regex"], str(doc.get(clave) or ""),
                                 re.IGNORECASE):
                    return False
                continue
            if doc.get(clave) != valor:
                return False
        return True

    def find(self, filtro, projection=None):
        return _FakeCursor([d for d in self.docs
                            if self._cumple(d, filtro)])


class TestBuscarChoferesTelefono(unittest.TestCase):
    def setUp(self):
        self.docs = [
            {"_id": ObjectId(), "Nombre": "Carlos", "Apellidos": "Perez",
             "email": "carlos@test.com", "numero_de_telefono": "59295207",
             "estado_habilitacion": "aprobado"},
            {"_id": ObjectId(), "Nombre": "Luis", "Apellidos": "Gomez",
             "email": "luis@test.com", "numero_de_telefono": "+5359295208",
             "estado_habilitacion": "aprobado"},
        ]
        self.original = admin_panel.chofer_coleccion
        admin_panel.chofer_coleccion = _FakeChoferes(self.docs)

    def tearDown(self):
        admin_panel.chofer_coleccion = self.original

    def _buscar(self, q):
        return asyncio.run(admin_panel.listar_choferes(
            estado=None, q=q, admin={"id": "admin"}))

    def test_busca_telefono_local_sin_prefijo(self):
        res = self._buscar("59295207")
        self.assertEqual(res["total"], 1)
        self.assertEqual(res["choferes"][0]["nombre"], "Carlos Perez")
        self.assertEqual(res["choferes"][0]["telefono"], "+53 59295207")

    def test_busca_telefono_con_prefijo_y_espacios(self):
        res = self._buscar("+53 59295208")
        self.assertEqual(res["total"], 1)
        self.assertEqual(res["choferes"][0]["nombre"], "Luis Gomez")

    def test_busca_por_nombre_sigue_funcionando(self):
        res = self._buscar("Luis")
        self.assertEqual(res["total"], 1)
        self.assertEqual(res["choferes"][0]["email"], "luis@test.com")


if __name__ == "__main__":
    unittest.main()
