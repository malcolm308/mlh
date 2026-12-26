"""Pestana "App del chofer": cuantos telefonos van en cada version.

Fuente: los pings de version que la app manda al backend al abrir
(`GET /app/version` se registra en `ota_ping`). Sin identidad por telefono:
el conteo es una APROXIMACION por IP distinta en la ventana elegida.
"""
from __future__ import annotations

import streamlit as st

from api_client import ApiError, explicar_error
from ui import cargar, seccion


def render(api, admin_email: str = "") -> None:
    seccion(
        "App del chofer",
        "Cuantos telefonos van en cada version de la app del chofer, segun "
        "los pings de version que manda al abrir. Es una aproximacion por "
        "IP distinta: un telefono con IP movil puede contar mas de una vez.",
    )

    dias = st.select_slider(
        "Ventana", options=[1, 3, 7, 15, 30], value=7)

    try:
        datos = cargar("versiones_app_%d" % dias, 60,
                       lambda: api.versiones_app(dias))
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    total = datos.get("telefonos_aprox_total") or 0
    pings = datos.get("pings") or 0
    st.caption(
        "Ventana de %d dias  ·  ~%d telefonos distintos  ·  %d pings "
        "registrados." % (datos.get("ventana_dias") or dias, total, pings))

    filas = datos.get("resumen") or []
    if not filas:
        st.info(
            "Todavia no hay pings registrados. Los pings empiezan a "
            "acumularse desde que el backend se redesplego con este "
            "registro; en ~1 dia habra datos solidos."
        )
        return

    tabla = [{
        "Version": f.get("version"),
        "versionCode": f.get("version_codigo"),
        "Telefonos": f.get("telefonos"),
        "Identificados": f.get("identificados"),
        "Por IP (aprox)": f.get("anonimos"),
        "Pings": f.get("pings"),
        "Ultimo ping": (f.get("ultimo_ping") or "-"),
    } for f in filas]
    st.dataframe(tabla, use_container_width=True, hide_index=True)

    identificados = datos.get("identificados") or []
    if identificados:
        st.subheader("Choferes identificados")
        st.caption(
            "Apps 1.0.61+: cada chofer con su version exacta. Los que "
            "aparecen como 'Por IP (aprox)' todavia no reportan identidad.")
        tabla_id = [{
            "Chofer": d.get("nombre"),
            "Telefono": d.get("telefono") or "-",
            "Version": d.get("version"),
            "versionCode": d.get("version_codigo"),
            "Ultimo ping": (d.get("ultimo_ping") or "-"),
        } for d in identificados]
        st.dataframe(tabla_id, use_container_width=True, hide_index=True)

    ultima = filas[0] if filas else None
    if ultima:
        actualizados = 0
        for f in filas:
            version_code = f.get("version_codigo") or 0
            if version_code >= (filas[0].get("version_codigo") or 0):
                actualizados += f.get("telefonos_aprox") or 0
        st.caption(
            "En la version mas reciente (%s): ~%d telefonos (~%.0f%% de los "
            "que reportaron)." % (ultima.get("version"), actualizados,
                                  100.0 * actualizados / max(total, 1))
        )
