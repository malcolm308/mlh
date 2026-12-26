"""Pestana "Multiplicadores por zona (La Habana)" del panel.

Demanda dinamica: los 15 municipios de La Habana con su multiplicador
vigente (0.00-1.50, paso 0.01), el modo (manual/automatic), las metricas
de los 2 criterios del modo automatico (choferes en la zona y carreras en
la ultima hora) y la ultima actualizacion.

Los viajes ya solicitados NO cambian: su multiplicador quedo congelado al
pedirse (`surge_multiplier_applied` en `trips`).
"""
from __future__ import annotations

import streamlit as st

import ui
from api_client import ApiError, explicar_error
from ui import flash, invalidar, seccion


def _tarjeta_zona(api, zona: dict) -> None:
    code = zona["zone_id"]
    nombre = zona.get("name") or code
    modo = zona.get("mode") or "manual"
    activa = zona.get("active", True)
    mult_actual = float(zona.get("multiplier") or 1.0)

    etiqueta_modo = "Automatico" if modo == "automatic" else "Manual"
    st.markdown(
        "**%s** · modo %s · %s"
        % (nombre,
           "🟢 Automatico" if modo == "automatic" else "🔵 Manual",
           "activa" if activa else "INACTIVA (multiplicador 1.00)")
    )

    col_a, col_b, col_c, col_d = st.columns([1.2, 1, 1, 2])
    with col_a:
        if modo == "automatic":
            st.number_input(
                "Multiplicador (automatico)",
                min_value=0.5,
                max_value=1.5,
                step=0.01,
                value=mult_actual,
                disabled=True,
                key="mult_%s" % code,
            )
            st.caption("Calculado por el backend. Cambia a manual para editar.")
        else:
            nuevo = st.number_input(
                "Multiplicador (0.50-1.50)",
                min_value=0.5,
                max_value=1.5,
                step=0.01,
                value=mult_actual,
                key="mult_%s" % code,
            )
            if st.button("Guardar", key="guardar_%s" % code):
                try:
                    api.surge_fijar_multiplicador(code, round(nuevo, 2))
                except ApiError as exc:
                    st.error(explicar_error(exc))
                else:
                    flash("success", "Multiplicador de %s fijado en %.2f. "
                          "Solo afecta a los viajes NUEVOS."
                          % (nombre, round(nuevo, 2)))
                    invalidar("surge_zonas")
                    st.rerun()
    with col_b:
        st.caption("Choferes en zona")
        st.write("%d" % (zona.get("drivers_in_zone") or 0))
    with col_c:
        st.caption("Carreras ultima hora")
        st.write("%d" % (zona.get("rides_last_hour") or 0))
    with col_d:
        st.caption("Ultima actualizacion")
        actualizado = zona.get("updated_at")
        por = zona.get("updated_by") or "-"
        st.write("%s (por %s)" % (actualizado or "-", por))

    col_modo, col_hist = st.columns([1, 2])
    with col_modo:
        nuevo_modo = "automatic" if modo == "manual" else "manual"
        if st.button(
                "Cambiar a %s" % ("manual" if modo == "automatic" else "automatico"),
                key="modo_%s" % code):
            try:
                api.surge_fijar_modo(code, nuevo_modo)
            except ApiError as exc:
                st.error(explicar_error(exc))
            else:
                flash("success", "%s ahora en modo %s." % (nombre, nuevo_modo))
                invalidar("surge_zonas")
                st.rerun()
    with col_hist:
        with st.expander("Pesos del modo automatico"):
            pesos = zona.get("weights") or {}
            w_c = float(pesos.get("carreras", 0.6))
            w_h = float(pesos.get("choferes", 0.4))
            st.caption(
                "Cuanto pesa cada criterio al recalcular esta zona "
                "(se normalizan entre si). Por defecto 0.6 / 0.4.")
            n_c = st.number_input(
                "Peso carreras", min_value=0.0, max_value=1.0, step=0.1,
                value=w_c, key="wc_%s" % code)
            n_h = st.number_input(
                "Peso choferes", min_value=0.0, max_value=1.0, step=0.1,
                value=w_h, key="wh_%s" % code)
            if st.button("Guardar pesos", key="pesos_%s" % code):
                try:
                    api.surge_fijar_pesos(code, n_c, n_h)
                except ApiError as exc:
                    st.error(explicar_error(exc))
                else:
                    flash("success",
                          "Pesos de %s: carreras %.1f / choferes %.1f."
                          % (nombre, n_c, n_h))
                    invalidar("surge_zonas")
                    st.rerun()
        with st.expander("Historial de cambios"):
            try:
                datos = api.surge_historial(code)
            except ApiError as exc:
                st.error(explicar_error(exc))
                datos = {}
            filas = datos.get("historial") or []
            if not filas:
                st.caption("Sin cambios registrados.")
            for fila in filas[:15]:
                st.caption(
                    "%s  ·  ×%.2f  ·  %s  ·  %s"
                    % (fila.get("created_at") or "-",
                       float(fila.get("multiplier") or 1.0),
                       "automatico" if fila.get("mode") == "automatic"
                       else "manual",
                       fila.get("reason") or "")
                )

    st.divider()


def render(api, admin_email: str = "") -> None:
    seccion(
        "Multiplicadores por zona (La Habana)",
        "Demanda dinamica: el multiplicador se aplica SOLO a la tarifa base "
        "del tipo de vehiculo, dentro de la formula de siempre. Fuera de los "
        "15 municipios no aplica (multiplicador 1.00). Los viajes ya "
        "solicitados conservan el valor congelado al pedirse.",
    )

    # Forzar reciclaje automatico de todas las zonas en modo automatic.
    col_a, col_b = st.columns(2)
    with col_a:
        if st.button("Forzar recclculo automatico ahora"):
            try:
                datos = api.surge_recalcular()
            except ApiError as exc:
                st.error(explicar_error(exc))
            else:
                hechos = datos.get("actualizados") or []
                if hechos:
                    detalle = ", ".join(
                        "%s x%.2f" % (z.get("name") or z.get("zone_id"),
                                      float(z.get("multiplier") or 1.0))
                        for z in hechos)
                    flash("success", "Recalculo aplicado: %s" % detalle)
                else:
                    flash("success", "No hay zonas en modo automatico.")
                invalidar("surge_zonas")
                st.rerun()
    with col_b:
        # Interruptor global de apagado: todas las zonas a 1.00. Con
        # confirmacion en dos pasos para no apagar la demanda sin querer.
        confirmar_reset = st.checkbox(
            "Confirmo: apagar la demanda en todas las zonas",
            key="confirmar_reset_demanda")
        if st.button(
                "Desactivar demanda (todas a 1.00)",
                disabled=not confirmar_reset):
            try:
                datos = api.surge_reset()
            except ApiError as exc:
                st.error(explicar_error(exc))
            else:
                flash("success",
                      "Demanda desactivada: %d zonas volvieron a 1.00 "
                      "(manual). Los viajes ya pedidos conservan su valor."
                      % int(datos.get("zonas") or 0))
            st.session_state["confirmar_reset_demanda"] = False
            invalidar("surge_zonas")
            st.rerun()

    try:
        datos = ui.cargar("surge_zonas", 30, api.surge_zonas)
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    zonas = datos.get("zones") or []
    if not zonas:
        st.info(
            "Todavia no hay zonas de demanda. Aplica la migracion "
            "`0006_zone_surges.sql` y carga los municipios con "
            "`python scripts/cargar_zonas_habana.py`."
        )
        return

    automaticas = sum(1 for z in zonas if (z.get("mode") == "automatic"))
    activas = sum(1 for z in zonas if z.get("active", True))
    st.caption(
        "%d municipios  ·  %d en modo automatico  ·  %d activas. "
        "El modo automatico combina los 2 criterios con pesos "
        "(carreras directo, choferes inverso) en una ventana de 1 hora "
        "y se recalcula solo cada ~20 s con cada consulta de zonas."
        % (len(zonas), automaticas, activas)
    )

    for zona in zonas:
        _tarjeta_zona(api, zona)
