"""Billetera: saldo, recargas, descargos y movimientos de choferes y clientes.

El panel no distingue el origen del dinero: para el administrador es el mismo
flujo (buscar a la persona, abonar o descontar y ver el historial). Lo que
cambia es la coleccion de MongoDB donde vive el `Fondo` y el `user_type` con
el que se registra el movimiento en el libro.
"""

from __future__ import annotations

import pandas as pd
import streamlit as st

import ui
from api_client import ApiError, explicar_error

METODOS_RECARGA = ["efectivo", "transferencia", "pasarela", "promocion",
                   "ajuste"]
METODOS_DESCARGO = ["ajuste", "efectivo", "transferencia", "penalizacion"]

TIPOS_MOVIMIENTO = {
    "recarga": "Recarga",
    "debito": "Débito",
    "bono": "Bono",
    "pago": "Pago",
}

TIPO_CHOFERES = "🧑‍✈️ Chóferes"
TIPO_CLIENTES = "👤 Clientes"


# ===================== TABLA DE MOVIMIENTOS =====================

def _tabla_movimientos(filas: list, vacio: str) -> None:
    st.markdown("#### Últimos movimientos")
    if not filas:
        st.info(vacio)
        return

    tabla = [{
        "Fecha": ui.fecha_hora(m.get("created_at")),
        "Tipo": TIPOS_MOVIMIENTO.get(str(m.get("tipo") or "").lower(),
                                     str(m.get("tipo") or "—")),
        "Monto": ui.dinero(m.get("monto")),
        "Saldo antes": ui.dinero(m.get("saldo_anterior")),
        "Saldo después": ui.dinero(m.get("saldo_nuevo")),
        "Método": (m.get("metodo") or "—").capitalize(),
        "Nota": m.get("nota") or m.get("referencia") or "—",
        "Admin": m.get("admin_email") or "—",
    } for m in filas]
    st.dataframe(pd.DataFrame(tabla), hide_index=True)


# ===================== CHOFERES =====================

def _fila_chofer(c: dict) -> dict:
    return {
        "Chófer": c.get("nombre") or "—",
        "Correo": c.get("email") or "—",
        "Saldo": ui.dinero(c.get("saldo")),
    }


def _etiqueta_chofer(c: dict) -> str:
    return "%s · %s" % (c.get("nombre") or "Chófer sin nombre",
                        c.get("email") or "sin correo")


def _mostrar_resultado_grupal(clave: str, etiqueta: str) -> None:
    """Pinta el detalle de la ultima recarga grupal (si la hay).

    El resultado se guarda antes del `st.rerun` porque el resumen tiene que
    verse ya con los saldos actualizados.
    """
    resultado = st.session_state.pop(clave, None)
    if not resultado:
        return

    aplicados = resultado.get("aplicados") or []
    fallidos = resultado.get("fallidos") or []
    if aplicados:
        st.success("Recarga aplicada a %d %s · %s en total." % (
            len(aplicados), etiqueta,
            ui.dinero(resultado.get("monto_total"))))
    if fallidos:
        st.warning("No se pudo recargar a %d de %d." % (
            len(fallidos), resultado.get("total") or len(fallidos)))

    filas = []
    for a in aplicados:
        filas.append({
            "Persona": a.get("nombre") or "—",
            "Saldo antes": ui.dinero(a.get("saldo_anterior")),
            "Saldo después": ui.dinero(a.get("saldo_nuevo")),
            "Resultado": "Aplicado",
        })
    for f in fallidos:
        filas.append({
            "Persona": f.get("driver_id") or f.get("client_id") or "—",
            "Saldo antes": "—",
            "Saldo después": "—",
            "Resultado": "Error: %s" % (f.get("error") or "—"),
        })
    if filas:
        st.dataframe(pd.DataFrame(filas), hide_index=True)


def _acciones_chofer(api, chofer: dict) -> None:
    driver_id = chofer["driver_id"]
    with st.container(border=True):
        st.markdown("#### %s" % (chofer.get("nombre") or "Chófer"))
        c1, c2 = st.columns(2)
        c1.metric("Saldo actual", ui.dinero(chofer.get("saldo")))
        c2.metric("Correo", chofer.get("email") or "—")

        recarga_col, descargo_col = st.columns(2)

        with recarga_col:
            st.markdown("##### ➕ Recargar")
            with st.form("form_recarga"):
                monto = st.number_input("Monto a recargar (CUP)",
                                        min_value=0.01, step=50.0,
                                        format="%.2f", key="recarga_monto")
                metodo = st.selectbox("Método", METODOS_RECARGA,
                                      key="recarga_metodo")
                referencia = st.text_input("Referencia (opcional)",
                                           key="recarga_referencia")
                nota = st.text_input("Nota (opcional)", key="recarga_nota")
                recargar = st.form_submit_button("Aplicar recarga",
                                                 type="primary")

            if recargar:
                try:
                    resultado = api.billetera_recarga(
                        driver_id, monto, metodo, referencia, nota)
                except ApiError as exc:
                    st.error(explicar_error(exc))
                else:
                    ui.flash("success", resultado.get("message")
                             or "Recarga aplicada.")
                    ui.invalidar("billetera")
                    st.rerun()

        with descargo_col:
            st.markdown("##### ➖ Descontar")
            with st.form("form_descargo"):
                monto_d = st.number_input("Monto a descontar (CUP)",
                                          min_value=0.01, step=50.0,
                                          format="%.2f", key="descargo_monto")
                metodo_d = st.selectbox("Método", METODOS_DESCARGO,
                                        key="descargo_metodo")
                nota_d = st.text_input("Nota (opcional)", key="descargo_nota")
                descontar = st.form_submit_button("Aplicar descuento")

            if descontar:
                try:
                    resultado = api.billetera_descargo(
                        driver_id, monto_d, metodo_d, nota_d)
                except ApiError as exc:
                    st.error(explicar_error(exc))
                else:
                    ui.flash("success", resultado.get("message")
                             or "Descuento aplicado.")
                    ui.invalidar("billetera")
                    st.rerun()

    st.markdown("#### Últimos movimientos")
    try:
        filas = ui.cargar("billetera:movimientos:%s" % driver_id, 45,
                          lambda: api.billetera_movimientos(driver_id, 100))
    except ApiError as exc:
        st.error(explicar_error(exc))
        return
    _tabla_movimientos(filas, "Ese chófer no tiene movimientos todavía.")


def _recarga_grupal_choferes(api, choferes: list, busqueda: str) -> None:
    """Recarga el mismo monto a varios choferes de la busqueda actual."""
    st.markdown("#### 👥 Recargar a varios chóferes")
    st.caption(
        "Selecciona varios de la lista y aplica el mismo monto a cada uno. "
        "Si alguno falla, los demás reciben su recarga igual y el detalle "
        "queda abajo."
    )
    _mostrar_resultado_grupal("billetera:grupal:resultado", "chóferes")

    sufijo = busqueda.strip().lower()
    # Fuera del formulario a proposito: al marcarlo, Streamlit rerenderiza y la
    # lista del multiselect se reduce antes de elegir, en vez de esperar al
    # envio del formulario.
    solo_sin_saldo = st.checkbox(
        "Solo chóferes sin saldo (0 CUP)",
        key="billetera_grupal_sin_saldo:%s" % sufijo,
        help="Deja en la selección solo a quienes tienen el Fondo en 0 o "
             "negativo. Útil para recargar a los que aún no han abonado.")
    candidatos = choferes
    if solo_sin_saldo:
        candidatos = [c for c in choferes
                      if float(c.get("saldo") or 0) <= 0]
        if not candidatos:
            st.info("Ningún chófer de esta búsqueda tiene saldo 0 CUP.")
            return
        st.caption("%d de %d resultados sin saldo." % (
            len(candidatos), len(choferes)))

    opciones = {
        "%d. %s" % (i, _etiqueta_chofer(c)): c["driver_id"]
        for i, c in enumerate(candidatos, start=1)
    }
    clave_ids = "billetera_grupal_ids:%s" % sufijo
    # Si la lista de resultados cambió (otro chofer se registró o se filtró
    # distinto), una selección vieja puede apuntar a una etiqueta que ya no
    # existe y Streamlit rechaza el multiselect.
    previos = st.session_state.get(clave_ids) or []
    validos = [x for x in previos if x in opciones]
    if validos != previos:
        st.session_state[clave_ids] = validos

    with st.form("form_recarga_grupal_%s" % sufijo):
        elegidos = st.multiselect(
            "Chóferes a recargar", list(opciones), key=clave_ids)
        todos = st.checkbox(
            "Aplicar a todos los resultados de la búsqueda (%d)"
            % len(candidatos),
            key="billetera_grupal_todos:%s" % sufijo)
        monto = st.number_input(
            "Monto por chófer (CUP)", min_value=0.01, step=50.0,
            format="%.2f", key="billetera_grupal_monto")
        metodo = st.selectbox("Método", METODOS_RECARGA,
                              key="billetera_grupal_metodo")
        referencia = st.text_input("Referencia (opcional)",
                                   key="billetera_grupal_referencia")
        nota = st.text_input("Nota (opcional)", key="billetera_grupal_nota")
        aplicar = st.form_submit_button("Aplicar recarga grupal",
                                        type="primary")

    if not aplicar:
        return
    ids = (list(opciones.values()) if todos
           else [opciones[e] for e in elegidos if e in opciones])
    if not ids:
        st.warning("Selecciona al menos un chófer o marca «todos».")
        return
    try:
        resultado = api.billetera_recarga_grupal(
            ids, monto, metodo, referencia, nota)
    except ApiError as exc:
        st.error(explicar_error(exc))
        return
    st.session_state["billetera:grupal:resultado"] = resultado
    aplicados = len(resultado.get("aplicados") or [])
    fallidos = len(resultado.get("fallidos") or [])
    ui.flash("success" if not fallidos else "warning",
             "Recarga grupal: %d de %d chóferes." % (aplicados, len(ids)))
    ui.invalidar("billetera")
    st.rerun()


def _render_choferes(api) -> None:
    st.subheader("💰 Billetera de chóferes")
    st.caption(
        "El saldo es el fondo del chófer. Cada recarga y cada descuento "
        "quedan registrados con el administrador que los aplicó."
    )

    with st.form("buscar_billetera"):
        busqueda = st.text_input("Buscar chófer por nombre o correo",
                                 placeholder="Ej.: Carlos o carlos@correo.com")
        st.form_submit_button("Buscar")

    try:
        choferes = ui.cargar(
            "billetera:choferes:%s" % busqueda.strip().lower(), 60,
            lambda: api.billetera_choferes(busqueda.strip() or None),
        )
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    if not choferes:
        st.info("No se encontraron chóferes.")
        return

    st.dataframe(pd.DataFrame([_fila_chofer(c) for c in choferes]),
                 hide_index=True)

    opciones = {"%d. %s" % (i, _etiqueta_chofer(c)): c
                for i, c in enumerate(choferes, start=1)}
    elegido = st.selectbox("Chófer", list(opciones), key="billetera_elegido")
    chofer = opciones[elegido]

    try:
        actual = ui.cargar("billetera:saldo:%s" % chofer["driver_id"], 30,
                           lambda: api.billetera_saldo(chofer["driver_id"]))
    except ApiError:
        actual = chofer
    _acciones_chofer(api, actual)

    st.divider()
    _recarga_grupal_choferes(api, choferes, busqueda)


# ===================== CLIENTES =====================

def _fila_cliente(c: dict) -> dict:
    return {
        "Cliente": c.get("nombre") or "—",
        "Teléfono": c.get("telefono") or "—",
        "Correo": c.get("email") or "—",
        "Fondo": ui.dinero(c.get("saldo")),
    }


def _etiqueta_cliente(c: dict) -> str:
    contacto = c.get("telefono") or c.get("email") or "sin contacto"
    return "%s · %s" % (c.get("nombre") or "Cliente sin nombre", contacto)


def _acciones_cliente(api, cliente: dict) -> None:
    client_id = cliente["client_id"]
    with st.container(border=True):
        st.markdown("#### %s" % (cliente.get("nombre") or "Cliente"))
        c1, c2, c3 = st.columns(3)
        c1.metric("Fondo actual", ui.dinero(cliente.get("saldo")))
        c2.metric("Teléfono", cliente.get("telefono") or "—")
        c3.metric("Correo", cliente.get("email") or "—")

        recarga_col, descargo_col = st.columns(2)

        with recarga_col:
            st.markdown("##### ➕ Abonar / transferir")
            with st.form("form_cli_recarga"):
                monto = st.number_input("Monto a abonar (CUP)",
                                        min_value=0.01, step=50.0,
                                        format="%.2f", key="cli_recarga_monto")
                metodo = st.selectbox("Método", METODOS_RECARGA,
                                      key="cli_recarga_metodo")
                referencia = st.text_input("Referencia (opcional)",
                                           key="cli_recarga_referencia")
                nota = st.text_input("Nota (opcional)",
                                     key="cli_recarga_nota")
                recargar = st.form_submit_button("Aplicar abono",
                                                 type="primary")

            if recargar:
                try:
                    resultado = api.billetera_cliente_recarga(
                        client_id, monto, metodo, referencia, nota)
                except ApiError as exc:
                    st.error(explicar_error(exc))
                else:
                    ui.flash("success", resultado.get("message")
                             or "Abono aplicado.")
                    ui.invalidar("billetera")
                    st.rerun()

        with descargo_col:
            st.markdown("##### ➖ Descontar")
            with st.form("form_cli_descargo"):
                monto_d = st.number_input("Monto a descontar (CUP)",
                                          min_value=0.01, step=50.0,
                                          format="%.2f",
                                          key="cli_descargo_monto")
                metodo_d = st.selectbox("Método", METODOS_DESCARGO,
                                        key="cli_descargo_metodo")
                nota_d = st.text_input("Nota (opcional)",
                                       key="cli_descargo_nota")
                descontar = st.form_submit_button("Aplicar descuento")

            if descontar:
                try:
                    resultado = api.billetera_cliente_descargo(
                        client_id, monto_d, metodo_d, nota_d)
                except ApiError as exc:
                    st.error(explicar_error(exc))
                else:
                    ui.flash("success", resultado.get("message")
                             or "Descuento aplicado.")
                    ui.invalidar("billetera")
                    st.rerun()

    try:
        filas = ui.cargar(
            "billetera:cliente:mov:%s" % client_id, 45,
            lambda: api.billetera_cliente_movimientos(client_id, 100))
    except ApiError as exc:
        st.error(explicar_error(exc))
        return
    _tabla_movimientos(
        filas, "Ese cliente no tiene movimientos de Fondo todavía.")


def _recarga_grupal_clientes(api, clientes: list, busqueda: str) -> None:
    """Abona el mismo monto al Fondo de varios clientes de la busqueda."""
    st.markdown("#### 👥 Abonar a varios clientes")
    st.caption(
        "Selecciona varios de la lista y aplica el mismo abono a cada uno. "
        "Si alguno falla, los demás reciben su abono igual y el detalle "
        "queda abajo."
    )
    _mostrar_resultado_grupal("billetera:grupal:clientes", "clientes")

    sufijo = busqueda.strip().lower()
    solo_sin_saldo = st.checkbox(
        "Solo clientes sin saldo (0 CUP)",
        key="billetera_grupal_cli_sin_saldo:%s" % sufijo,
        help="Deja en la selección solo a quienes tienen el Fondo en 0 o "
             "negativo. Útil para abonar a los que aún no han recargado.")
    candidatos = clientes
    if solo_sin_saldo:
        candidatos = [c for c in clientes
                      if float(c.get("saldo") or 0) <= 0]
        if not candidatos:
            st.info("Ningún cliente de esta búsqueda tiene saldo 0 CUP.")
            return
        st.caption("%d de %d resultados sin saldo." % (
            len(candidatos), len(clientes)))

    opciones = {
        "%d. %s" % (i, _etiqueta_cliente(c)): c["client_id"]
        for i, c in enumerate(candidatos, start=1)
    }
    clave_ids = "billetera_grupal_cli_ids:%s" % sufijo
    previos = st.session_state.get(clave_ids) or []
    validos = [x for x in previos if x in opciones]
    if validos != previos:
        st.session_state[clave_ids] = validos

    with st.form("form_recarga_grupal_cli_%s" % sufijo):
        elegidos = st.multiselect(
            "Clientes a abonar", list(opciones), key=clave_ids)
        todos = st.checkbox(
            "Aplicar a todos los resultados de la búsqueda (%d)"
            % len(candidatos),
            key="billetera_grupal_cli_todos:%s" % sufijo)
        monto = st.number_input(
            "Monto por cliente (CUP)", min_value=0.01, step=50.0,
            format="%.2f", key="billetera_grupal_cli_monto")
        metodo = st.selectbox("Método", METODOS_RECARGA,
                              key="billetera_grupal_cli_metodo")
        referencia = st.text_input("Referencia (opcional)",
                                   key="billetera_grupal_cli_referencia")
        nota = st.text_input("Nota (opcional)",
                             key="billetera_grupal_cli_nota")
        aplicar = st.form_submit_button("Aplicar abono grupal",
                                        type="primary")

    if not aplicar:
        return
    ids = (list(opciones.values()) if todos
           else [opciones[e] for e in elegidos if e in opciones])
    if not ids:
        st.warning("Selecciona al menos un cliente o marca «todos».")
        return
    try:
        resultado = api.billetera_cliente_recarga_grupal(
            ids, monto, metodo, referencia, nota)
    except ApiError as exc:
        st.error(explicar_error(exc))
        return
    st.session_state["billetera:grupal:clientes"] = resultado
    aplicados = len(resultado.get("aplicados") or [])
    fallidos = len(resultado.get("fallidos") or [])
    ui.flash("success" if not fallidos else "warning",
             "Abono grupal: %d de %d clientes." % (aplicados, len(ids)))
    ui.invalidar("billetera")
    st.rerun()


def _render_clientes(api) -> None:
    st.subheader("💰 Billetera de clientes")
    st.caption(
        "Abona o descuenta sobre el Fondo del pasajero: es el mismo saldo con "
        "el que paga los viajes por Billetera en la app. Cada movimiento queda "
        "registrado con el administrador que lo aplicó."
    )

    with st.form("buscar_billetera_cli"):
        busqueda = st.text_input(
            "Buscar cliente por nombre, teléfono o correo",
            placeholder="Ej.: Ana, 59295207 o ana@correo.com")
        st.form_submit_button("Buscar")

    try:
        clientes = ui.cargar(
            "billetera:clientes:%s" % busqueda.strip().lower(), 60,
            lambda: api.billetera_clientes(busqueda.strip() or None),
        )
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    if not clientes:
        st.info("No se encontraron clientes.")
        return

    st.dataframe(pd.DataFrame([_fila_cliente(c) for c in clientes]),
                 hide_index=True)

    opciones = {"%d. %s" % (i, _etiqueta_cliente(c)): c
                for i, c in enumerate(clientes, start=1)}
    elegido = st.selectbox("Cliente", list(opciones),
                           key="billetera_cli_elegido")
    cliente = opciones[elegido]

    try:
        actual = ui.cargar(
            "billetera:cliente:saldo:%s" % cliente["client_id"], 30,
            lambda: api.billetera_cliente_saldo(cliente["client_id"]))
    except ApiError:
        actual = cliente
    _acciones_cliente(api, actual)

    st.divider()
    _recarga_grupal_clientes(api, clientes, busqueda)


# ===================== ENTRADA =====================

def render(api, admin_email: str = "") -> None:
    tipo = st.radio("Tipo de billetera", [TIPO_CHOFERES, TIPO_CLIENTES],
                    horizontal=True, key="billetera_tipo")

    st.divider()

    if tipo == TIPO_CLIENTES:
        _render_clientes(api)
    else:
        _render_choferes(api)
