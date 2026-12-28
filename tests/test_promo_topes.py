"""Cobertura del saldo promocional por distancia: editable desde la campana.

Los porcentajes viven en la fila de configuracion de `promociones` y se
editan desde la pestana "Gestion de Promociones" (`PUT /admin/promos/topes`),
sin relanzar ni tocar la campana vigente.
"""
from __future__ import annotations

import asyncio
import unittest
from decimal import Decimal
from unittest import mock

from fastapi import HTTPException
from pydantic import ValidationError

from routers import campana_promocional as campana
from routers import promociones as promo_mod


class _FakeCampanas:
    def __init__(self, doc=None):
        self.doc = doc

    def find_one(self, query):
        if self.doc and query.get("_id") == campana.CAMPANA_ID:
            return dict(self.doc)
        return None


class _FakeClientes:
    def find(self, *_args, **_kwargs):
        return iter(())


class TestFactorTopeConfigurable(unittest.TestCase):
    def test_porcentajes_por_defecto(self):
        cfg = {
            "coef_corto_km": Decimal("3"), "coef_medio_km": Decimal("10"),
            "promo_tope_corto": Decimal("0.50"),
            "promo_tope_medio": Decimal("0.80"),
            "promo_tope_largo": Decimal("1.00"),
        }
        self.assertEqual(
            campana.factor_tope_saldo_promocional(3.0, cfg), Decimal("0.5"))
        self.assertEqual(
            campana.factor_tope_saldo_promocional(10.0, cfg), Decimal("0.8"))
        self.assertEqual(
            campana.factor_tope_saldo_promocional(10.01, cfg), Decimal("1.0"))

    def test_porcentajes_editados_se_aplican_en_cada_tramo(self):
        cfg = {
            "coef_corto_km": Decimal("4"), "coef_medio_km": Decimal("12"),
            "promo_tope_corto": Decimal("0.40"),
            "promo_tope_medio": Decimal("0.65"),
            "promo_tope_largo": Decimal("0.90"),
        }
        self.assertEqual(
            campana.factor_tope_saldo_promocional(4.0, cfg), Decimal("0.4"))
        self.assertEqual(
            campana.factor_tope_saldo_promocional(4.01, cfg), Decimal("0.65"))
        self.assertEqual(
            campana.factor_tope_saldo_promocional(12.0, cfg), Decimal("0.65"))
        self.assertEqual(
            campana.factor_tope_saldo_promocional(12.01, cfg), Decimal("0.9"))

    def test_cero_por_ciento_no_se_confunde_con_ausente(self):
        cfg = {
            "coef_corto_km": Decimal("3"), "coef_medio_km": Decimal("10"),
            "promo_tope_corto": Decimal("0"),
            "promo_tope_medio": Decimal("0.8"),
            "promo_tope_largo": Decimal("1"),
        }
        self.assertEqual(
            campana.factor_tope_saldo_promocional(2.0, cfg), Decimal("0"))


class TestCoberturaSaldoEnBase(unittest.TestCase):
    """Escribe en la fila real de configuracion y la deja como estaba."""

    @classmethod
    def setUpClass(cls):
        promo_mod.asegurar_tabla_promociones()

    def setUp(self):
        actual = promo_mod.leer_promocion()
        self.respaldo = {
            "promo_tope_corto": float(actual["promo_tope_corto"]),
            "promo_tope_medio": float(actual["promo_tope_medio"]),
            "promo_tope_largo": float(actual["promo_tope_largo"]),
        }

    def tearDown(self):
        try:
            promo_mod.guardar_topes_saldo_promocional(
                actualizado_por="prueba@taxirapid.cu", **self.respaldo)
        except Exception:
            pass

    def test_guardar_topes_y_leerlos_como_los_usa_el_cobro(self):
        promo_mod.guardar_topes_saldo_promocional(
            promo_tope_corto=0.40, promo_tope_medio=0.65,
            promo_tope_largo=0.90, actualizado_por="panel@taxirapid.cu")

        promo = promo_mod.leer_promocion()
        self.assertEqual(promo["promo_tope_corto"], Decimal("0.4000"))
        self.assertEqual(promo["promo_tope_medio"], Decimal("0.6500"))
        self.assertEqual(promo["promo_tope_largo"], Decimal("0.9000"))

        # El cobro usa la configuracion ya guardada, sin relanzar la campana.
        km_c = float(promo["coef_corto_km"])
        km_m = float(promo["coef_medio_km"])
        self.assertEqual(
            campana.factor_tope_saldo_promocional(km_c), Decimal("0.4000"))
        self.assertEqual(
            campana.factor_tope_saldo_promocional((km_c + km_m) / 2.0),
            Decimal("0.6500"))
        self.assertEqual(
            campana.factor_tope_saldo_promocional(km_m + 1.0),
            Decimal("0.9000"))

    def test_guardado_parcial_no_toca_los_otros_tramos(self):
        promo_mod.guardar_topes_saldo_promocional(
            promo_tope_corto=0.40, promo_tope_medio=0.65,
            promo_tope_largo=0.90, actualizado_por="panel@taxirapid.cu")

        promo_mod.guardar_topes_saldo_promocional(
            promo_tope_medio=0.55, actualizado_por="panel@taxirapid.cu")

        promo = promo_mod.leer_promocion()
        self.assertEqual(promo["promo_tope_corto"], Decimal("0.4000"))
        self.assertEqual(promo["promo_tope_medio"], Decimal("0.5500"))
        self.assertEqual(promo["promo_tope_largo"], Decimal("0.9000"))

    def test_valor_fuera_de_rango_se_rechaza_sin_escribir(self):
        promo_mod.guardar_topes_saldo_promocional(
            promo_tope_corto=0.40, promo_tope_medio=0.65,
            promo_tope_largo=0.90, actualizado_por="panel@taxirapid.cu")

        with self.assertRaises(HTTPException) as ctx:
            promo_mod.guardar_topes_saldo_promocional(
                promo_tope_corto=1.5, actualizado_por="panel@taxirapid.cu")
        self.assertEqual(ctx.exception.status_code, 400)

        promo = promo_mod.leer_promocion()
        self.assertEqual(promo["promo_tope_corto"], Decimal("0.4000"))

    def test_endpoint_edita_y_devuelve_el_estado_con_los_topes(self):
        fake_campanas = _FakeCampanas()
        fake_clientes = _FakeClientes()
        with mock.patch.object(campana, "_campanas", fake_campanas), \
                mock.patch.object(campana, "_clientes", fake_clientes):
            estado = asyncio.run(campana.guardar_topes_promocion(
                campana.TopesSaldoPromoIn(
                    promo_tope_corto=0.45, promo_tope_medio=0.70,
                    promo_tope_largo=0.95),
                admin={"email": "panel@taxirapid.cu"}))

        self.assertAlmostEqual(estado["promo_tope_corto"], 0.45, places=4)
        self.assertAlmostEqual(estado["promo_tope_medio"], 0.70, places=4)
        self.assertAlmostEqual(estado["promo_tope_largo"], 0.95, places=4)
        promo = promo_mod.leer_promocion()
        self.assertEqual(estado["coef_corto_km"],
                         float(promo["coef_corto_km"]))
        self.assertEqual(estado["coef_medio_km"],
                         float(promo["coef_medio_km"]))

    def test_endpoint_rechaza_porcentajes_fuera_de_rango(self):
        with self.assertRaises(ValidationError):
            campana.TopesSaldoPromoIn(promo_tope_corto=1.2)
        with self.assertRaises(ValidationError):
            campana.TopesSaldoPromoIn(promo_tope_medio=-0.1)


if __name__ == "__main__":
    unittest.main()
