"""Mapa en vivo de la flota.

La vista usa `/admin/drivers/live` (posicion en Garnet con TTL de 120 s) y
dibuja los marcadores con MapLibre GL JS sobre el estilo Liberty de
OpenFreeMap. El mapa es un archivo estatico (`static/mapa.html`) que recibe
los datos por query string; se refresca cada 10 s con un `st.fragment`.
Para la v1 es suficiente y evita mantener un WebSocket aparte en el panel.
"""

from __future__ import annotations

import json
from urllib.parse import urlencode

import streamlit as st
import streamlit.components.v1 as components

import ui
from api_client import ApiError, ErrorDeRed, explicar_error

TONO_ESTADO = {
    "disponible": "emerald",
    "en_viaje": "amber",
    "ocupado": "rose",
    "desconectado": "slate",
}

ETIQUETA_ESTADO = {
    "disponible": "Disponible",
    "en_viaje": "En viaje",
    "ocupado": "Ocupado",
    "desconectado": "Sin señal",
}


def _hace(segundos) -> str:
    try:
        segundos = int(segundos)
    except (TypeError, ValueError):
        return "sin señal"
    if segundos < 60:
        return "hace %d s" % max(segundos, 0)
    minutos = segundos // 60
    if minutos < 60:
        return "hace %d min" % minutos
    return "hace %d h" % (minutos // 60)


def _url_mapa(choferes: list[dict], permitir_full: bool = True) -> str:
    puntos = [
        {
            "lat": c["lat"],
            "lng": c["lng"],
            "nombre": c.get("nombre") or "Chófer",
            "estado": c.get("estado") or "desconectado",
            "vehiculo": c.get("vehiculo") or "",
            "matricula": c.get("matricula") or "",
            "ultima": _hace(c.get("ultima_conexion_hace")),
            "telefono": c.get("telefono") or "",
        }
        for c in choferes
        if c.get("lat") is not None and c.get("lng") is not None
    ]
    sin_gps = sum(1 for c in choferes if c.get("lat") is None)
    parametros = urlencode({
        "d": json.dumps(puntos, ensure_ascii=False, separators=(",", ":")),
        "s": sin_gps,
        "full": "1" if permitir_full else "0",
    })
    # Se sirve como archivo estatico (no `srcdoc`): MapLibre necesita un
    # origen real para arrancar su worker y descargar los mosaicos vectoriales.
    return "/app/static/mapa.html?" + parametros


def _tarjetas(datos: dict) -> None:
    columnas = st.columns(4)
    tarjetas = [
        ("Disponibles", datos.get("disponibles", 0), "Con GPS reciente",
         "emerald", "●"),
        ("En viaje", datos.get("en_viaje", 0), "Viaje activo",
         "amber", "↗"),
        ("Ocupados", datos.get("ocupados", 0), "Sin aceptar ofertas",
         "rose", "◌"),
        ("Sin señal", datos.get("desconectados", 0), "Sin GPS en 120 s",
         "slate", "○"),
    ]
    for columna, (titulo, valor, detalle, tono, icono) in zip(columnas,
                                                              tarjetas):
        with columna:
            st.markdown(
                ui.tarjeta_metrica(titulo, valor, detalle, tono, icono),
                unsafe_allow_html=True,
            )


def _lista_flota(choferes: list[dict]) -> None:
    if not choferes:
        st.info("No hay chóferes aprobados para mostrar.")
        return

    for c in choferes:
        estado = c.get("estado") or "desconectado"
        tono = TONO_ESTADO.get(estado, "slate")
        etiqueta = ETIQUETA_ESTADO.get(estado, estado)
        detalle = c.get("vehiculo") or "Vehículo sin registrar"
        if c.get("matricula"):
            detalle += " · %s" % c["matricula"]
        ultima = _hace(c.get("ultima_conexion_hace"))
        st.markdown(
            '<div class="rt-card" style="padding:.65rem .8rem">'
            '<div style="display:flex;justify-content:space-between;'
            'align-items:center;gap:.5rem">'
            '<span style="color:#f8fafc;font-weight:600;font-size:.84rem">'
            "%s</span>%s</div>"
            '<div style="color:#94a3b8;font-size:.74rem;margin-top:.25rem">'
            "%s</div>"
            '<div style="color:#64748b;font-size:.7rem;margin-top:.15rem">'
            "%s</div></div>"
            % (ui.esc(c.get("nombre") or "Chófer sin nombre"),
               ui.badge(etiqueta, tono),
               ui.esc(detalle),
               ui.esc("Última señal " + ultima)),
            unsafe_allow_html=True,
        )


def _insertar_mapa(choferes: list[dict], alto: int,
                   permitir_full: bool) -> None:
    url = _url_mapa(choferes, permitir_full=permitir_full)
    if hasattr(st, "iframe"):
        # Streamlit 1.6x recomienda `st.iframe`; en versiones anteriores se
        # mantiene `components.iframe` para no romper el despliegue.
        st.iframe(url, height=alto)
    else:
        components.iframe(url, height=alto, scrolling=False)


def _resumen_compacto(datos: dict) -> None:
    st.markdown(
        '<div class="rt-card" style="display:flex;flex-wrap:wrap;'
        'align-items:center;gap:.5rem;padding:.65rem .85rem">'
        "%s%s%s%s"
        '<span style="color:#64748b;font-size:.74rem;margin-left:auto">'
        "%s chóferes · %s con GPS · %s</span></div>"
        % (
            ui.badge("Disponibles %s" % ui.numero(datos.get("disponibles"), 0),
                     "emerald"),
            ui.badge("En viaje %s" % ui.numero(datos.get("en_viaje"), 0),
                     "amber"),
            ui.badge("Ocupados %s" % ui.numero(datos.get("ocupados"), 0),
                     "rose"),
            ui.badge("Sin señal %s" % ui.numero(datos.get("desconectados"), 0),
                     "slate"),
            ui.numero(datos.get("total"), 0),
            ui.numero(datos.get("con_gps"), 0),
            ui.ahora_cuba().strftime("%H:%M:%S"),
        ),
        unsafe_allow_html=True,
    )


def _cuerpo(api, expandido: bool) -> None:
    try:
        datos = api.drivers_live()
    except (ApiError, ErrorDeRed) as exc:
        st.error("No se pudo cargar la flota: %s" % explicar_error(exc))
        return

    choferes = datos.get("choferes") or []

    if expandido:
        _resumen_compacto(datos)
        st.markdown(
            '<div class="rt-card" style="padding:.7rem .7rem .5rem">'
            '<div class="rt-section-title">La Habana en vivo</div>'
            '<div class="rt-section-sub">%s chóferes · %s con GPS · '
            "actualizado a las %s</div></div>"
            % (ui.numero(datos.get("total"), 0),
               ui.numero(datos.get("con_gps"), 0),
               ui.ahora_cuba().strftime("%H:%M:%S")),
            unsafe_allow_html=True,
        )
        _insertar_mapa(choferes, alto=820, permitir_full=True)
        st.caption(
            "Usa el botón ⛶ del mapa para pantalla completa y Esc para salir. "
            "En este modo el mapa no se refresca solo: pulsa «Actualizar ahora»."
        )
        if st.button("Actualizar ahora", key="mapa_refrescar"):
            # El clic ya vuelve a ejecutar este fragment; no hace falta nada más.
            pass
        return

    _tarjetas(datos)

    izquierda, derecha = st.columns([2.45, 1])
    with izquierda:
        st.markdown(
            '<div class="rt-card" style="padding:.7rem .7rem .5rem">'
            '<div class="rt-section-title">La Habana en vivo</div>'
            '<div class="rt-section-sub">%s chóferes · %s con GPS · '
            "actualizado a las %s</div></div>"
            % (ui.numero(datos.get("total"), 0),
               ui.numero(datos.get("con_gps"), 0),
               ui.ahora_cuba().strftime("%H:%M:%S")),
            unsafe_allow_html=True,
        )
        _insertar_mapa(choferes, alto=560, permitir_full=False)

    with derecha:
        st.markdown(
            '<div class="rt-card"><div class="rt-section-title">Flota</div>'
            '<div class="rt-section-sub">%s con GPS de %s aprobados.</div>'
            "</div>"
            % (ui.numero(datos.get("con_gps"), 0),
               ui.numero(datos.get("total"), 0)),
            unsafe_allow_html=True,
        )
        _lista_flota(choferes)


@st.fragment(run_every=10)
def _auto(api) -> None:
    _cuerpo(api, expandido=False)


@st.fragment
def _expandido(api) -> None:
    _cuerpo(api, expandido=True)


def render(api, admin_email: str = "") -> None:
    ui.seccion(
        "Flota en tiempo real",
        "Estado, ubicación y última señal GPS de los chóferes en La Habana.",
    )
    expandido = st.toggle(
        "Expandir mapa",
        key="mapa_expandido",
        help=("Ocupa todo el ancho y casi toda la pantalla. En este modo el "
              "refresco es manual para no interrumpir la pantalla completa."),
    )
    if expandido:
        _expandido(api)
    else:
        _auto(api)
