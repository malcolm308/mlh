"""Habilitacion de choferes: aprobar o rechazar cuentas."""

from __future__ import annotations

import streamlit as st

import ui
from api_client import ApiError, explicar_error

FILTROS = {
    "Solo pendientes": "pendiente",
    "Solo aprobados": "aprobado",
    "Solo rechazados": "rechazado",
    "Todos": "",
}


def _fila(c: dict) -> dict:
    docs = c.get("documentos") or {}
    return {
        "Chófer": c.get("nombre") or "—",
        "Teléfono": c.get("telefono") or "—",
        "Correo": c.get("email") or "—",
        "Estado": ui.estado_cuenta(c.get("estado")),
        "Vehículo": c.get("vehiculo") or "—",
        "Matrícula": c.get("matricula") or "—",
        "Fondo": ui.dinero(c.get("fondo")),
        "Documentos": "%s/%s" % (docs.get("subidos", 0),
                                 docs.get("total", 0)),
        "Creado": ui.fecha_hora(c.get("creado")),
    }


def _etiqueta(c: dict) -> str:
    nombre = c.get("nombre") or "Chófer sin nombre"
    telefono = c.get("telefono") or c.get("email") or "sin contacto"
    return "%s · %s · %s" % (nombre, telefono,
                             ui.estado_cuenta(c.get("estado")))


def _imagen_documento(api, info: dict, caption: str) -> None:
    """Pinta un documento del registro aunque viva en disco.

    Cloudinary devuelve una URL publica que el navegador puede abrir. Un
    documento en disco se sirve por `/documentos/imagen/{archivo}` con token
    de administrador: `st.image` no manda ese token, asi que se piden los
    bytes y se pintan directamente.
    """
    url = info.get("url")
    if isinstance(url, str) and url.startswith(("http://", "https://")):
        st.image(url, caption=caption, use_container_width=True)
        return
    archivo = info.get("archivo")
    if not archivo:
        st.warning("Documento no subido: %s" % caption)
        return
    try:
        datos = ui.cargar(
            "documento:%s" % archivo, 600,
            lambda a=archivo: api.descargar_documento(a))
    except ApiError as exc:
        st.warning("No se pudo cargar %s: %s"
                   % (caption, explicar_error(exc)))
        return
    st.image(ui.imagen_desde_bytes(datos), caption=caption,
             use_container_width=True)


def _detalle(api, chofer: dict) -> None:
    docs = chofer.get("documentos") or {}
    with st.container(border=True):
        st.markdown("#### %s" % (chofer.get("nombre") or "Chófer"))
        c1, c2, c3, c4 = st.columns(4)
        c1.metric("Estado", ui.estado_cuenta(chofer.get("estado")))
        c2.metric("Fondo", ui.dinero(chofer.get("fondo")))
        c3.metric("Documentos", "%s/%s" % (docs.get("subidos", 0),
                                           docs.get("total", 0)))
        c4.metric("Calificación", ui.numero(chofer.get("rating"), 1))

        st.write(
            "**Teléfono:** %s  ·  **Correo:** %s  ·  **Vehículo:** %s  ·  "
            "**Matrícula:** %s  ·  **Servicio:** %s"
            % (
                chofer.get("telefono") or "—",
                chofer.get("email") or "—",
                chofer.get("vehiculo") or "—",
                chofer.get("matricula") or "—",
                ui.tipo_vehiculo(chofer.get("servicio")),
            )
        )

        if docs.get("completo"):
            st.success("Documentos completos (%s de %s)."
                       % (docs.get("subidos", 0), docs.get("total", 0)))
        else:
            st.warning("Faltan documentos: %s"
                       % (", ".join(docs.get("faltan") or []) or "—"))

        if chofer.get("motivo"):
            st.info("Motivo del último rechazo: %s" % chofer["motivo"])
        if chofer.get("revisado_por"):
            st.caption("Revisado por %s el %s"
                       % (chofer.get("revisado_por"),
                          ui.fecha_hora(chofer.get("revisado_at"))))

        # Galeria de documentos subidos (Cloudinary). Se agrupan en desplegables
        # para no saturar la pantalla.
        docs = chofer.get("documentos") or {}
        detalle = docs.get("detalle") or {}
        if detalle:
            st.markdown("##### 📄 Documentos subidos")
            # Identidad y licencia en un desplegable; las fotos del vehiculo
            # (incluida la circulacion) en otro.
            licencia_campos = ["rostro", "carnet_frente", "carnet_atras",
                               "licencia_frente", "licencia_atras"]
            vehiculo_campos = ["vehiculo_exterior_frente",
                               "vehiculo_exterior_atras",
                               "vehiculo_interior_frente",
                               "vehiculo_interior_atras", "circulacion"]
            with st.expander("📄 Ver identidad y licencia", expanded=False):
                cols = st.columns(3)
                i = 0
                for campo in licencia_campos:
                    info = detalle.get(campo) or {}
                    if not info.get("aplica", True):
                        continue
                    with cols[i % 3]:
                        _imagen_documento(
                            api, info, info.get("etiqueta") or campo)
                    i += 1
            with st.expander("🚗 Ver fotos del vehículo", expanded=False):
                cols = st.columns(2)
                i = 0
                for campo in vehiculo_campos:
                    info = detalle.get(campo) or {}
                    if not info.get("aplica", True):
                        continue
                    with cols[i % 2]:
                        _imagen_documento(
                            api, info, info.get("etiqueta") or campo)
                    i += 1

        with st.form("decision_chofer"):
            st.caption(
                "Aprobar habilita la cuenta para entrar a la app. Rechazar "
                "la bloquea; el motivo lo ve el chófer."
            )
            confirmo = st.checkbox(
                "Revisé los documentos y confirmo la decisión",
                key="chofer_confirmo",
            )
            motivo = st.text_input(
                "Motivo del rechazo (obligatorio para rechazar)",
                key="chofer_motivo",
            )
            # Campos que el administrador marca como faltantes/incorrectos.
            campos_opciones = [
                "rostro", "carnet_frente", "carnet_atras",
                "licencia_frente", "licencia_atras", "circulacion",
                "vehiculo_interior_frente", "vehiculo_interior_atras",
                "vehiculo_exterior_frente", "vehiculo_exterior_atras",
            ]
            faltantes_sel = st.multiselect(
                "Campos a corregir (opcional)",
                campos_opciones,
                key="chofer_faltantes",
            )
            b1, b2 = st.columns(2)
            aprobar = b1.form_submit_button(
                "✅ Aprobar chófer", type="primary",
                disabled=not docs.get("completo"),
            )
            rechazar = b2.form_submit_button("❌ Rechazar y pedir corrección")

        if not aprobar and not rechazar:
            return
        if not confirmo:
            st.warning("Marca la casilla de confirmación antes de decidir.")
            return
        if rechazar and not motivo.strip():
            st.warning("Escribe el motivo del rechazo.")
            return

        if aprobar:
            estado = "aprobado"
            missing = None
        else:
            estado = "needs_correction"
            missing = faltantes_sel or None
        try:
            resultado = api.cambiar_estado_chofer(
                chofer["driver_id"], estado, motivo,
                missing_fields=missing)
        except ApiError as exc:
            st.error(explicar_error(exc))
            return
        ui.flash("success", resultado.get("message")
                 or "Estado del chófer actualizado.")
        ui.invalidar("choferes", "vehiculos", "billetera")
        st.rerun()

    # ---- Zona de peligro: eliminacion definitiva ----
    with st.expander("🗑️ Zona de peligro", expanded=False):
        st.warning("⚠️ ¿Estás seguro? Esta acción borrará al chófer de la "
                   "plataforma de forma permanente y no se puede deshacer.")
        confirmar_elim = st.checkbox(
            "Confirmo que quiero eliminar este chófer definitivamente",
            key="chofer_confirmar_elim",
        )
        if st.button("🗑️ Eliminar Chófer Definitivamente", type="secondary"):
            if not confirmar_elim:
                st.warning("Marca la casilla de confirmación.")
            else:
                try:
                    resultado = api.eliminar_chofer(chofer["driver_id"])
                except ApiError as exc:
                    st.error(explicar_error(exc))
                    return
                ui.flash("success", resultado.get("message")
                         or "Chófer eliminado.")
                ui.invalidar("choferes", "vehiculos", "billetera")
                st.rerun()


def _reiniciar_pagina_si_cambia_filtro(estado: str, busqueda: str,
                                       tam_pagina: int) -> int:
    """La página vuelve a 0 cuando cambia filtro, búsqueda o tamaño."""
    firma = "%s|%s|%s" % (estado, busqueda.strip().lower(), tam_pagina)
    if st.session_state.get("choferes:firma") != firma:
        st.session_state["choferes:firma"] = firma
        st.session_state["choferes:pagina"] = 0
    return max(0, int(st.session_state.get("choferes:pagina") or 0))


def render(api, admin_email: str = "") -> None:
    # El nombre de la sección ya lo pinta el topbar del panel.
    ui.seccion(
        "Revisión de cuentas",
        "El administrador decide quién puede entrar a la app del chófer. "
        "Para aprobar, la cuenta debe tener los documentos completos.",
    )

    filtro = st.radio("Filtro", list(FILTROS), horizontal=True,
                      key="filtro_choferes")

    with st.form("buscar_chofer"):
        busqueda = st.text_input("Buscar por nombre, correo o teléfono",
                                 placeholder="Ej.: Carlos o 59295207")
        buscar = st.form_submit_button("Buscar")
    estado = FILTROS[filtro]
    clave = "choferes:%s:%s" % (estado, busqueda.strip().lower())

    try:
        datos = ui.cargar(
            clave, 60,
            lambda: api.choferes(estado or None, busqueda.strip() or None),
        )
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    choferes = datos.get("choferes") or []
    total = int(datos.get("total") or len(choferes))
    pendientes_total = int(datos.get("pendientes") or 0)
    aprobados_total = int(datos.get("aprobados") or 0)
    rechazados_total = int(datos.get("rechazados") or 0)

    tarjetas = [
        ("Total", ui.numero(total, 0), "Con el filtro actual", "accent",
         "🧑‍✈️"),
        ("Pendientes", ui.numero(pendientes_total, 0), "Por revisar",
         "amber", "⏳"),
        ("Aprobados", ui.numero(aprobados_total, 0), "Pueden entrar",
         "emerald", "✓"),
        ("Rechazados", ui.numero(rechazados_total, 0), "Bloqueados",
         "rose", "⛔"),
    ]
    columnas = st.columns(4)
    for columna, (titulo, valor, detalle, tono, icono) in zip(columnas,
                                                              tarjetas):
        with columna:
            st.markdown(
                ui.tarjeta_metrica(titulo, valor, detalle, tono, icono),
                unsafe_allow_html=True,
            )

    if not choferes:
        st.info("No hay chóferes con ese filtro.")
        return

    col_tam, col_espacio = st.columns([1, 3])
    tam_pagina = col_tam.selectbox("Filas por página", (10, 25, 50, 100),
                                   index=1, key="choferes:pagina_tam")
    pagina = _reiniciar_pagina_si_cambia_filtro(estado, busqueda, tam_pagina)
    total_paginas = max(1, -(-len(choferes) // tam_pagina))
    if pagina >= total_paginas:
        pagina = total_paginas - 1
        st.session_state["choferes:pagina"] = pagina
    inicio = pagina * tam_pagina
    visibles = choferes[inicio:inicio + tam_pagina]

    ui.tabla([_fila(c) for c in visibles],
             altura=min(560, 42 + 35 * len(visibles)))

    nav_prev, nav_info, nav_next = st.columns([1, 2, 1])
    if nav_prev.button("← Anterior", disabled=pagina <= 0,
                       key="choferes:prev", use_container_width=True):
        st.session_state["choferes:pagina"] = pagina - 1
        st.rerun()
    nav_info.caption(
        "Mostrando %s–%s de %s chóferes · página %s de %s."
        % (ui.numero(inicio + 1, 0),
           ui.numero(inicio + len(visibles), 0),
           ui.numero(len(choferes), 0), pagina + 1, total_paginas))
    if nav_next.button("Siguiente →",
                       disabled=inicio + len(visibles) >= len(choferes),
                       key="choferes:next", use_container_width=True):
        st.session_state["choferes:pagina"] = pagina + 1
        st.rerun()

    # El desplegable de revision solo muestra pendientes: los rechazados/aprobados
    # no se re-revisan desde esta pantalla (siguen visibles en la tabla superior).
    pendientes = [c for c in choferes
                  if (c.get("estado") or "").strip().lower() == "pendiente"]
    if pendientes:
        opciones = {"%d. %s" % (i, _etiqueta(c)): c
                    for i, c in enumerate(pendientes, start=1)}
        elegido = st.selectbox("Chófer a revisar", list(opciones),
                               key="chofer_elegido")
        _detalle(api, opciones[elegido])
    else:
        st.info("No hay chóferes pendientes de revisión en este filtro.")

    # ---- Eliminacion definitiva (disponible para cualquier chofer) ----
    st.divider()
    st.markdown("#### 🗑️ Eliminar chofer definitivamente")
    opciones_elim = {"%d. %s" % (i, _etiqueta(c)): c
                    for i, c in enumerate(choferes, start=1)}
    elegido_elim = st.selectbox("Chófer a eliminar", list(opciones_elim),
                                key="chofer_eliminar")
    c_elim = opciones_elim[elegido_elim]
    confirmar = st.checkbox(
        "Confirmo eliminar a %s de forma permanente"
        % (c_elim.get("nombre") or "este chofer"),
        key="confirmar_elim_global",
    )
    if st.button("🗑️ Eliminar definitivamente", type="secondary"):
        if not confirmar:
            st.warning("Marca la casilla de confirmación.")
        else:
            try:
                resultado = api.eliminar_chofer(c_elim["driver_id"])
            except ApiError as exc:
                st.error(explicar_error(exc))
                return
            ui.flash("success", resultado.get("message")
                     or "Chófer eliminado.")
            ui.invalidar("choferes", "vehiculos", "billetera")
            st.rerun()
