"""Promociones, comisiones, referidos y tarifas por distancia.

Todo se guarda con un solo `PUT /admin/configuracion`. El backend reutiliza la
validacion de siempre: comision entre 0 y 1, descuento nunca mayor que la
comision ni mayor que el 10 %, coeficientes mayores que cero y limite corto
menor que el medio.
"""

from __future__ import annotations

from datetime import datetime

import streamlit as st

import ui
from api_client import ApiError, explicar_error


def _porcentaje(valor, decimales: int = 2) -> float:
    try:
        return round(float(valor) * 100, decimales)
    except (TypeError, ValueError):
        return 0.0


def _flotante(valor, defecto: float = 0.0) -> float:
    try:
        return float(valor)
    except (TypeError, ValueError):
        return defecto


def _resumen(config: dict) -> None:
    if config.get("descuento_cliente_activo"):
        descuento = "%.2f %%" % _porcentaje(
            config.get("descuento_cliente_porcentaje"))
    else:
        descuento = "Apagado"
    if config.get("bono_chofer_activo"):
        bono = ui.dinero(config.get("bono_chofer_monto"))
        bono += " / %s viajes" % config.get("bono_chofer_viajes_requeridos", 0)
    else:
        bono = "Apagado"

    tarjetas = [
        ("Comisión", "%.2f %%" % _porcentaje(
            config.get("comision_porcentaje")), "De cada viaje", "accent", "%"),
        ("Descuento al cliente", descuento, "Promoción vigente",
         "emerald", "🎁"),
        ("Bono del chófer", bono, "Pago diario", "sky", "🧑‍✈️"),
        ("Referidos", "Activos" if config.get("referidos_activos")
         else "Apagados", "Programa de invitación", "violet", "🔗"),
        ("Comisión billetera", "%.2f %%" % _porcentaje(
            config.get("comision_billetera")), "Pagos con saldo", "amber", "💰"),
        ("Recargo transferencia", "%.2f %%" % _porcentaje(
            config.get("recargo_transferencia")), "Pagos externos", "rose", "🏦"),
    ]
    columnas = st.columns(3)
    for indice, (titulo, valor, detalle, tono, icono) in enumerate(tarjetas):
        with columnas[indice % 3]:
            st.markdown(
                ui.tarjeta_metrica(titulo, valor, detalle, tono, icono),
                unsafe_allow_html=True,
            )

    if config.get("expirada"):
        st.warning(
            "La promoción está vencida%s. Los descuentos y bonos ya no se "
            "aplican." % (
                " desde el %s" % ui.fecha(config.get("fecha_expiracion"))
                if config.get("fecha_expiracion") else "")
        )
    elif config.get("fecha_expiracion"):
        st.caption("La promoción caduca el %s."
                   % ui.fecha(config.get("fecha_expiracion")))

    if config.get("actualizado_por"):
        st.caption("Última actualización: %s, por %s."
                   % (ui.fecha_hora(config.get("actualizado_at")),
                      config.get("actualizado_por")))


def _formulario(api, config: dict) -> None:
    comision_actual = _porcentaje(config.get("comision_porcentaje"))
    descuento_actual = _porcentaje(
        config.get("descuento_cliente_porcentaje"))
    max_descuento = _porcentaje(config.get("descuento_maximo", 0.10))
    comision_billetera_actual = _porcentaje(config.get("comision_billetera"))
    recargo_transferencia_actual = _porcentaje(
        config.get("recargo_transferencia"), 2)
    max_comision_billetera = _porcentaje(
        config.get("comision_billetera_maxima", 0.10))
    if max_comision_billetera <= 0:
        max_comision_billetera = 10.0
    max_recargo = 100.0

    with st.form("form_configuracion"):
        st.markdown("#### Comisión y descuento")
        st.caption(
            "La comisión es la parte que se queda la plataforma. El descuento "
            "de promoción sale de esa comisión: nunca puede ser mayor, y el "
            "máximo permitido es %.0f %%. El descuento de referido (10 %%) es "
            "aparte: si supera la comisión, lo asume el chófer." % max_descuento
        )
        c1, c2, c3 = st.columns(3)
        comision = c1.number_input(
            "Comisión de la plataforma (%)",
            min_value=0.0, max_value=100.0, step=0.5,
            value=float(comision_actual), format="%.2f",
            key="cfg_comision",
        )
        descuento_activo = c2.checkbox(
            "Aplicar descuento al cliente",
            value=bool(config.get("descuento_cliente_activo")),
            key="cfg_desc_activo",
        )
        descuento = c3.number_input(
            "Descuento al cliente (%)",
            min_value=0.0, max_value=float(max_descuento), step=0.5,
            value=float(min(descuento_actual, max_descuento)),
            format="%.2f", key="cfg_descuento",
        )

        st.markdown("#### Pagos con billetera y transferencia")
        st.caption(
            "La comisión de la billetera se retiene cuando el pasajero paga "
            "con saldo; el resto entra al Fondo del chófer. La transferencia "
            "paga la misma comisión que efectivo y billetera, descontada del "
            "Fondo. El recargo por transferencia se suma al precio en los "
            "pagos externos (Zelle, banco, etc.). El cálculo lo hace siempre "
            "el backend."
        )
        p1, p2 = st.columns(2)
        comision_billetera = p1.number_input(
            "Comisión de la billetera (%)",
            min_value=0.0, max_value=float(max_comision_billetera),
            step=0.5,
            value=float(min(comision_billetera_actual,
                            max_comision_billetera)),
            format="%.2f", key="cfg_comision_billetera",
            help=(f"En lanzamiento es 0 %. El máximo permitido es "
                  f"{max_comision_billetera:.0f} %."),
        )
        recargo_transferencia = p2.number_input(
            "Recargo por transferencia (%)",
            min_value=0.0, max_value=float(max_recargo), step=0.5,
            value=float(min(recargo_transferencia_actual, max_recargo)),
            format="%.2f", key="cfg_recargo_transferencia",
            help="Se añade al costo del viaje cuando el pasajero paga por "
                 "transferencia. Por defecto 10 %.",
        )

        st.markdown("#### Bono del chófer")
        b1, b2, b3 = st.columns(3)
        bono_activo = b1.checkbox(
            "Pagar bono diario",
            value=bool(config.get("bono_chofer_activo")),
            key="cfg_bono_activo",
        )
        bono_monto = b2.number_input(
            "Monto del bono (CUP)",
            min_value=0.0, step=50.0,
            value=_flotante(config.get("bono_chofer_monto")),
            format="%.2f", key="cfg_bono_monto",
        )
        bono_viajes = b3.number_input(
            "Viajes requeridos para el bono",
            min_value=0, max_value=1000, step=1,
            value=int(config.get("bono_chofer_viajes_requeridos") or 0),
            key="cfg_bono_viajes",
        )

        st.markdown("#### Bonificación al cliente por viajes")
        st.caption(
            "Cada vez que el cliente complete la cantidad de viajes indicada "
            "se le otorga una bonificación. Se elige un solo tipo a la vez: "
            "monto en CUP al Fondo real (billetera) o un descuento porcentual "
            "válido durante 24 horas. El descuento se toma de la comisión de "
            "la plataforma, no se acumula con otros descuentos y, después del "
            "descuento del primer viaje, tiene prioridad sobre referidos y "
            "promociones."
        )
        bc1, bc2, bc3 = st.columns(3)
        bono_cliente_activo = bc1.checkbox(
            "Activar bonificación al cliente",
            value=bool(config.get("bono_cliente_activo", False)),
            key="cfg_bono_cliente_activo",
        )
        bono_cliente_viajes = bc2.number_input(
            "Viajes completados para bonificar (cada N viajes)",
            min_value=0, max_value=10000, step=1,
            value=int(config.get("bono_cliente_viajes_requeridos") or 0),
            key="cfg_bono_cliente_viajes",
        )
        tipo_actual_bc = str(
            config.get("bono_cliente_tipo") or "billetera").strip().lower()
        bono_cliente_tipo = bc3.selectbox(
            "Tipo de bonificación",
            options=["billetera", "descuento"],
            index=0 if tipo_actual_bc != "descuento" else 1,
            format_func=lambda v: "Billetera (Fondo real)"
            if v == "billetera" else "Descuento (%)",
            key="cfg_bono_cliente_tipo",
        )
        bc4, bc5 = st.columns(2)
        bono_cliente_monto = bc4.number_input(
            "Monto de bonificación en billetera (CUP al Fondo)",
            min_value=0.0, step=10.0,
            value=_flotante(config.get("bono_cliente_monto")),
            format="%.2f", key="cfg_bono_cliente_monto",
        )
        bono_cliente_descuento_pct = bc5.number_input(
            "Descuento de bonificación (%)",
            min_value=0.0, max_value=float(max_descuento), step=0.5,
            value=round(_flotante(config.get("bono_cliente_descuento")) * 100, 2),
            format="%.2f", key="cfg_bono_cliente_descuento",
            help="Se toma de la comisión. Válido 24 h para el próximo viaje "
                 "del cliente; no se suma con otros descuentos.",
        )

        st.markdown("#### Referidos y vigencia")
        r1, r2 = st.columns(2)
        referidos = r1.checkbox(
            "Programa de referidos activo",
            value=bool(config.get("referidos_activos", True)),
            key="cfg_referidos",
        )
        expiracion_actual = config.get("fecha_expiracion") or ""
        expiracion = r2.text_input(
            "Fecha de expiración (AAAA-MM-DD, vacío = no caduca)",
            value=str(expiracion_actual)[:10],
            placeholder="2026-12-31",
            key="cfg_expiracion",
        )

        st.markdown("#### Tarifas por distancia y espera")
        st.caption(
            "El coeficiente multiplica SOLO el kilometraje; la tarifa base y "
            "el tiempo van enteros. La espera de cortesía son los minutos "
            "gratis antes de empezar a cobrar la espera."
        )
        t1, t2, t3 = st.columns(3)
        corto_km = t1.number_input(
            "Límite de carreras cortas (km)",
            min_value=0.01, step=1.0,
            value=_flotante(config.get("coef_corto_km"), 3.0),
            format="%.2f", key="cfg_corto_km",
        )
        medio_km = t2.number_input(
            "Límite de carreras medias (km)",
            min_value=0.01, step=1.0,
            value=_flotante(config.get("coef_medio_km"), 10.0),
            format="%.2f", key="cfg_medio_km",
        )
        espera = t3.number_input(
            "Espera de cortesía (minutos)",
            min_value=0.0, step=1.0,
            value=_flotante(config.get("tiempo_espera_cortesia_minutos"), 4.0),
            format="%.2f", key="cfg_espera",
        )

        t4, t5, t6 = st.columns(3)
        coef_corto = t4.number_input(
            "Coeficiente cortas",
            min_value=0.01, step=0.05,
            value=_flotante(config.get("coef_corto_valor"), 0.5),
            format="%.2f", key="cfg_coef_corto",
        )
        coef_medio = t5.number_input(
            "Coeficiente medias",
            min_value=0.01, step=0.05,
            value=_flotante(config.get("coef_medio_valor"), 0.6),
            format="%.2f", key="cfg_coef_medio",
        )
        coef_largo = t6.number_input(
            "Coeficiente largas",
            min_value=0.01, step=0.05,
            value=_flotante(config.get("coef_largo_valor"), 1.0),
            format="%.2f", key="cfg_coef_largo",
        )

        st.markdown("#### Saldo promocional: cobertura máxima por distancia")
        st.caption(
            "En las promociones masivas, el saldo promocional cubre como máximo "
            "este porcentaje del precio del viaje según el tramo de distancia "
            "(los mismos límites de km de arriba)."
        )
        p1, p2, p3 = st.columns(3)
        tope_corto_pct = p1.number_input(
            "Cobertura carreras cortas (%)",
            min_value=0.0, max_value=100.0, step=5.0,
            value=round(_flotante(config.get("promo_tope_corto"), 0.5) * 100, 2),
            format="%.0f", key="cfg_promo_tope_corto",
        )
        tope_medio_pct = p2.number_input(
            "Cobertura carreras medias (%)",
            min_value=0.0, max_value=100.0, step=5.0,
            value=round(_flotante(config.get("promo_tope_medio"), 0.8) * 100, 2),
            format="%.0f", key="cfg_promo_tope_medio",
        )
        tope_largo_pct = p3.number_input(
            "Cobertura carreras largas (%)",
            min_value=0.0, max_value=100.0, step=5.0,
            value=round(_flotante(config.get("promo_tope_largo"), 1.0) * 100, 2),
            format="%.0f", key="cfg_promo_tope_largo",
        )

        guardar = st.form_submit_button("💾 Guardar configuración",
                                        type="primary")

    if not guardar:
        return

    # ---- Validaciones que evitan un viaje de ida y vuelta al backend ----
    if corto_km >= medio_km:
        st.error("El límite de las carreras cortas tiene que ser menor que el "
                 "de las medias.")
        return

    if expiracion.strip():
        try:
            datetime.strptime(expiracion.strip(), "%Y-%m-%d")
        except ValueError:
            st.error("La fecha de expiración debe tener el formato AAAA-MM-DD.")
            return

    if bono_cliente_activo:
        if int(bono_cliente_viajes) < 1:
            st.error("Para activar la bonificación al cliente indica al menos 1 viaje completado.")
            return
        if bono_cliente_tipo == "billetera" and float(bono_cliente_monto) <= 0:
            st.error("El monto de bonificación en billetera debe ser mayor que cero.")
            return
        if bono_cliente_tipo == "descuento":
            pct_bc = round(float(bono_cliente_descuento_pct) / 100.0, 4)
            if pct_bc <= 0:
                st.error("El descuento de bonificación debe ser mayor que cero.")
                return
            if pct_bc > round(float(comision) / 100.0, 4) + 1e-9:
                st.error(
                    "El descuento de bonificación (%.2f %%) no puede ser mayor "
                    "que la comisión (%.2f %%): se toma de la comisión."
                    % (float(bono_cliente_descuento_pct), float(comision))
                )
                return

    comision_fraccion = round(comision / 100.0, 4)
    descuento_fraccion = round(descuento / 100.0, 4)
    comision_billetera_fraccion = round(comision_billetera / 100.0, 4)
    recargo_transferencia_fraccion = round(
        recargo_transferencia / 100.0, 4)

    if comision_billetera_fraccion > (max_comision_billetera / 100.0) + 1e-9:
        st.error("La comisión de la billetera no puede pasar de %.0f %%."
                 % max_comision_billetera)
        return
    if recargo_transferencia_fraccion > 1.0 + 1e-9:
        st.error("El recargo por transferencia no puede pasar de 100 %.")
        return

    if comision_fraccion <= 0:
        if descuento_activo or descuento > 0:
            st.info(
                "Con comisión 0 % el descuento al cliente se apaga solo: la "
                "plataforma no tendría de dónde pagarlo."
            )
        descuento_activo = False
        descuento_fraccion = 0.0
    else:
        if descuento_activo and descuento_fraccion > comision_fraccion:
            st.error(
                "El descuento (%.2f %%) no puede ser mayor que la comisión "
                "(%.2f %%)." % (descuento, comision)
            )
            return
        if descuento_fraccion > (max_descuento / 100.0) + 1e-9:
            st.error("El descuento no puede pasar de %.0f %%." % max_descuento)
            return

    payload = {
        "comision_porcentaje": comision_fraccion,
        "comision_billetera": comision_billetera_fraccion,
        "recargo_transferencia": recargo_transferencia_fraccion,
        "bono_chofer_activo": bool(bono_activo),
        "bono_chofer_monto": round(float(bono_monto), 2),
        "bono_chofer_viajes_requeridos": int(bono_viajes),
        "bono_cliente_activo": bool(bono_cliente_activo),
        "bono_cliente_tipo": str(bono_cliente_tipo),
        "bono_cliente_viajes_requeridos": int(bono_cliente_viajes),
        "bono_cliente_monto": round(float(bono_cliente_monto), 2),
        "bono_cliente_descuento": round(
            float(bono_cliente_descuento_pct) / 100.0, 4),
        "descuento_cliente_activo": bool(descuento_activo),
        "descuento_cliente_porcentaje": descuento_fraccion,
        "referidos_activos": bool(referidos),
        "fecha_expiracion": expiracion.strip() or None,
        "coef_corto_km": float(corto_km),
        "coef_corto_valor": float(coef_corto),
        "coef_medio_km": float(medio_km),
        "coef_medio_valor": float(coef_medio),
        "coef_largo_valor": float(coef_largo),
        "promo_tope_corto": round(float(tope_corto_pct) / 100.0, 4),
        "promo_tope_medio": round(float(tope_medio_pct) / 100.0, 4),
        "promo_tope_largo": round(float(tope_largo_pct) / 100.0, 4),
        "tiempo_espera_cortesia_minutos": float(espera),
    }

    try:
        resultado = api.guardar_configuracion(payload)
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    ui.flash("success", resultado.get("message") or "Configuración guardada.")
    ui.invalidar("configuracion")
    st.rerun()


PRECIOS_ZONA = (
    ("basico", "Básico"),
    ("confort", "Confort"),
    ("triciclo", "Triciclo"),
    ("moto", "Moto"),
)


def _precios_zona(zona: dict) -> str:
    partes = []
    for clave, etiqueta in PRECIOS_ZONA:
        valor = zona.get("precio_km_zona_%s" % clave)
        partes.append("%s %s" % (etiqueta, ui.dinero(valor)))
    return " · ".join(partes)


def _tarjeta_zona(api, zona: dict) -> None:
    code = zona.get("code") or ""
    activa = bool(zona.get("active"))
    nombre = zona.get("name") or code or "Zona sin nombre"
    area = ui.numero(zona.get("area_km2"), 2)
    puntos = ui.numero(zona.get("puntos"), 0)

    with st.container(border=True):
        col_info, col_accion = st.columns([3.4, 1])
        with col_info:
            st.markdown(
                '<div style="display:flex;align-items:center;gap:.55rem;'
                'flex-wrap:wrap;margin-bottom:.35rem">'
                '<b style="color:#f8fafc;font-size:1rem">%s</b>%s</div>'
                '<div class="rt-card-hint">código <b>%s</b> · %s km² · '
                "%s puntos</div>"
                % (ui.esc(nombre),
                   ui.badge("Activa" if activa else "Inactiva",
                            "emerald" if activa else "slate"),
                   ui.esc(code), area, puntos),
                unsafe_allow_html=True,
            )
            st.caption(_precios_zona(zona))
        with col_accion:
            texto = "Desactivar" if activa else "Activar"
            if st.button(texto, key="zona_%s" % code,
                         use_container_width=True,
                         type="secondary" if activa else "primary"):
                try:
                    api.cambiar_zona_activa(code, not activa)
                except ApiError as exc:
                    st.error(explicar_error(exc))
                    return
                ui.flash("success", "Zona %s %s."
                         % (nombre, "activada" if not activa
                            else "desactivada"))
                ui.invalidar("zonas", "analytics")
                st.rerun()


def _zonas(api) -> None:
    ui.seccion(
        "Zonas y polígonos",
        "Activa o desactiva una zona sin borrar su polígono ni sus precios. "
        "El desglose por zona de Analytics solo cuenta las zonas activas.",
    )
    try:
        datos = ui.cargar("zonas", 120, api.zonas)
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    if not datos.get("disponible", True):
        st.info(datos.get("detalle")
                or "La tabla de zonas no está disponible en el backend.")
        return

    zonas = datos.get("zonas") or []
    if not zonas:
        st.info("Todavía no hay zonas cargadas. Aplica la migración "
                "`0002_zones_postgis.sql` en Postgres.")
        return

    activas = sum(1 for z in zonas if z.get("active"))
    st.caption("%d zonas cargadas · %d activas · %d inactivas."
               % (len(zonas), activas, len(zonas) - activas))
    for zona in zonas:
        _tarjeta_zona(api, zona)


def render(api, admin_email: str = "") -> None:
    # El nombre de la sección ya lo pinta el topbar del panel.
    ui.seccion(
        "Reglas de la plataforma",
        "Estos valores se aplican a todos los chóferes y a todos los viajes: "
        "comisión de la plataforma, bono diario, descuento al pasajero, "
        "referidos, coeficientes por distancia y espera de cortesía.",
    )

    try:
        config = ui.cargar("configuracion", 300, api.configuracion)
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    _resumen(config)
    st.divider()
    _formulario(api, config)
    st.divider()
    _zonas(api)
