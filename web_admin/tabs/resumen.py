"""Resumen operativo del día.

Es la primera vista del panel rediseñado. Usa solo endpoints que ya existen
(`/admin/trips/resumen`, `/admin/trips/diarios`, `/admin/choferes/top` y
`/admin/trips/active`) para que la fase 1 no dependa de backend nuevo.
"""

from __future__ import annotations

from typing import Any

try:
    import altair as alt
except Exception as exc:  # pragma: no cover - depende del entorno de deploy
    # Un Altair incompatible no debe tumbar el panel entero: el resto de la
    # vista (tarjetas, top de chóferes, viajes activos) sigue funcionando.
    alt = None
    _ERROR_ALTAIR = exc
else:
    _ERROR_ALTAIR = None

import pandas as pd
import streamlit as st

import ui
from api_client import ApiError, explicar_error


def _tarjetas(resumen: dict) -> None:
    completados = float(resumen.get("completados") or 0)
    facturado = float(resumen.get("facturado") or 0)
    ticket = (facturado / completados) if completados else 0
    filas = [
        [
            ("Viajes hoy", resumen.get("viajes", 0), "Solicitudes del día",
             "accent", "🚕"),
            ("Completados", resumen.get("completados", 0), "Viajes finalizados",
             "emerald", "✓"),
            ("Activos", resumen.get("activos", 0), "En curso ahora",
             "sky", "●"),
            ("Facturado", ui.dinero(resumen.get("facturado")),
             "Ingreso bruto", "amber", "$"),
        ],
        [
            ("Chóferes", resumen.get("choferes", 0), "Con viajes completados",
             "violet", "🧑‍✈️"),
            ("Ticket promedio", ui.dinero(ticket),
             "Por viaje completado", "emerald", "◈"),
            ("Km completados", ui.numero(resumen.get("km"), 1),
             "Distancia recorrida", "sky", "↗"),
            ("Cancelados", resumen.get("cancelados", 0), "Viajes cancelados",
             "rose", "✕"),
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


def _grafico(dias: list[dict[str, Any]]) -> None:
    if alt is None:
        st.error("No se pudo cargar Altair: %s" % _ERROR_ALTAIR)
        return
    if not dias:
        st.info("Todavía no hay viajes en los últimos días.")
        return

    marco = pd.DataFrame([
        {
            "Día": pd.to_datetime(f.get("dia")),
            "Total": int(f.get("total") or 0),
            "Completados": int(f.get("completados") or 0),
        }
        for f in dias
    ])
    largo = marco.melt("Día", var_name="Serie", value_name="Viajes")

    base = alt.Chart(largo).encode(
        x=alt.X(
            "Día:T",
            title=None,
            axis=alt.Axis(format="%d/%m", labelColor="#94a3b8", grid=False),
        ),
        y=alt.Y(
            "Viajes:Q",
            title=None,
            axis=alt.Axis(labelColor="#94a3b8", gridColor="#1e293b"),
        ),
        color=alt.Color(
            "Serie:N",
            scale=alt.Scale(
                domain=["Total", "Completados"],
                range=["#facc15", "#34d399"],
            ),
            legend=alt.Legend(
                title=None, orient="top", labelColor="#cbd5e1",
            ),
        ),
        tooltip=[
            alt.Tooltip("Día:T", title="Día", format="%d/%m/%Y"),
            alt.Tooltip("Serie:N", title="Serie"),
            alt.Tooltip("Viajes:Q", title="Viajes"),
        ],
    )
    area = base.mark_area(opacity=0.12, line=False)
    linea = base.mark_line(strokeWidth=2.4)
    puntos = base.mark_circle(size=42)
    grafico = (
        (area + linea + puntos)
        .properties(height=270, background="transparent")
        .configure_view(strokeOpacity=0)
        .configure_axis(domainColor="#334155", tickColor="#334155")
    )
    st.altair_chart(grafico, use_container_width=True)


def _top_choferes(datos: dict) -> None:
    choferes = datos.get("choferes") or []
    if not choferes:
        st.info("No hay chóferes con viajes completados hoy.")
        return

    maximo = max(float(c.get("viajes") or 0) for c in choferes) or 1
    for c in choferes:
        nombre = c.get("nombre") or "Chófer sin nombre"
        viajes = float(c.get("viajes") or 0)
        st.markdown(
            ui.barra_zona(
                nombre,
                viajes,
                maximo,
                "%s · %s km" % (ui.dinero(c.get("facturado")),
                                ui.numero(c.get("km"), 1)),
                "emerald",
            ),
            unsafe_allow_html=True,
        )


def _viajes_activos(datos: dict) -> None:
    viajes = datos.get("viajes") or []
    if not viajes:
        st.info("No hay viajes activos en este momento.")
        return

    for v in viajes[:6]:
        estado = str(v.get("status") or "")
        st.markdown(
            '<div class="rt-card" style="padding:.8rem 1rem">'
            '<div style="display:flex;justify-content:space-between;gap:.6rem;'
            'align-items:center">'
            '<b style="color:#f8fafc;font-size:.86rem">%s → %s</b>%s</div>'
            '<div style="color:#94a3b8;font-size:.76rem;margin-top:.35rem">'
            "%s · %s</div></div>"
            % (
                ui.esc(ui.recortar(v.get("request_address"), 28)),
                ui.esc(ui.recortar(v.get("dropoff_address"), 28)),
                ui.badge_estado(estado),
                ui.esc(v.get("driver_name") or "Sin chófer"),
                ui.esc(ui.fecha_hora(v.get("requested_at"))),
            ),
            unsafe_allow_html=True,
        )


def render(api, admin_email: str = "") -> None:
    ui.seccion(
        "Resumen operativo",
        "Estado del día en tiempo real: viajes, ingresos y flota.",
    )

    try:
        resumen = ui.cargar("resumen_dia", 30, api.ping)
        diarios = ui.cargar("resumen:diarios:7", 60,
                            lambda: api.viajes_diarios(7))
        top = ui.cargar("resumen:top:5", 60,
                        lambda: api.choferes_top(limite=5))
        activos = ui.cargar("resumen:activos", 20, api.viajes_activos)
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    _tarjetas(resumen)
    st.markdown('<div style="height:.4rem"></div>', unsafe_allow_html=True)

    izquierda, derecha = st.columns([2.15, 1])
    with izquierda:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Viajes de los últimos 7 días</div>"
            '<div class="rt-section-sub">Total solicitado y completados.</div>'
            "</div>",
            unsafe_allow_html=True,
        )
        _grafico(diarios.get("dias") or [])

    with derecha:
        total = float(resumen.get("viajes") or 0)
        completados = float(resumen.get("completados") or 0)
        st.markdown(
            '<div class="rt-card" style="text-align:center">'
            '<div class="rt-section-title">Tasa de finalización</div>'
            "%s"
            '<div class="rt-card-hint">%s de %s viajes completados</div>'
            "</div>"
            % (ui.donut(completados, total, "Completados", "emerald"),
               ui.numero(completados, 0), ui.numero(total, 0)),
            unsafe_allow_html=True,
        )
        st.markdown(
            '<div class="rt-card">'
            '<div class="rt-section-title">Flota activa</div>'
            '<div class="rt-card-value">%s</div>'
            '<div class="rt-card-hint">Chóferes con viajes hoy</div>'
            "</div>" % ui.numero(resumen.get("choferes"), 0),
            unsafe_allow_html=True,
        )

    abajo_izq, abajo_der = st.columns(2)
    with abajo_izq:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Top chóferes del día</div>"
            '<div class="rt-section-sub">Por viajes completados.</div></div>',
            unsafe_allow_html=True,
        )
        _top_choferes(top)

    with abajo_der:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">'
            "Viajes activos</div>"
            '<div class="rt-section-sub">Los más recientes.</div></div>',
            unsafe_allow_html=True,
        )
        _viajes_activos(activos)
