"""Ingresos / Analytics: agregados del negocio por rango de fechas.

Todo el calculo vive en el backend (`/admin/analytics`); esta vista solo pinta
tarjetas, graficos Altair y barras CSS. Si el backend todavia no tiene la
migracion de zonas, el desglose por zona se omite sin romper la pantalla.
"""

from __future__ import annotations

from typing import Any

try:
    import altair as alt
except Exception as exc:  # pragma: no cover - depende del entorno de deploy
    # Un fallo de Altair no debe tumbar las otras 11 vistas: solo se pierde
    # el grafico y se muestra el motivo en esta pestana.
    alt = None
    _ERROR_ALTAIR = exc
else:
    _ERROR_ALTAIR = None

import pandas as pd
import streamlit as st

import ui
from api_client import ApiError, explicar_error

RANGOS = {
    "Últimos 7 días": "7d",
    "Últimos 30 días": "30d",
    "Últimos 90 días": "90d",
}

TIPO_VEHICULO = {
    "basico": "Básico",
    "confort": "Confort",
    "triciclo": "Triciclo",
    "moto": "Moto",
}

TONO_SERIE = {
    "Total": "#38bdf8",
    "Completados": "#34d399",
    "Facturado": "#facc15",
}


def _eje_y() -> alt.Axis:
    return alt.Axis(labelColor="#94a3b8", gridColor="#1e293b", title=None)


def _eje_x(formato: str | None = None) -> alt.Axis:
    # Altair 6 valida el esquema: `format=None` no es valido, hay que omitir
    # la clave cuando no se pide un formato.
    extra = {"format": formato} if formato else {}
    return alt.Axis(labelColor="#94a3b8", grid=False, title=None, **extra)


def _grafico_ingresos(dias: list[dict[str, Any]]) -> None:
    if alt is None:
        st.error("No se pudo cargar Altair: %s" % _ERROR_ALTAIR)
        return
    if not dias:
        st.info("No hay viajes en este rango.")
        return
    marco = pd.DataFrame([
        {
            "Día": pd.to_datetime(d.get("dia")),
            "Facturado": float(d.get("facturado") or 0),
            "Ticket": float(d.get("ticket_promedio") or 0),
        }
        for d in dias
    ])
    base = alt.Chart(marco).encode(
        x=alt.X("Día:T", axis=_eje_x("%d/%m")),
        y=alt.Y("Facturado:Q", axis=_eje_y()),
        tooltip=[
            alt.Tooltip("Día:T", title="Día", format="%d/%m/%Y"),
            alt.Tooltip("Facturado:Q", title="Facturado", format=",.0f"),
            alt.Tooltip("Ticket:Q", title="Ticket promedio", format=",.0f"),
        ],
    )
    area = base.mark_area(color="#facc15", opacity=0.14, line=False)
    linea = base.mark_line(color="#facc15", strokeWidth=2.4)
    puntos = base.mark_circle(color="#facc15", size=34)
    st.altair_chart(
        (area + linea + puntos)
        .properties(height=260, background="transparent")
        .configure_view(strokeOpacity=0)
        .configure_axis(domainColor="#334155", tickColor="#334155"),
        use_container_width=True,
    )


def _grafico_viajes(dias: list[dict[str, Any]]) -> None:
    if alt is None:
        st.error("No se pudo cargar Altair: %s" % _ERROR_ALTAIR)
        return
    if not dias:
        return
    marco = pd.DataFrame([
        {
            "Día": pd.to_datetime(d.get("dia")),
            "Total": int(d.get("viajes") or 0),
            "Completados": int(d.get("completados") or 0),
        }
        for d in dias
    ])
    barras = alt.Chart(marco).mark_bar(
        color="#34d399", cornerRadiusTopLeft=4, cornerRadiusTopRight=4,
        opacity=0.85,
    ).encode(
        x=alt.X("Día:T", axis=_eje_x("%d/%m")),
        y=alt.Y("Completados:Q", axis=_eje_y()),
        tooltip=[
            alt.Tooltip("Día:T", title="Día", format="%d/%m/%Y"),
            alt.Tooltip("Completados:Q", title="Completados"),
            alt.Tooltip("Total:Q", title="Total"),
        ],
    )
    linea = alt.Chart(marco).mark_line(
        color="#38bdf8", strokeWidth=2.2,
    ).encode(
        x=alt.X("Día:T", axis=_eje_x("%d/%m")),
        y=alt.Y("Total:Q", axis=_eje_y()),
    )
    st.altair_chart(
        (barras + linea)
        .properties(height=230, background="transparent")
        .configure_view(strokeOpacity=0)
        .configure_axis(domainColor="#334155", tickColor="#334155"),
        use_container_width=True,
    )


def _grafico_horas(horas: list[dict[str, Any]]) -> None:
    if alt is None:
        st.error("No se pudo cargar Altair: %s" % _ERROR_ALTAIR)
        return
    if not horas:
        st.info("Sin datos de demanda por hora.")
        return
    marco = pd.DataFrame([
        {"Hora": int(h.get("hora") or 0),
         "Viajes": int(h.get("viajes") or 0)}
        for h in horas
    ])
    grafico = alt.Chart(marco).mark_bar(
        color="#a78bfa", cornerRadiusTopLeft=4, cornerRadiusTopRight=4,
        opacity=0.9,
    ).encode(
        x=alt.X("Hora:O", axis=_eje_x()),
        y=alt.Y("Viajes:Q", axis=_eje_y()),
        tooltip=[
            alt.Tooltip("Hora:O", title="Hora"),
            alt.Tooltip("Viajes:Q", title="Viajes"),
        ],
    )
    st.altair_chart(
        grafico.properties(height=230, background="transparent")
        .configure_view(strokeOpacity=0)
        .configure_axis(domainColor="#334155", tickColor="#334155"),
        use_container_width=True,
    )


def _tarjetas(resumen: dict, retencion: dict) -> None:
    completados = int(resumen.get("completados") or 0)
    clientes = int(resumen.get("clientes") or 0)
    recurrentes = int(retencion.get("recurrentes") or 0)
    filas = [
        [
            ("Ingresos", ui.dinero(resumen.get("facturado")), "Facturación bruta",
             "amber", "$"),
            ("Ticket promedio", ui.dinero(resumen.get("ticket_promedio")),
             "Por viaje completado", "emerald", "◈"),
            ("Viajes completados", ui.numero(completados, 0),
             "De %s solicitados" % ui.numero(resumen.get("viajes"), 0),
             "sky", "✓"),
            ("Clientes", ui.numero(clientes, 0),
             "%s recurrentes" % ui.numero(recurrentes, 0), "violet", "👤"),
        ],
    ]
    for fila in filas:
        columnas = st.columns(len(fila))
        for columna, (titulo, valor, detalle, tono, icono) in zip(columnas,
                                                                  fila):
            with columna:
                st.markdown(
                    ui.tarjeta_metrica(titulo, valor, detalle, tono, icono),
                    unsafe_allow_html=True,
                )


def _barras(titulo: str, filas: list[dict], campo: str, etiqueta: str,
            tono: str, transformar=None) -> None:
    if not filas:
        st.info("Sin datos para %s." % titulo.lower())
        return
    maximo = max(float(f.get(campo) or 0) for f in filas) or 1
    for fila in filas:
        nombre = etiqueta(fila) if callable(etiqueta) else str(
            fila.get(etiqueta) or "—")
        if transformar:
            nombre = transformar(nombre)
        detalle = "%s viajes · %s" % (
            ui.numero(fila.get("viajes"), 0),
            ui.dinero(fila.get("facturado")),
        )
        st.markdown(
            ui.barra_zona(nombre, float(fila.get(campo) or 0), maximo,
                          detalle, tono),
            unsafe_allow_html=True,
        )


def _top_pasajeros(filas: list[dict]) -> None:
    if not filas:
        st.info("Todavía no hay pasajeros con viajes completados.")
        return
    ui.tabla([
        {
            "Pasajero": p.get("nombre") or "—",
            "Teléfono": p.get("telefono") or "—",
            "Viajes": p.get("viajes", 0),
            "Facturado": ui.dinero(p.get("facturado")),
            "Km": ui.numero(p.get("km"), 1),
        }
        for p in filas
    ], altura=min(420, 42 + 35 * len(filas)))


def render(api, admin_email: str = "") -> None:
    # El nombre de la sección ya lo pinta el topbar del panel.
    ui.seccion(
        "Rendimiento del negocio",
        "Evolución de ingresos, demanda, zonas y pasajeros por rango.",
    )

    col_rango, _ = st.columns([1.1, 3])
    with col_rango:
        etiqueta_rango = st.selectbox(
            "Rango", list(RANGOS), index=1, key="analytics:rango")
    rango = RANGOS[etiqueta_rango]

    try:
        datos = ui.cargar("analytics:%s" % rango, 60,
                          lambda: api.analytics(rango))
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    resumen = datos.get("resumen") or {}
    retencion = datos.get("retencion") or {}
    dias = datos.get("por_dia") or []
    horas = datos.get("por_hora") or []
    tipos = datos.get("por_tipo_vehiculo") or []
    pagos = datos.get("por_pago") or []
    zonas = datos.get("por_zona") or []
    top = datos.get("top_pasajeros") or []

    _tarjetas(resumen, retencion)
    st.markdown('<div style="height:.4rem"></div>', unsafe_allow_html=True)

    izquierda, derecha = st.columns([2.2, 1])
    with izquierda:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Ingresos por día</div>"
            '<div class="rt-section-sub">%s al %s.</div></div>'
            % (ui.esc(datos.get("desde") or "—"),
               ui.esc(datos.get("hasta") or "—")),
            unsafe_allow_html=True,
        )
        _grafico_ingresos(dias)
    with derecha:
        clientes = int(resumen.get("clientes") or 0)
        recurrentes = int(retencion.get("recurrentes") or 0)
        st.markdown(
            '<div class="rt-card" style="text-align:center">'
            '<div class="rt-section-title">Clientes recurrentes</div>'
            "%s"
            '<div class="rt-card-hint">%s de %s clientes con 2+ viajes</div>'
            "</div>"
            % (ui.donut(recurrentes, clientes, "Recurrentes", "violet"),
               ui.numero(recurrentes, 0), ui.numero(clientes, 0)),
            unsafe_allow_html=True,
        )
        st.markdown(
            '<div class="rt-card">'
            '<div class="rt-section-title">Flota y distancia</div>'
            '<div class="rt-card-value">%s</div>'
            '<div class="rt-card-hint">%s chóferes · %s km completados</div>'
            "</div>"
            % (ui.numero(resumen.get("choferes"), 0),
               ui.numero(resumen.get("choferes"), 0),
               ui.numero(resumen.get("km"), 1)),
            unsafe_allow_html=True,
        )

    col_viajes, col_horas = st.columns(2)
    with col_viajes:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Viajes por día</div>"
            '<div class="rt-section-sub">Barras: completados. Línea: total.'
            "</div></div>",
            unsafe_allow_html=True,
        )
        _grafico_viajes(dias)
    with col_horas:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Demanda por hora</div>"
            '<div class="rt-section-sub">Solicitudes agrupadas por hora.'
            "</div></div>",
            unsafe_allow_html=True,
        )
        _grafico_horas(horas)

    col_tipos, col_pagos = st.columns(2)
    with col_tipos:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Por tipo de vehículo</div>"
            '<div class="rt-section-sub">Viajes solicitados en el rango.'
            "</div></div>",
            unsafe_allow_html=True,
        )
        _barras("tipo de vehículo", tipos, "viajes", "tipo", "sky",
                lambda v: TIPO_VEHICULO.get(v, v.title()))
    with col_pagos:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Métodos de pago</div>"
            '<div class="rt-section-sub">Preferencia de los pasajeros.'
            "</div></div>",
            unsafe_allow_html=True,
        )
        _barras("métodos de pago", pagos, "viajes", "metodo", "emerald")

    col_zonas, col_top = st.columns(2)
    with col_zonas:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Zonas con más demanda</div>"
            '<div class="rt-section-sub">Según el polígono de recogida.'
            "</div></div>",
            unsafe_allow_html=True,
        )
        if not datos.get("zonas_disponibles", True):
            st.info("La tabla de zonas aún no está migrada en el backend.")
        else:
            _barras("zonas", zonas, "viajes", "zona", "amber")
    with col_top:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Top pasajeros</div>"
            '<div class="rt-section-sub">Por viajes completados.</div></div>',
            unsafe_allow_html=True,
        )
        _top_pasajeros(top)
