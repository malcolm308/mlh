"""Pruebas del retiro del rol `trip_operator` y de los viajes criticos comunes.

Los viajes criticos ya no tienen rol dedicado: los manejan el operador de
registros, el de cartera y el super_admin. Ademas, una cuenta vieja con
`trip_operator` debe seguir entrando y quedar migrada a `user_operator` en la
base, sin dejar cuentas a medias.
"""
from __future__ import annotations

import unittest
from types import SimpleNamespace

from bson import ObjectId
from fastapi import HTTPException

import routers.admin_roles as roles


class _FakeAdminCollection:
    """Lo minimo que usa `admin_roles`: buscar por correo y actualizar el rol."""

    def __init__(self, docs=()):
        self.docs = {str(d["_id"]): dict(d) for d in docs}

    def find_one(self, query, projection=None):
        email = (query or {}).get("email")
        if isinstance(email, str):
            for doc in self.docs.values():
                if (doc.get("email") or "").lower() == email.lower():
                    return doc
            return None
        # Fallback case-insensitive del codigo real (`$regex`).
        if isinstance(email, dict) and "$regex" in email:
            patron = email["$regex"].strip("^$").replace("\\", "").lower()
            for doc in self.docs.values():
                if (doc.get("email") or "").lower() == patron:
                    return doc
        return None

    def update_one(self, query, update):
        doc = self.docs.get(str(query.get("_id")))
        if doc is None:
            return SimpleNamespace(matched_count=0, modified_count=0)
        doc.update(update.get("$set") or {})
        return SimpleNamespace(matched_count=1, modified_count=1)


class TestViajesCriticosComunes(unittest.TestCase):

    def setUp(self):
        self._coleccion = roles.admin_coleccion
        self._token = roles._token_admin
        self.admin = {
            "_id": ObjectId(),
            "email": "viajes@correo.com",
            "rol": "trip_operator",
            "nombre": "Cuenta vieja",
        }
        self.coleccion = _FakeAdminCollection([self.admin])
        roles.admin_coleccion = self.coleccion
        # Se salta la verificacion del JWT: lo que se prueba es el rol.
        roles._token_admin = lambda authorization: {
            "sub": self.admin["email"], "app": "admin"}

    def tearDown(self):
        roles.admin_coleccion = self._coleccion
        roles._token_admin = self._token

    def _entrar_a_viajes(self) -> dict:
        return roles.REQUIERE_OPERADOR_VIAJES(authorization="Bearer token")

    def _cambiar_rol(self, rol: str) -> None:
        """Cambia el rol en el objeto y en la 'base', como haria el super_admin."""
        self.admin["rol"] = rol
        self.coleccion.docs[str(self.admin["_id"])]["rol"] = rol

    def test_trip_operator_ya_no_es_un_rol_valido(self):
        self.assertNotIn("trip_operator", roles.ROLES_VALIDOS)
        with self.assertRaises(RuntimeError):
            roles.require_rol("trip_operator")

    def test_cuenta_vieja_entra_a_viajes_y_queda_migrada(self):
        admin = self._entrar_a_viajes()
        self.assertEqual(admin["rol"], "user_operator")
        guardado = self.coleccion.docs[str(self.admin["_id"])]
        self.assertEqual(guardado["rol"], "user_operator")

    def test_operador_de_registros_maneja_viajes(self):
        self._cambiar_rol("user_operator")
        self.assertEqual(self._entrar_a_viajes()["rol"], "user_operator")

    def test_operador_de_cartera_maneja_viajes(self):
        self._cambiar_rol("wallet_operator")
        self.assertEqual(self._entrar_a_viajes()["rol"], "wallet_operator")

    def test_rol_desconocido_sigue_rechazado(self):
        self._cambiar_rol("desconocido")
        with self.assertRaises(HTTPException) as ctx:
            self._entrar_a_viajes()
        self.assertEqual(ctx.exception.status_code, 403)

    def test_rol_efectivo_traduce_los_retirados(self):
        self.assertEqual(roles.rol_efectivo("trip_operator"), "user_operator")
        self.assertEqual(roles.rol_efectivo("  TRIP_OPERATOR "),
                         "user_operator")
        self.assertEqual(roles.rol_efectivo("wallet_operator"),
                         "wallet_operator")
        self.assertEqual(roles.rol_efectivo(None), "")


if __name__ == "__main__":
    unittest.main()
