"""Regresion de los graficos Altair del panel.

Altair 6 valida el esquema al construir cada objeto: un `format=None` revienta
con `SchemaValidationError` en produccion (Python 3.14 / Render). Estas pruebas
ejercitan los helpers de ejes sin depender de una sesion de Streamlit.
"""

from __future__ import annotations

import os
import sys

import pytest

WEB_ADMIN = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "..", "web_admin"))
if WEB_ADMIN not in sys.path:
    sys.path.insert(0, WEB_ADMIN)

from tabs import analytics  # noqa: E402


pytestmark = pytest.mark.skipif(
    analytics.alt is None,
    reason="Altair no esta instalado en este entorno: %s" % analytics._ERROR_ALTAIR,
)


def test_eje_x_sin_formato_no_pasa_none() -> None:
    """`alt.Axis(format=None)` es invalido en Altair 6."""
    eje = analytics._eje_x()
    assert "format" not in eje.to_dict(validate=True)


def test_eje_x_con_formato_es_valido() -> None:
    eje = analytics._eje_x("%d/%m")
    assert eje.to_dict(validate=True)["format"] == "%d/%m"


def test_eje_y_es_valido() -> None:
    analytics._eje_y().to_dict(validate=True)
