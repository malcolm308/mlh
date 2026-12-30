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


def _porcentaje(valor, defecto: float = 0.0) -> float:
    """Fraccion 0..1 de la API -> porcentaje 0..100 para mostrar en el panel."""
    if valor is None:
        return defecto
    try:
        return round(float(valor) * 100.0, 2)
    except (TypeError, ValueError):
        return defecto


def _numero(valor, defecto: float = 0.0) -> float:
    try:
        return float(valor)
    except (TypeError, ValueError):
        return defecto


def render(api, admin_email: str = "") -> None:
    st.header("Gestion de Promociones")

    try:
        estado = api.promos_estado()
    except ApiError as exc:
        st.error(explicar_error(exc))
        estado = {}

    tope_corto = _porcentaje(estado.get("promo_tope_corto"), 50.0)
    tope_medio = _porcentaje(estado.get("promo_tope_medio"), 80.0)
    tope_largo = _porcentaje(estado.get("promo_tope_largo"), 100.0)
    km_corto = _numero(estado.get("coef_corto_km"), 3.0)
    km_medio = _numero(estado.get("coef_medio_km"), 10.0)

    st.caption(
        "Campana 'Sabado de RapiTaxi': saldo promocional por cliente, con "
        "expiracion y bono al chofer. El Fondo del cliente no se toca. "
        "El saldo cubre como maximo el %.0f %% del precio en carreras cortas "
        "(hasta %.1f km), el %.0f %% en medias (hasta %.1f km) y el %.0f %% "
        "en largas. Esos porcentajes se editan abajo."
        % (tope_corto, km_corto, tope_medio, km_medio, tope_largo)
    )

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
    # Cobertura del saldo promocional segun la distancia del viaje
    # ------------------------------------------------------------------
    st.divider()
    st.subheader("Cobertura del saldo promocional segun el viaje")
    st.caption(
        "Porcentaje maximo del precio del viaje que puede cubrir el saldo de "
        "la promocion masiva segun la distancia. Los limites de km (%.1f km "
        "para cortas, %.1f km para medias) se cambian en Promociones y "
        "tarifas. Solo afecta al saldo promocional: la tarifa base, los km, "
        "el tiempo y los descuentos no cambian."
        % (km_corto, km_medio)
    )
    with st.form("form_topes_promo"):
        tp1, tp2, tp3 = st.columns(3)
        t_corto = tp1.number_input(
            f"Carreras cortas (hasta {km_corto:.1f} km) %",
            min_value=0.0, max_value=100.0, step=5.0,
            value=float(tope_corto), format="%.1f",
            key="tope_promo_corto")
        t_medio = tp2.number_input(
            f"Carreras medias (hasta {km_medio:.1f} km) %",
            min_value=0.0, max_value=100.0, step=5.0,
            value=float(tope_medio), format="%.1f",
            key="tope_promo_medio")
        t_largo = tp3.number_input(
            f"Carreras largas (mas de {km_medio:.1f} km) %",
            min_value=0.0, max_value=100.0, step=5.0,
            value=float(tope_largo), format="%.1f",
            key="tope_promo_largo")
        guardar_topes = st.form_submit_button("Guardar porcentajes")

    if guardar_topes:
        try:
            api.guardar_topes_promo({
                "promo_tope_corto": round(float(t_corto) / 100.0, 4),
                "promo_tope_medio": round(float(t_medio) / 100.0, 4),
                "promo_tope_largo": round(float(t_largo) / 100.0, 4),
            })
        except ApiError as exc:
            st.error(explicar_error(exc))
        else:
            ui.flash("success", "Cobertura del saldo actualizada.")
            ui.invalidar("configuracion")
            st.rerun()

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

        col_reanudar, col_suspender, col_cancelar = st.columns(3)
        if col_reanudar.button(
                "Reanudar promocion", use_container_width=True,
                disabled=not suspendida):
            try:
                api.reanudar_promo()
            except ApiError as exc:
                st.error(explicar_error(exc))
            else:
                ui.flash("success", "Promocion reanudada.")
                ui.invalidar("configuracion")
                st.rerun()
        if col_suspender.button(
                "Suspender promocion", use_container_width=True,
                disabled=suspendida):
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

        confirmar_cancelar = col_cancelar.checkbox(
            "Confirmo borrar el saldo promocional de todos los clientes",
            key="confirmar_cancelar_promo",
        )
        if col_cancelar.button(
                "Cancelar promocion", use_container_width=True,
                disabled=not confirmar_cancelar):
            try:
                api.cancelar_promo()
            except ApiError as exc:
                st.error(explicar_error(exc))
            else:
                ui.flash(
                    "success",
                    "Promocion cancelada y saldo promocional borrado.")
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
