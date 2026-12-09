"""Ingresos / Analytics (fase 3).

La vista existe desde la fase 1 para fijar el menú y el slug `?tab=analytics`.
Los gráficos de ingresos, retención y zonas se completan en la fase 3.
"""

from __future__ import annotations

import streamlit as st

import ui


def render(api, admin_email: str = "") -> None:
    ui.seccion(
        "Ingresos / Analytics",
        "Evolución de ingresos, ticket promedio, zonas y retención.",
    )

    columnas = st.columns(4)
    tarjetas = [
        ("Ingresos del mes", "—", "Cierre contable", "amber", "$"),
        ("Ticket promedio", "—", "Por viaje completado", "emerald", "◈"),
        ("Viajes del mes", "—", "Completados", "sky", "↗"),
        ("Zona top", "—", "Por demanda", "violet", "◎"),
    ]
    for columna, (titulo, valor, detalle, tono, icono) in zip(columnas,
                                                              tarjetas):
        with columna:
            st.markdown(
                ui.tarjeta_metrica(titulo, valor, detalle, tono, icono),
                unsafe_allow_html=True,
            )

    izquierda, derecha = st.columns([2.1, 1])
    with izquierda:
        st.markdown(
            '<div class="rt-card" style="min-height:300px;display:grid;'
            'place-items:center;text-align:center">'
            '<div><div style="font-size:2.2rem;line-height:1">📈</div>'
            '<div class="rt-section-title" style="margin-top:.6rem">'
            "Ingresos y demanda</div>"
            '<div class="rt-card-hint" style="max-width:360px;margin:.4rem auto 0">'
            "Los gráficos Altair de ingresos por día, por zona y por tipo de "
            "vehículo llegan en la fase 3.</div></div></div>",
            unsafe_allow_html=True,
        )

    with derecha:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Ranking de zonas</div>"
            '<div class="rt-section-sub">Barras horizontales por demanda.</div>'
            '<div class="rt-card-hint" style="margin-top:.6rem">'
            "Se alimenta de `/admin/zones` y del histórico de viajes.</div>"
            "</div>",
            unsafe_allow_html=True,
        )

    st.info(
        "La vista ya respeta el rol y el slug `?tab=analytics`. Los endpoints "
        "`/admin/analytics`, `/admin/pasajeros/top` y `/admin/zones` se "
        "conectan en la fase 3."
    )
