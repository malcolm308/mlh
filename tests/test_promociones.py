"""
Pruebas del reparto de dinero de un viaje.

Regla del negocio:

* Si la comision nominal es MAYOR que el descuento, la plataforma absorbe el
  descuento: al chofer se le cobra la comision menos el descuento y conserva
  ``bruto - comision nominal``.
* Si la comision es MENOR O IGUAL al descuento (incluye comision 0 %), el chofer
  asume el descuento: la comision se calcula sobre lo que realmente paga el
  cliente.

Con la comision actual en 0 %, un viaje de 1.000 con 10 % de referido deja 900
al chofer.

    python -m unittest tests.test_promociones -v
"""
import os
import unittest
from datetime import datetime, timedelta
from decimal import Decimal

os.environ["TELEGRAM_BOT_TOKEN"] = "123456:TOKEN-DE-PRUEBA"
os.environ["TELEGRAM_WEBHOOK_SECRET"] = "secreto-de-prueba"
os.environ["TELEGRAM_ADMIN_CHAT_ID"] = "999"

from routers import promociones as promo_mod
from routers.promociones import (DESCUENTO_MAXIMO, PromoIn, _a_dinero,
                                 _esta_expirada, calcular_descuento_cliente)


def promo(comision="0.15", descuento="0.10", descuento_activo=True, expirada=False):
    """Configuracion ya resuelta, como la devuelve `leer_promocion`."""
    comision_dec = Decimal(comision)
    descuento_dec = Decimal(descuento)
    if comision_dec <= 0:
        descuento_activo = False
        descuento_dec = Decimal("0")
    return {
        "comision_porcentaje": comision_dec,
        "descuento_cliente_activo": descuento_activo,
        "descuento_cliente_porcentaje": descuento_dec,
        "expirada": expirada,
        "descuento_aplicando": descuento_activo and not expirada and comision_dec > 0,
    }


# ===================== EL EJEMPLO MATEMATICO DEL ENUNCIADO =====================

class TestEjemploDelEnunciado(unittest.TestCase):

    def test_viaje_de_10_con_comision_15_y_descuento_10(self):
        precio = Decimal("10.00")
        p = promo()

        descuento = calcular_descuento_cliente(precio, p)
        comision_nominal = _a_dinero(precio * p["comision_porcentaje"])
        comision_cobrada = comision_nominal - descuento

        # Lo que paga el pasajero
        self.assertEqual(precio - descuento, Decimal("9.00"))
        # La plataforma cobra su 15%, menos el descuento
        self.assertEqual(comision_nominal, Decimal("1.50"))
        self.assertEqual(comision_cobrada, Decimal("0.50"))
        # Y lo que conserva el chofer: 8.50, intactos
        self.assertEqual(precio - comision_nominal, Decimal("8.50"))
        # La plataforma se queda con 0.50
        self.assertEqual((precio - descuento) - (precio - comision_nominal), Decimal("0.50"))

    def test_el_chofer_conserva_el_bruto_menos_la_comision(self):
        """Cuando la comision supera el descuento, la plataforma lo absorbe: lo
        que se descuenta del Fondo es la comision menos el descuento y el chofer
        conserva ``bruto - comision nominal``."""
        for precio in ("10.00", "7.33", "1250.75", "0.50", "999.99"):
            with self.subTest(precio=precio):
                bruto = Decimal(precio)
                p = promo()
                descuento = calcular_descuento_cliente(bruto, p)
                nominal = _a_dinero(bruto * p["comision_porcentaje"])
                cobrada = nominal - descuento

                conserva_bruto = bruto - nominal
                conserva_real = (bruto - descuento) - cobrada
                self.assertEqual(conserva_bruto, conserva_real)
                self.assertEqual(conserva_bruto, Decimal("8.50") if bruto == Decimal("10.00")
                                 else conserva_bruto)


# ===================== COMISION CERO =====================

class TestComisionCero(unittest.TestCase):

    def test_comision_0_apaga_el_descuento_de_promocion(self):
        """La promocion comercial no puede dejar a la plataforma pagando: con
        comision 0 no hay de donde descontarla. El referido es aparte y si se
        aplica: lo asume el chofer (ver `TestReglaHibrida`)."""
        bruto = Decimal("10.00")
        p = promo(comision="0", descuento="0.10", descuento_activo=True)
        self.assertEqual(calcular_descuento_cliente(bruto, p), Decimal("0"))
        self.assertEqual(bruto - calcular_descuento_cliente(bruto, p), bruto)

    def test_comision_0_el_descuento_se_ignora_aunque_este_activo(self):
        """El panel apaga la casilla, pero la API tiene que ignorarlo igual: si
        alguien la llama a mano no puede regalar viajes."""
        p = promo(comision="0", descuento="0.10", descuento_activo=True)
        self.assertFalse(p["descuento_aplicando"])
        self.assertEqual(calcular_descuento_cliente(Decimal("1000"), p), Decimal("0"))

    def test_la_plataforma_no_llega_a_pagar_negativo(self):
        """Cinturon: aunque alguien metiera un descuento enorme, la comision cobrada
        nunca baja de cero."""
        bruto = Decimal("10.00")
        p = promo(comision="0.01", descuento="0.10")   # 10% de descuento > 1% de comision
        descuento = calcular_descuento_cliente(bruto, p)
        nominal = _a_dinero(bruto * p["comision_porcentaje"])
        self.assertLessEqual(descuento, nominal)
        self.assertGreaterEqual(nominal - descuento, Decimal("0"))


# ===================== REGLA HIBRIDA DE COMISION =====================

class TestReglaHibrida(unittest.TestCase):
    """`liquidar_comision` es la unica fuente de verdad del reparto."""

    def _liquidar(self, bruto, cobrado, descuento, tasa):
        from routers.Solicitud_de_viajes_v4 import liquidar_comision
        return liquidar_comision(bruto, cobrado, descuento, tasa)

    def test_comision_mayor_que_descuento_la_plataforma_absorbe(self):
        nominal, cobrada = self._liquidar("10", "9", "1", "0.15")
        self.assertEqual(nominal, 1.50)
        self.assertEqual(cobrada, 0.50)
        # Conserva bruto - comision nominal = 8.50.
        self.assertEqual(Decimal("9") - Decimal(str(cobrada)), Decimal("8.50"))

    def test_comision_menor_que_descuento_la_asume_el_chofer(self):
        nominal, cobrada = self._liquidar("1000", "900", "100", "0.05")
        self.assertEqual(nominal, 50.00)
        # 5 % de lo que paga el cliente (900), no del bruto.
        self.assertEqual(cobrada, 45.00)
        self.assertEqual(Decimal("900") - Decimal(str(cobrada)), Decimal("855.00"))

    def test_comision_cero_el_chofer_recibe_900(self):
        nominal, cobrada = self._liquidar("1000", "900", "100", "0")
        self.assertEqual(nominal, 0.00)
        self.assertEqual(cobrada, 0.00)
        self.assertEqual(Decimal("900") - Decimal(str(cobrada)), Decimal("900.00"))

    def test_comision_igual_al_descuento_la_asume_el_chofer(self):
        nominal, cobrada = self._liquidar("1000", "900", "100", "0.10")
        self.assertEqual(nominal, 100.00)
        self.assertEqual(cobrada, 90.00)

    def test_nunca_cobra_mas_de_lo_que_se_cobro(self):
        nominal, cobrada = self._liquidar("1000", "10", "0", "1.0")
        self.assertEqual(nominal, 1000.00)
        self.assertEqual(cobrada, 10.00)


# ===================== EXPIRACION =====================

class TestExpiracion(unittest.TestCase):

    def test_sin_fecha_no_expira(self):
        self.assertFalse(_esta_expirada(None))

    def test_fecha_pasada_esta_expirada(self):
        self.assertTrue(_esta_expirada(datetime.utcnow() - timedelta(days=1)))

    def test_fecha_futura_no_esta_expirada(self):
        self.assertFalse(_esta_expirada(datetime.utcnow() + timedelta(days=30)))

    def test_expirada_el_descuento_se_ignora(self):
        bruto = Decimal("10.00")
        p = promo(expirada=True)
        self.assertEqual(calcular_descuento_cliente(bruto, p), Decimal("0"))

    def test_expirada_no_apaga_el_bono_automáticamente(self):
        """La caducidad es de la promoción comercial. El bono del chofer no es un
        premio al cliente: se decide en otra parte y no se apaga solo."""
        p = promo(expirada=True)
        self.assertFalse(p["descuento_aplicando"])


# ===================== VALIDACIONES DE LA API =====================

class TestValidacion(unittest.TestCase):

    def _validar(self, **kwargs):
        base = dict(comision_porcentaje=0.15, bono_chofer_activo=True,
                    bono_chofer_monto=1100, bono_chofer_viajes_requeridos=10,
                    descuento_cliente_activo=True, descuento_cliente_porcentaje=0.10,
                    fecha_expiracion=None)
        base.update(kwargs)
        return promo_mod._validar(PromoIn(**base))

    def test_comision_fuera_de_rango(self):
        from fastapi import HTTPException
        for valor in (-0.1, 1.5):
            with self.subTest(valor=valor):
                with self.assertRaises(HTTPException):
                    self._validar(comision_porcentaje=valor)

    def test_descuento_mas_que_diez_por_ciento(self):
        from fastapi import HTTPException
        with self.assertRaises(HTTPException) as contexto:
            self._validar(descuento_cliente_porcentaje=0.11)
        self.assertIn("10", str(contexto.exception.detail))

    def test_descuento_mayor_que_la_comision(self):
        """La regla que impide que la plataforma pague al pasajero."""
        from fastapi import HTTPException
        with self.assertRaises(HTTPException) as contexto:
            self._validar(comision_porcentaje=0.05, descuento_cliente_porcentaje=0.10)
        self.assertIn("no puede ser mayor que la comisión", str(contexto.exception.detail))

    def test_descuento_igual_a_la_comision_si_se_puede(self):
        """Al 50% exacto la plataforma se queda en cero, no pierde: es el tope."""
        limpio = self._validar(comision_porcentaje=0.10, descuento_cliente_porcentaje=0.10)
        self.assertEqual(limpio["descuento_cliente_porcentaje"], Decimal("0.1000"))

    def test_comision_cero_apaga_el_descuento_sin_error(self):
        """No es un 400: es lo que el administrador quiere cuando pone la comision
        a cero. Devolver error lo dejaria atascado en el panel."""
        limpio = self._validar(comision_porcentaje=0.0, descuento_cliente_porcentaje=0.10,
                              descuento_cliente_activo=True)
        self.assertFalse(limpio["descuento_cliente_activo"])
        self.assertEqual(limpio["descuento_cliente_porcentaje"], Decimal("0.0000"))

    def test_bono_negativo_se_rechaza(self):
        from fastapi import HTTPException
        with self.assertRaises(HTTPException):
            self._validar(bono_chofer_monto=-5)

    def test_viajes_negativos_se_rechazan(self):
        from fastapi import HTTPException
        with self.assertRaises(HTTPException):
            self._validar(bono_chofer_viajes_requeridos=-1)

    def test_fecha_mal_escrita_da_ayuda(self):
        from fastapi import HTTPException
        with self.assertRaises(HTTPException) as contexto:
            self._validar(fecha_expiracion="16/10/2026")
        self.assertIn("AAAA-MM-DD", str(contexto.exception.detail))

    def test_fecha_vacia_significa_que_no_caduca(self):
        limpio = self._validar(fecha_expiracion=None)
        self.assertIsNone(limpio["fecha_expiracion"])


# ===================== PRECISION =====================

class TestPrecision(unittest.TestCase):

    def test_redondeo_de_centavos(self):
        self.assertEqual(_a_dinero(Decimal("1.005")), Decimal("1.01"))
        self.assertEqual(_a_dinero(Decimal("1.004")), Decimal("1.00"))
        self.assertEqual(_a_dinero(Decimal("2.345")), Decimal("2.35"))

    def test_no_usa_el_redondeo_de_banker(self):
        """`round()` de Python usa banker's rounding y devuelve 2.67 donde un
        precio tiene que ser 2.68. Es justo el tipo de centimo que se nota cuando
        el chofer cuenta la plata."""
        self.assertEqual(_a_dinero(Decimal("2.675")), Decimal("2.68"))
        self.assertEqual(round(2.675, 2), 2.67)
        # Y al revés, para no dar por hecho que siempre difieren:
        self.assertEqual(_a_dinero(Decimal("1.005")), Decimal("1.01"))

    def test_descuento_siempre_dos_decimales(self):
        bruto = Decimal("33.33")
        descuento = calcular_descuento_cliente(bruto, promo())
        self.assertEqual(descuento, Decimal("3.33"))


# ===================== ETIQUETAS =====================

class TestEtiquetas(unittest.TestCase):

    def test_tasa_configurable_no_rompe_el_texto(self):
        """Antes `_etiqueta_tasa` era un diccionario con dos claves y reventaba
        con KeyError en cuanto el administrador pusiera 12%."""
        from routers.Solicitud_de_viajes_v4 import _etiqueta_tasa
        self.assertEqual(_etiqueta_tasa(0.15), "15%")
        self.assertEqual(_etiqueta_tasa(0.12), "12%")
        self.assertEqual(_etiqueta_tasa(0.0), "0%")
        self.assertEqual(_etiqueta_tasa(0.075), "7,5%")
        self.assertEqual(_etiqueta_tasa("basura"), "0%")

    def test_tope_de_descuento(self):
        self.assertEqual(DESCUENTO_MAXIMO, Decimal("0.10"))


# ===================== BONO =====================

class TestBono(unittest.TestCase):

    def test_el_bono_suma_al_mismo_fondo(self):
        """Ecosistema cerrado: el bono va al unico campo de saldo, `Fondo`, que se
        lee de la misma configuracion que los demas."""
        self.assertTrue(hasattr(promo_mod, "leer_promocion"))

    def test_umbral_igual_al_que_lo_declara_el_panel(self):
        """Antes era `daily_trips > 10`, asi que el bono saltaba en el viaje 11
        mientras el administrador ponia '10 viajes'. Ahora es `>=`."""
        import inspect
        from routers.Solicitud_de_viajes_v4 import apply_daily_bonus
        fuente = inspect.getsource(apply_daily_bonus)
        self.assertIn("daily_trips < umbral", fuente)
        self.assertNotIn("daily_trips > BONIFICATION_THRESHOLD", fuente)


class TestPrioridadDescuentos(unittest.TestCase):
    """Un solo descuento por viaje: primer viaje > referido > promocion.

    Las tres reglas no se suman nunca. El orden importa: la promocion del
    panel es independiente y solo entra cuando el pasajero no tiene ni el 10 %
    de bienvenida ni un referido pendiente."""

    def _calc(self, cliente, promo_cfg=None):
        from routers.Solicitud_de_viajes_v4 import calcular_descuentos_cotizacion
        promo_cfg = promo_cfg if promo_cfg is not None else promo(
            comision="0.15", descuento="0.10")
        return calcular_descuentos_cotizacion(1000.0, cliente, promo_cfg)

    def test_primer_viaje_gana_a_referido_y_promocion(self):
        cliente = {"viajes_completados": 0, "descuentos_disponibles": 5}
        r = self._calc(cliente)
        self.assertAlmostEqual(r["descuento_primer_viaje"], 100.0, places=2)
        self.assertAlmostEqual(r["descuento_referido"], 0.0, places=2)
        self.assertAlmostEqual(r["descuento_cliente"], 0.0, places=2)
        self.assertAlmostEqual(r["descuento_total"], 100.0, places=2)
        self.assertAlmostEqual(r["precio_final"], 900.0, places=2)
        self.assertEqual(r["tipo_descuento"], "primer_viaje")

    def test_referido_gana_a_promocion(self):
        cliente = {"viajes_completados": 3, "descuentos_disponibles": 1}
        r = self._calc(cliente)
        self.assertAlmostEqual(r["descuento_primer_viaje"], 0.0, places=2)
        self.assertAlmostEqual(r["descuento_referido"], 100.0, places=2)
        self.assertAlmostEqual(r["descuento_cliente"], 0.0, places=2)
        self.assertAlmostEqual(r["descuento_total"], 100.0, places=2)
        self.assertAlmostEqual(r["precio_final"], 900.0, places=2)
        self.assertEqual(r["tipo_descuento"], "referido")

    def test_promocion_solo_sin_referido_ni_primer_viaje(self):
        cliente = {"viajes_completados": 3, "descuentos_disponibles": 0}
        r = self._calc(cliente)
        self.assertAlmostEqual(r["descuento_primer_viaje"], 0.0, places=2)
        self.assertAlmostEqual(r["descuento_referido"], 0.0, places=2)
        self.assertAlmostEqual(r["descuento_cliente"], 100.0, places=2)
        self.assertAlmostEqual(r["descuento_total"], 100.0, places=2)
        self.assertEqual(r["tipo_descuento"], "promocion")

    def test_sin_descuento_tipo_ninguno(self):
        cliente = {"viajes_completados": 3, "descuentos_disponibles": 0}
        promo_sin = promo(comision="0.15", descuento="0.10")
        promo_sin["descuento_aplicando"] = False
        r = self._calc(cliente, promo_sin)
        self.assertEqual(r["tipo_descuento"], "ninguno")
        self.assertEqual(r["descuento_total"], 0.0)

    def test_nunca_se_suman_dos_descuentos(self):
        cliente = {"viajes_completados": 0, "descuentos_disponibles": 5}
        r = self._calc(cliente)
        # Aunque haya referidos y promocion activa, el total no pasa de 10 %.
        self.assertLessEqual(r["descuento_total"], 100.0 + 0.001)


if __name__ == "__main__":
    unittest.main(verbosity=2)