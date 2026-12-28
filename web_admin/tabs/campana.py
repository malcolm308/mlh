"""Gestion de la campana "Sabado de RapiTaxi".

Aqui se lanza la campana masiva que reparte saldo promocional a todos los
clientes y se administra la campana vigente: editar montos, alargar la
caducidad y suspender/reanudar. Es independiente de las promociones
comerciales de `configuracion.py`.
"""

from __future__ import annotations

import streamlit as st

import ui
from api_client import ApiError, explicar_error

TITULO_PROMO_POR_DEFECTO = "¡Hoy es sábado y el cuerpo lo sabe!"


def render(api, admin_email: str = "") -> None:
    st.header("Gestion de Promociones")
    st.caption(
        "Campana 'Sabado de RapiTaxi': saldo promocional por cliente, con "
        "expiracion y bono al chofer. El Fondo del cliente no se toca. "
        "El saldo cubre como maximo el 50 % del precio en carreras cortas, "
        "el 80 % en medias y el 100 % en largas (se configura en "
        "Promociones y tarifas)."
    )

    try:
        estado = api.promos_estado()
    except ApiError as exc:
        st.error(explicar_error(exc))
        estado = {}

    activa = bool(estado.get("campana_promocional_activa"))
    suspendida = bool(estado.get("suspendida"))
    expira = estado.get("fecha_expiracion")
    afectados = int(estado.get("clientes_afectados") or 0)
    con_saldo = int(estado.get("clientes_con_saldo") or 0)
    saldo_total = estado.get("saldo_promocional_total") or 0

    c1, c2, c3, c4 = st.columns(4)
    c1.metric("Clientes afectados", afectados)
    c2.metric("Con saldo vigente", con_saldo)
    c3.metric("Saldo total en juego", ui.dinero(saldo_total))
    if suspendida:
        c4.metric("Estado", "SUSPENDIDA")
    elif activa:
        c4.metric("Estado", "ACTIVA")
    else:
        c4.metric("Estado", "INACTIVA")

    if expira:
        st.info("Promocion Activa hasta: %s" % ui.fecha_hora(expira))
    else:
        st.warning("No hay promocion masiva lanzada.")

    if suspendida:
        st.warning(
            "La promocion esta SUSPENDIDA: los clientes conservan su saldo "
            "guardado pero no se gasta ni se paga el bono del chofer hasta "
            "reanudarla."
        )

    if estado.get("titulo_promo"):
        st.caption("Titulo actual de la promocion: «%s»"
                   % estado.get("titulo_promo"))

    if estado.get("monto_cliente"):
        st.caption(
            "Ultima campana: %.2f CUP por cliente, bono al chofer %.2f CUP, "
            "lanzada por %s el %s."
            % (float(estado.get("monto_cliente") or 0),
               float(estado.get("monto_bono_chofer") or 0),
               estado.get("lanzada_por") or "-",
               ui.fecha_hora(estado.get("lanzada_at")))
        )
        if activa:
            st.caption(
                "Los clientes que se registren mientras la campana este activa "
                "reciben automaticamente el saldo y el bono del chofer, sin "
                "tener que lanzarla de nuevo."
            )

    # ------------------------------------------------------------------
    # Editar la campana vigente (montos, titulo, caducidad y suspension)
    # ------------------------------------------------------------------
    hay_campana = bool(expira) or float(estado.get("monto_cliente") or 0) > 0
    if hay_campana:
        st.divider()
        st.subheader("Editar promocion vigente")
        st.caption(
            "Los cambios aplican a todos los clientes. Editar el saldo lo "
            "ajusta por la diferencia: lo que cada cliente ya gasto se "
            "respeta. Los viajes ya cerrados no se recalculan."
        )
        with st.form("form_editar_promo"):
            ed_monto = st.number_input(
                "Saldo promocional por cliente (CUP)",
                min_value=0.01, step=10.0,
                value=max(0.01, float(estado.get("monto_cliente") or 100.0)),
                format="%.2f", key="ed_monto_cliente")
            ed_bono = st.number_input(
                "Bono al chofer por viaje (CUP)",
                min_value=0.0, step=10.0,
                value=max(0.0, float(estado.get("monto_bono_chofer") or 0.0)),
                format="%.2f", key="ed_monto_bono")
            ed_titulo = st.text_input(
                "Titulo/Mensaje de la promocion",
                value=estado.get("titulo_promo") or TITULO_PROMO_POR_DEFECTO,
                max_chars=200, key="ed_titulo_promo")
            ed_horas = st.number_input(
                "Extender caducidad (horas, 0 = no cambiar)",
                min_value=0.0, step=1.0, value=0.0, format="%.1f",
                key="ed_horas_extension",
                help="Se suma a la fecha de caducidad actual; si ya vencio, "
                     "la nueva caducidad cuenta desde ahora.")
            guardar_edicion = st.form_submit_button(
                "Guardar cambios", use_container_width=True)

        if guardar_edicion:
            payload = {
                "monto_cliente": round(float(ed_monto), 2),
                "monto_bono_chofer": round(float(ed_bono), 2),
                "titulo_promo": ed_titulo,
            }
            if float(ed_horas) > 0:
                payload["horas_extension"] = float(ed_horas)
            try:
                api.editar_promo(payload)
            except ApiError as exc:
                st.error(explicar_error(exc))
            else:
                ui.flash("success", "Promocion actualizada.")
                ui.invalidar("configuracion")
                st.rerun()

        col_s, col_r = st.columns(2)
        if suspendida:
            if col_s.button("Reanudar promocion", use_container_width=True):
                try:
                    api.reanudar_promo()
                except ApiError as exc:
                    st.error(explicar_error(exc))
                else:
                    ui.flash("success", "Promocion reanudada.")
                    ui.invalidar("configuracion")
                    st.rerun()
        else:
            if col_s.button("Suspender promocion", use_container_width=True):
                try:
                    api.suspender_promo()
                except ApiError as exc:
                    st.error(explicar_error(exc))
                else:
                    ui.flash(
                        "success",
                        "Promocion suspendida: el saldo se conserva y no se "
                        "gasta hasta reanudar.")
                    ui.invalidar("configuracion")
                    st.rerun()

    st.divider()
    st.subheader("Lanzar Promocion Masiva")

    with st.form("form_lanzar_promo"):
        titulo_promo = st.text_input(
            "Titulo/Mensaje de la Promocion",
            value=estado.get("titulo_promo") or TITULO_PROMO_POR_DEFECTO,
            max_chars=200,
            help="Texto que vera el cliente en el dialogo de la app.")
        monto_cliente = st.number_input(
            "Saldo promocional por cliente (CUP)",
            min_value=0.01, value=100.0, step=10.0, format="%.2f")
        monto_bono_chofer = st.number_input(
            "Bono al chofer por viaje (CUP)",
            min_value=0.0, value=50.0, step=10.0, format="%.2f")
        horas_expiracion = st.number_input(
            "Horas de expiracion", min_value=1.0, value=24.0, step=1.0,
            format="%.1f")
        lanzar = st.form_submit_button("Lanzar Promocion Masiva",
                                       use_container_width=True)

    if lanzar:
        try:
            res = api.lanzar_promo(monto_cliente, monto_bono_chofer,
                                   horas_expiracion, titulo_promo)
        except ApiError as exc:
            st.error(explicar_error(exc))
        else:
            st.success(
                "Promocion lanzada: %s clientes afectados, vence el %s."
                % (res.get("clientes_afectados"),
                   ui.fecha_hora(res.get("fecha_expiracion"))))
            st.caption("Titulo enviado: %s" % (res.get("titulo_promo") or ""))
            ui.invalidar("configuracion")
            st.rerun()
