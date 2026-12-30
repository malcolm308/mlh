"""Bonificacion al cliente por viajes, pago Billetera con excedente en efectivo
y cancelacion de campana masiva.
"""
from __future__ import annotations

import asyncio
import types
import unittest
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from unittest import mock

from fastapi import HTTPException

from routers import campana_promocional as campana
from routers import Solicitud_de_viajes_v4 as sv
from routers.promociones import PromoIn, _validar


def _promo(**cambios):
    base = {
        "referidos_activos": True,
        "descuento_aplicando": True,
        "descuento_cliente_porcentaje": Decimal("0.05"),
        "comision_porcentaje": Decimal("0.15"),
        "coef_corto_km": Decimal("3"),
        "coef_medio_km": Decimal("10"),
        "promo_tope_corto": Decimal("0.5"),
        "promo_tope_medio": Decimal("0.8"),
        "promo_tope_largo": Decimal("1.0"),
    }
    base.update(cambios)
    return base


class TestDescuentoBonificacionCliente(unittest.TestCase):
    def _cliente(self, **extra):
        doc = {
            "viajes_completados": 3,
            "descuentos_disponibles": 2,
            "Fondo": 0.0,
        }
        doc.update(extra)
        return doc

    def test_primer_viaje_sigue_teniendo_preferencia(self):
        doc = self._cliente(
            viajes_completados=0,
            bono_descuento_porcentaje=0.08,
            bono_descuento_expira=datetime.now(
                timezone.utc).replace(tzinfo=None) + timedelta(hours=24),
        )
        r = sv.calcular_descuentos_cotizacion(1000.0, doc, _promo())
        self.assertEqual(r["tipo_descuento"], "primer_viaje")
        self.assertEqual(r["descuento_primer_viaje"], 100.0)
        self.assertEqual(r["descuento_bono_cliente"], 0.0)

    def test_bono_cliente_vigente_tiene_preferencia_sobre_referido_y_promo(self):
        doc = self._cliente(
            bono_descuento_porcentaje=0.08,
            bono_descuento_expira=datetime.now(
                timezone.utc).replace(tzinfo=None) + timedelta(hours=2),
        )
        r = sv.calcular_descuentos_cotizacion(1000.0, doc, _promo())
        self.assertEqual(r["tipo_descuento"], "bono_cliente")
        self.assertEqual(r["descuento_bono_cliente"], 80.0)
        self.assertEqual(r["descuento_referido"], 0.0)
        self.assertEqual(r["descuento_cliente"], 0.0)
        self.assertEqual(r["precio_final"], 920.0)

    def test_bono_cliente_vencido_cae_a_referido(self):
        doc = self._cliente(
            bono_descuento_porcentaje=0.08,
            bono_descuento_expira=datetime.now(
                timezone.utc).replace(tzinfo=None) - timedelta(minutes=1),
        )
        r = sv.calcular_descuentos_cotizacion(1000.0, doc, _promo())
        self.assertEqual(r["tipo_descuento"], "referido")
        self.assertEqual(r["descuento_bono_cliente"], 0.0)
        self.assertEqual(r["descuento_referido"], 100.0)

    def test_sin_bono_cliente_cae_a_promocion_si_no_hay_referido(self):
        doc = self._cliente(descuentos_disponibles=0)
        r = sv.calcular_descuentos_cotizacion(1000.0, doc, _promo())
        self.assertEqual(r["tipo_descuento"], "promocion")
        self.assertEqual(r["descuento_cliente"], 50.0)


class TestPagoBilleterExcedenteEfectivo(unittest.TestCase):
    def test_billetera_sin_saldo_suficiente_cobra_excedente_en_efectivo(self):
        doc = {"Fondo": 300.0, "saldo_promocional": 0.0}
        r = sv.calcular_pago_mixto(
            1000.0, doc, "Billetera", distancia_km=5.0, promo=_promo())
        self.assertEqual(r["saldo_real_usado"], 300.0)
        self.assertEqual(r["monto_excedente"], 700.0)
        self.assertEqual(r["metodo_pago_excedente"], "Efectivo")

    def test_billetera_con_saldo_suficiente_no_tiene_excedente(self):
        doc = {"Fondo": 1500.0, "saldo_promocional": 0.0}
        r = sv.calcular_pago_mixto(
            1000.0, doc, "Billetera", distancia_km=5.0, promo=_promo())
        self.assertEqual(r["monto_excedente"], 0.0)
        self.assertIsNone(r["metodo_pago_excedente"])


class TestConfigBonificacionCliente(unittest.TestCase):
    def _validar(self, **cambios):
        cuerpo = {
            "comision_porcentaje": 0.15,
            "bono_chofer_activo": True,
            "bono_chofer_monto": 1100,
            "bono_chofer_viajes_requeridos": 10,
            "descuento_cliente_activo": False,
            "descuento_cliente_porcentaje": 0,
            "bono_cliente_activo": True,
            "bono_cliente_tipo": "billetera",
            "bono_cliente_viajes_requeridos": 5,
            "bono_cliente_monto": 250.0,
            "bono_cliente_descuento": 0.08,
        }
        cuerpo.update(cambios)
        return _validar(PromoIn(**cuerpo))

    def test_config_valida_se_guarda(self):
        r = self._validar()
        self.assertTrue(r["bono_cliente_activo"])
        self.assertEqual(r["bono_cliente_tipo"], "billetera")
        self.assertEqual(r["bono_cliente_viajes_requeridos"], 5)
        self.assertEqual(r["bono_cliente_monto"], Decimal("250.00"))
        self.assertEqual(r["bono_cliente_descuento"], Decimal("0.0800"))

    def test_tipo_invalido_se_rechaza(self):
        with self.assertRaises(HTTPException):
            self._validar(bono_cliente_tipo="otro")

    def test_bono_activo_exige_viajes(self):
        with self.assertRaises(HTTPException):
            self._validar(bono_cliente_viajes_requeridos=0)

    def test_descuento_puede_superar_comision_sin_tope(self):
        # Sin limite fijo: si supera la comision, el excedente lo asume el
        # chofer en ese viaje segun la regla hibrida de liquidar_comision.
        r = self._validar(
            bono_cliente_tipo="descuento",
            bono_cliente_descuento=0.30,
            comision_porcentaje=0.08,
        )
        self.assertEqual(r["bono_cliente_descuento"], Decimal("0.3000"))

    def test_descuento_mayor_a_cien_por_ciento_se_rechaza(self):
        with self.assertRaises(HTTPException):
            self._validar(
                bono_cliente_tipo="descuento",
                bono_cliente_descuento=1.10,
            )

    def test_descuento_mayor_que_comision_lo_asume_el_chofer(self):
        # Viaje de 1000, comision 15 %, descuento bonificacion 30 % (300):
        # la comision se recalcula sobre los 700 cobrados y el chofer recibe
        # 700 - 105 = 595, asumiendo el excedente del descuento.
        nominal, cobrada = sv.liquidar_comision(
            1000.0, 700.0, 300.0, 0.15)
        self.assertEqual(nominal, 150.0)
        self.assertEqual(cobrada, 105.0)


class _FakeClientes:
    def __init__(self):
        self.updates = []

    def update_many(self, query, update):
        self.updates.append((query, update))
        return types.SimpleNamespace(matched_count=1, modified_count=1)

    def find(self, *_args, **_kwargs):
        return iter(())


class _FakeCampanas:
    def __init__(self):
        self.deleted = []

    def find_one(self, query):
        return None

    def delete_one(self, query):
        self.deleted.append(query)
        return types.SimpleNamespace(deleted_count=1)


class TestCancelarCampana(unittest.TestCase):
    def test_cancelar_borra_saldo_y_documento(self):
        clientes = _FakeClientes()
        campanas = _FakeCampanas()
        with mock.patch.object(campana, "_clientes", clientes), \
                mock.patch.object(campana, "_campanas", campanas), \
                mock.patch.object(campana, "leer_promocion", return_value={}):
            estado = asyncio.run(campana.cancelar_promocion(
                admin={"email": "panel@taxirapid.cu"}))
        self.assertEqual(len(clientes.updates), 1)
        _, update = clientes.updates[0]
        self.assertEqual(update["$set"]["saldo_promocional"], 0.0)
        self.assertIn("fecha_expiracion_promocional", update["$unset"])
        self.assertIn("campana_suspendida", update["$unset"])
        self.assertEqual(campanas.deleted, [{"_id": campana.CAMPANA_ID}])
        self.assertIn("cancelada", estado["message"])


if __name__ == "__main__":
    unittest.main()
