"""Smoke test del panel Streamlit (fase 1).

No habla con el backend: usa un `FakeApi` que devuelve diccionarios vacios.
El objetivo es que las 12 vistas se rendericen sin lanzar excepciones, que es
el criterio 6 del rediseño.
"""

from __future__ import annotations

import os
import sys
import textwrap

import pytest

WEB_ADMIN = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "..", "web_admin"))
if WEB_ADMIN not in sys.path:
    sys.path.insert(0, WEB_ADMIN)

from streamlit.testing.v1 import AppTest  # noqa: E402


VISTAS = [
    "resumen",
    "viajes_criticos",
    "mapa_vivo",
    "viajes",
    "vehiculos",
    "choferes",
    "clientes",
    "billetera",
    "analytics",
    "configuracion",
    "campana",
    "admins",
]


def _script(modulo: str) -> str:
    return textwrap.dedent(
        f"""
        import sys
        sys.path.insert(0, r"{WEB_ADMIN}")

        import streamlit as st

        import ui
        from tabs import {modulo}


        class FakeApi:
            admin_email = "admin@test.local"

            def __getattr__(self, nombre):
                # Las vistas comprueban `if not datos` antes de indexar, asi
                # que un dict vacio es un buen valor por defecto.
                return lambda *args, **kwargs: {{}}


        ui.inyectar_css()
        {modulo}.render(FakeApi(), "admin@test.local")
        """
    )


@pytest.mark.parametrize("modulo", VISTAS)
def test_vista_renderiza_sin_excepcion(modulo: str) -> None:
    at = AppTest.from_string(_script(modulo), default_timeout=30)
    at.run()
    assert not at.exception, "La vista %s lanzó: %s" % (
        modulo, [str(e) for e in at.exception])


def test_app_arranca_en_login_sin_excepcion() -> None:
    """`app.py` debe arrancar y mostrar el login si no hay sesión."""
    at = AppTest.from_file(os.path.join(WEB_ADMIN, "app.py"),
                           default_timeout=30)
    # En AppTest el CookieManager es un mock y devuelve un valor truthy; el
    # flag de logout hace que `_restaurar_sesion` no intente refrescar una
    # sesión inexistente. En un navegador real no hay cookie y pasa lo mismo.
    at.session_state["_logout_en_curso"] = True
    at.run()
    assert not at.exception, [str(e) for e in at.exception]
    # Sin cookie de refresh, la primera pantalla es el formulario de login.
    assert any("Entrar" in str(b.label) for b in at.button)


def test_nav_tiene_las_doce_vistas_y_slugs_unicos() -> None:
    # Se importan los modulos sin ejecutar `app.main()`: app.py llama a main()
    # al final, asi que se lee su fuente para comprobar la tabla de navegacion.
    import ast

    with open(os.path.join(WEB_ADMIN, "app.py"), "r", encoding="utf-8") as fh:
        arbol = ast.parse(fh.read())

    valores: dict[str, object] = {}
    for nodo in arbol.body:
        if isinstance(nodo, ast.Assign):
            for destino in nodo.targets:
                if isinstance(destino, ast.Name):
                    try:
                        valores[destino.id] = ast.literal_eval(nodo.value)
                    except (ValueError, SyntaxError):
                        pass

    slugs = valores.get("TAB_SLUGS") or {}
    assert len(slugs) == 12
    assert len(set(slugs.values())) == 12
    assert "Resumen" in slugs
    assert "Ingresos / Analytics" in slugs
    assert "Mapa en vivo" in slugs
