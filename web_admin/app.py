"""Panel de administración web de Rapitaxi.

Ejecutar en local desde `web_admin/`:

    streamlit run app.py

En Render, el Start Command es:

    streamlit run app.py --server.port $PORT --server.address 0.0.0.0

El panel es solo un cliente HTTP: no importa pymongo ni psycopg2 y no toca
Mongo/Postgres directamente. La URL del backend se toma de `API_BASE_URL`.
"""

from __future__ import annotations

import os
import sys
import time
import unicodedata
from datetime import datetime, timedelta
from typing import Optional

# Permite `streamlit run app.py` desde cualquier directorio y que los imports
# relativos del paquete (`config`, `api_client`, `tabs...`) resuelvan.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import streamlit as st

import notificaciones
import ui
from api_client import ApiClient, ApiError, SesionExpirada, explicar_error
from config import get_api_base_url
from tabs import billetera, choferes, configuracion, vehiculos, viajes
from tabs import viajes_criticos
from tabs import admins, clientes
from tabs import campana
from tabs import multiplicadores
from tabs import versiones
from tabs import analytics, mapa_vivo, resumen

# Pestañas permitidas por rol. `super_admin` ve TODO (incluida la de CRUD de
# admins). Un rol de operador ve lo suyo; quien no tenga opcion, ve aviso.
#
# El orden es el aprobado para el rediseño: primero la operación del día,
# después la gestión de personas/vehículos y al final marketing y sistema.
TABS_BASE = [
    ("Resumen", resumen.render),
    ("Viajes críticos", viajes_criticos.render),
    ("Mapa en vivo", mapa_vivo.render),
    ("Viajes", viajes.render),
    ("Vehículos", vehiculos.render),
    ("Chóferes", choferes.render),
    ("Clientes", clientes.render),
    ("Billetera", billetera.render),
    ("Ingresos / Analytics", analytics.render),
    ("Promociones y tarifas", configuracion.render),
    ("Multiplicadores por zona", multiplicadores.render),
    ("App del chofer", versiones.render),
    ("Gestión de Promociones", campana.render),
    ("Gestión de Admins", admins.render),
]

TODAS_LAS_TABS = [t[0] for t in TABS_BASE]

TABS_POR_ROL = {
    "super_admin": TODAS_LAS_TABS,
    # Los viajes criticos son tarea comun: ambos operadores ven esa pestana.
    # El antiguo rol `trip_operator` se retiro.
    "user_operator": [
        "Resumen", "Viajes críticos", "Vehículos", "Chóferes", "Clientes",
        "Mapa en vivo",
    ],
    "wallet_operator": [
        "Resumen", "Viajes críticos", "Billetera", "Ingresos / Analytics",
    ],
}

# Roles que ya no se asignan; sus permisos pasaron a los operadores actuales.
# Se normalizan aqui para que una cuenta vieja entre con sus pestanas desde el
# primer render (el backend ademas lo corrige en la base).
ROLES_RETIRADOS = {"trip_operator": "user_operator"}

# Nombre visible -> slug estable para `?tab=...`. Los emojis no van en la URL:
# se verian escapados y el enlace dejaria de ser legible/compartible.
TAB_SLUGS = {
    "Resumen": "resumen",
    "Viajes críticos": "criticos",
    "Mapa en vivo": "mapa",
    "Viajes": "viajes",
    "Vehículos": "vehiculos",
    "Chóferes": "choferes",
    "Clientes": "clientes",
    "Billetera": "billetera",
    "Ingresos / Analytics": "analytics",
    "Promociones y tarifas": "promociones",
    "Multiplicadores por zona": "multiplicadores",
    "App del chofer": "app-chofer",
    "Gestión de Promociones": "campana",
    "Gestión de Admins": "admins",
}
SLUG_A_TAB = {slug: nombre for nombre, slug in TAB_SLUGS.items()}

# Alias de URL que se conservan para no romper enlaces guardados o compartidos.
SLUG_ALIASES = {
    "inicio": "Resumen",
    "dashboard": "Resumen",
    "ingresos": "Ingresos / Analytics",
    "analitica": "Ingresos / Analytics",
    "mapa-vivo": "Mapa en vivo",
    "mapa_en_vivo": "Mapa en vivo",
    "conductores": "Chóferes",
    "pasajeros": "Clientes",
    "promos": "Promociones y tarifas",
}

# Agrupación visual del sidebar. Cada grupo solo pinta las pestañas que el rol
# tiene permitidas; si un grupo queda vacío, no se muestra.
GRUPOS_NAV = [
    ("Operación", ["Resumen", "Viajes críticos", "Mapa en vivo", "Viajes"]),
    ("Gestión", ["Vehículos", "Chóferes", "Clientes", "Billetera"]),
    ("Marketing y sistema", [
        "Ingresos / Analytics", "App del chofer", "Promociones y tarifas",
        "Multiplicadores por zona",
        "Gestión de Promociones", "Gestión de Admins",
    ]),
]

ICONOS_NAV = {
    "Resumen": "▦",
    "Viajes críticos": "⚠",
    "Mapa en vivo": "◎",
    "Viajes": "↗",
    "Vehículos": "🚗",
    "Chóferes": "🧑‍✈️",
    "Clientes": "👤",
    "Billetera": "💰",
    "Ingresos / Analytics": "📈",
    "Promociones y tarifas": "🎁",
    "Multiplicadores por zona": "✆",
    "Gestión de Promociones": "🚀",
    "Gestión de Admins": "👥",
}

# Sinónimos que acepta el buscador del topbar. Se comparan sin acentos ni
# mayúsculas; el valor es el nombre exacto de la pestaña.
BUSQUEDA_ALIAS = {
    "inicio": "Resumen", "dashboard": "Resumen", "resumen": "Resumen",
    "critico": "Viajes críticos", "criticos": "Viajes críticos",
    "mapa": "Mapa en vivo", "en vivo": "Mapa en vivo",
    "viaje": "Viajes", "viajes": "Viajes",
    "vehiculo": "Vehículos", "vehiculos": "Vehículos", "carro": "Vehículos",
    "chofer": "Chóferes", "choferes": "Chóferes",
    "conductor": "Chóferes", "conductores": "Chóferes",
    "cliente": "Clientes", "clientes": "Clientes",
    "pasajero": "Clientes", "pasajeros": "Clientes",
    "billetera": "Billetera", "saldo": "Billetera", "fondo": "Billetera",
    "ingreso": "Ingresos / Analytics", "ingresos": "Ingresos / Analytics",
    "analytics": "Ingresos / Analytics", "analitica": "Ingresos / Analytics",
    "promocion": "Promociones y tarifas",
    "promociones": "Promociones y tarifas",
    "tarifa": "Promociones y tarifas", "tarifas": "Promociones y tarifas",
    "campana": "Gestión de Promociones",
    "promo": "Gestión de Promociones",
    "admin": "Gestión de Admins", "admins": "Gestión de Admins",
    "operadores": "Gestión de Admins",
}


def _normalizar_texto(texto: str) -> str:
    """Minúsculas y sin acentos, para el buscador del topbar."""
    plano = unicodedata.normalize("NFKD", (texto or "").lower())
    return "".join(c for c in plano if not unicodedata.combining(c)).strip()


_FAVICON = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "static", "favicon.png")

st.set_page_config(
    page_title="RapiTaxi · Administración",
    page_icon=_FAVICON if os.path.exists(_FAVICON) else "🚕",
    layout="wide",
    initial_sidebar_state="expanded",
)
ui.inyectar_css()


# ===================== SESION =====================
#
# El access token dura 2 h. Ademas del refresco transparente de `ApiClient`
# (401 -> POST /auth/refresh), el refresh token se guarda en una cookie para
# que un F5 no obligue al administrador a escribir la contrasena otra vez.

_COOKIE_REFRESH = "rapitaxi_refresh"
_COOKIE_ADMIN = "rapitaxi_admin"
_COOKIE_DIAS = 30


def _cookie_manager():
    """Componente que escribe cookies. Si el paquete no esta, el panel sigue
    funcionando solo con la sesion en memoria."""
    try:
        import extra_streamlit_components as stx
    except Exception:
        return None
    try:
        return stx.CookieManager(key="rapitaxi_cookies")
    except Exception:
        return None


def _guardar_cookies(api: ApiClient) -> None:
    gestor = _cookie_manager()
    if gestor is None or not api.refresh_token:
        return
    expira = datetime.now() + timedelta(days=_COOKIE_DIAS)
    try:
        gestor.set(_COOKIE_REFRESH, api.refresh_token,
                   expires_at=expira, path="/")
        if api.admin_email:
            gestor.set(_COOKIE_ADMIN, api.admin_email,
                       expires_at=expira, path="/")
    except Exception:
        pass


def _borrar_cookies() -> None:
    """Borra las cookies y marca que hay que IGNORAR la restauracion.

    El delete lo ejecuta JS en el navegador y el `CookieManager` puede tardar
    mas que el `st.rerun()`: si solo confiamos en el borrado, el siguiente
    `st.context.cookies` AUN traeria el refresh token y el panel reentraria
    con la sesion que acabamos de cerrar (ese era el bug de "cerrar sesion no
    funciona"). El flag `_logout_en_curso` corta esa ventana.
    """
    st.session_state["_logout_en_curso"] = True
    gestor = _cookie_manager()
    if gestor is None:
        return
    for nombre in (_COOKIE_REFRESH, _COOKIE_ADMIN):
        try:
            gestor.delete(nombre, path="/")
        except TypeError:
            try:
                gestor.delete(nombre)
            except Exception:
                pass
        except Exception:
            pass
    # El borrado lo ejecuta JS en el navegador: se le da un instante antes de
    # que el llamador haga st.rerun() y desmonte el componente.
    time.sleep(0.25)


def _restaurar_sesion() -> Optional[ApiClient]:
    """Recupera la sesion desde la cookie de refresh, sin pedir contrasena."""
    # Un cierre de sesion acaba de pasar: ni reintentar, aunque la cookie aun
    # viva en el navegador (el borrado via JS puede correr despues del rerun).
    if st.session_state.pop("_logout_en_curso", False):
        return None

    gestor = _cookie_manager()
    refresh = ""
    admin_email = ""
    cookie_keys = []

    # Camino rapido: Streamlit expone las cookies del request inicial. En Render
    # suele estar vacio, pero se intenta primero porque es sincrono.
    try:
        cookies = st.context.cookies
        cookie_keys = sorted(cookies.keys())
        refresh = (cookies.get(_COOKIE_REFRESH) or "").strip()
        admin_email = (cookies.get(_COOKIE_ADMIN) or "").strip()
    except Exception as exc:
        pass

    # Camino lento (el que funciona en Render): el CookieManager carga la cookie
    # de forma asincrona. La primera llamada devuelve None y programa un rerun;
    # en el segundo run ya tenemos el valor.
    if not refresh and gestor is not None:
        try:
            valor = gestor.get(_COOKIE_REFRESH)
            if valor:
                refresh = str(valor).strip()
            valor_admin = gestor.get(_COOKIE_ADMIN)
            if valor_admin:
                admin_email = str(valor_admin).strip()
        except Exception as exc:
            pass


    if not refresh:
        return None

    cliente = ApiClient(get_api_base_url())
    try:
        with st.spinner("Restaurando sesión..."):
            cliente.restaurar(refresh, admin_email)
    except SesionExpirada as exc:
        _borrar_cookies()
        return None
    except ApiError as exc:
        st.warning("No se pudo restaurar la sesión: %s" % explicar_error(exc))
        return None
    st.session_state["api"] = cliente
    _cargar_rol(cliente)
    return cliente


def _cerrar_sesion(api: ApiClient, aviso: str = "") -> None:
    try:
        api.logout()
    except Exception:
        pass
    _borrar_cookies()
    st.session_state.pop("api", None)
    st.session_state.pop("admin_rol", None)
    # La pestana recordada es por sesion: al entrar otra cuenta no debe heredar
    # la seccion del administrador que acaba de salir. NO se borra aqui: el
    # `st.radio` con key `pestana_activa` ya se creo en este run y Streamlit
    # prohibe tocar su estado despues. Se marca y se limpia al inicio del
    # siguiente run (antes de crear el widget).
    st.session_state["_olvidar_pestana"] = True
    try:
        st.query_params.pop("tab", None)
    except Exception:
        pass
    ui.invalidar()
    if aviso:
        ui.flash("warning", aviso)


def _manejar_sesion(exc: SesionExpirada) -> None:
    api = st.session_state.get("api")
    if api is not None:
        _cerrar_sesion(api)
    ui.flash("warning", explicar_error(exc))
    st.rerun()


def _seguro(funcion, api: ApiClient) -> None:
    """Ejecuta una pestaña y traduce los errores de red a algo legible."""
    admin_email = st.session_state.get("admin_email", "")
    try:
        funcion(api, admin_email)
    except SesionExpirada as exc:
        _manejar_sesion(exc)
    except ApiError as exc:
        st.error(explicar_error(exc))


# ===================== NOTIFICACIONES =====================

def notificar(titulo: str, mensaje: str, *, clave: Optional[str] = None) -> None:
    """Notificación push web con sonido para un evento crítico.

    `clave` es el identificador del evento: si se repite en un rerun, no se
    vuelve a avisar. La cadena completa (Mongo -> polling -> navegador) vive en
    `notificaciones.py`; esto es el punto de entrada que pide el panel.
    """
    notificaciones.notificar(titulo, mensaje, clave=clave)


# ===================== LOGIN =====================

def _login() -> None:
    # Si se acaba de cerrar sesión, apaga el vigilante que quedó en la página.
    notificaciones.detener()
    st.markdown(
        '<div class="rt-login">%s<h1>RAPITAXI</h1>'
        "<p>Panel de administración · Operación en tiempo real</p></div>"
        % ui.logo_svg(64),
        unsafe_allow_html=True,
    )

    ui.mostrar_flash()

    izquierda, centro, derecha = st.columns([1, 1.05, 1])
    with centro:
        with st.container(border=True):
            st.markdown(
                '<div class="rt-section-title">Iniciar sesión</div>'
                '<div class="rt-section-sub">Accede con tu cuenta de '
                "administrador.</div>",
                unsafe_allow_html=True,
            )
            with st.form("form_login"):
                email = st.text_input("Correo de administrador",
                                      placeholder="admin@correo.com")
                password = st.text_input("Contraseña", type="password")
                entrar = st.form_submit_button("Entrar", type="primary",
                                               use_container_width=True)

        st.caption("Servidor: %s" % get_api_base_url())
        st.caption(
            "La primera petición del día puede tardar hasta 90 s: el backend "
            "gratuito de Render se duerme a los 15 min sin uso."
        )

    if not entrar:
        return
    if not email.strip() or not password:
        st.error("Escribe tu correo y tu contraseña.")
        return

    cliente = ApiClient(get_api_base_url())
    try:
        with st.spinner("Conectando con el servidor..."):
            cliente.login(email, password)
            _cargar_rol(cliente)
    except ApiError as exc:
        st.error(explicar_error(exc))
        return

    st.session_state["api"] = cliente
    ui.invalidar()
    st.rerun()


def _cargar_rol(cliente: ApiClient) -> None:
    """Consulta el rol del admin y lo deja en session_state.

    Si falla la consulta no bloquea el login: el panel refresca el rol al
    mostrar las pestanas.
    """
    try:
        perfil = cliente.perfil_admin()
        st.session_state["admin_rol"] = (perfil.get("rol") or "").strip()
    except ApiError:
        st.session_state["admin_rol"] = ""


# ===================== PANEL =====================

def _cabecera(api: ApiClient) -> None:
    """Resumen compacto del día, con las tarjetas del sistema visual."""
    ui.mostrar_flash()

    try:
        resumen = ui.cargar("resumen_dia", 30, api.ping)
    except SesionExpirada:
        raise
    except ApiError as exc:
        st.warning("No se pudo cargar el resumen del día: %s"
                   % explicar_error(exc))
        return

    tarjetas = [
        ("Viajes hoy", resumen.get("viajes", 0), "Solicitudes del día",
         "accent", "🚕"),
        ("Completados", resumen.get("completados", 0), "Viajes finalizados",
         "emerald", "✓"),
        ("Activos", resumen.get("activos", 0), "En curso ahora",
         "sky", "●"),
        ("Facturado", ui.dinero(resumen.get("facturado")), "Ingreso bruto",
         "amber", "$"),
        ("Chóferes", resumen.get("choferes", 0), "En la plataforma",
         "violet", "🧑‍✈️"),
    ]
    columnas = st.columns(5)
    for columna, (titulo, valor, detalle, tono, icono) in zip(columnas,
                                                              tarjetas):
        with columna:
            st.markdown(
                ui.tarjeta_metrica(titulo, valor, detalle, tono, icono),
                unsafe_allow_html=True,
            )


def _resolver_pestana(permitidas: list[str]) -> str:
    """Devuelve la pestana activa y la deja en `session_state`.

    Prioridad: `?tab=` de la URL (sobrevive a un F5) -> ultima pestana usada en
    `session_state` (sobrevive a los reruns que dispara cada accion) -> la
    primera permitida para el rol.

    Se llama ANTES de crear los widgets de navegacion. Asi un `st.rerun()` tras
    crear un operador o aprobar un vehiculo NO devuelve al usuario a la primera
    pestana.
    """
    slug = (st.query_params.get("tab") or "").strip()
    por_url = SLUG_A_TAB.get(slug) or SLUG_ALIASES.get(slug)
    guardada = st.session_state.get("pestana_activa")
    for candidata in (por_url, guardada):
        if candidata in permitidas:
            st.session_state["pestana_activa"] = candidata
            return candidata
    st.session_state["pestana_activa"] = permitidas[0]
    return permitidas[0]


def _resolver_busqueda(consulta: str,
                       permitidas: list[str]) -> Optional[str]:
    """Traduce lo escrito en el topbar al nombre de una pestana permitida."""
    q = _normalizar_texto(consulta)
    if not q:
        return None

    # 1) Coincidencia exacta con un alias conocido.
    for alias, nombre in BUSQUEDA_ALIAS.items():
        if q == _normalizar_texto(alias) and nombre in permitidas:
            return nombre
    # 2) Coincidencia exacta con el nombre visible.
    for nombre in permitidas:
        if q == _normalizar_texto(nombre):
            return nombre
    # 3) Coincidencia parcial con el nombre o con un alias.
    for nombre in permitidas:
        if q in _normalizar_texto(nombre):
            return nombre
    for alias, nombre in BUSQUEDA_ALIAS.items():
        if q in _normalizar_texto(alias) and nombre in permitidas:
            return nombre
    return None


def _al_buscar() -> None:
    """Callback del buscador: cambia de pestana sin recargar la pagina."""
    consulta = (st.session_state.get("busqueda_global") or "").strip()
    permitidas = st.session_state.get("_tabs_permitidas") or []
    if not consulta:
        st.session_state.pop("_busqueda_sin_resultado", None)
        return
    destino = _resolver_busqueda(consulta, permitidas)
    if destino:
        st.session_state["pestana_activa"] = destino
        st.query_params["tab"] = TAB_SLUGS.get(destino, "")
        st.session_state.pop("_busqueda_sin_resultado", None)
    else:
        st.session_state["_busqueda_sin_resultado"] = consulta


def _probar_aviso(api: ApiClient) -> None:
    """Dispara un aviso de prueba y lo pinta en el navegador."""
    try:
        api.evento_prueba()
    except ApiError as exc:
        st.warning("No se pudo enviar el aviso: %s" % explicar_error(exc))
        return
    st.success("Aviso de prueba enviado. Debe sonar ahora mismo.")
    # Además de dejarlo en el buzón (lo recoge el polling), se dispara ya para
    # que la prueba no espere 15 s. La `clave` lleva la hora para que cada clic
    # reinyecte el script: con un contenido idéntico Streamlit no lo ejecuta.
    notificar(
        "Prueba de aviso",
        "Si ves esta notificación y suena el timbre, las alertas del panel "
        "están funcionando.",
        clave="prueba:%.6f" % time.time(),
    )


def _topbar(api: ApiClient, activa: str,
            permitidas: list[str]) -> None:
    """Cabecera superior: titulo, buscador, campana y avatar."""
    st.session_state["_tabs_permitidas"] = permitidas

    col_titulo, col_buscar, col_campana, col_avatar = st.columns(
        [4.2, 2.1, 0.55, 0.55])

    with col_titulo:
        st.markdown(
            '<div class="rt-topbar"><div>'
            '<div class="rt-title">%s</div>'
            '<div class="rt-subtitle">Hoy es %s · Backend %s</div>'
            "</div></div>"
            % (ui.esc(activa), ui.fecha_cuba().strftime("%d/%m/%Y"),
               ui.esc(get_api_base_url())),
            unsafe_allow_html=True,
        )

    with col_buscar:
        st.text_input(
            "Buscar sección",
            placeholder="Buscar en el panel…",
            label_visibility="collapsed",
            key="busqueda_global",
            on_change=_al_buscar,
        )

    with col_campana:
        if st.button("🔔", key="btn_campana_topbar",
                     help="Enviar un aviso de prueba"):
            _probar_aviso(api)

    with col_avatar:
        st.markdown(
            '<div class="rt-avatar-wrap"><div class="rt-avatar">%s</div></div>'
            % ui.esc(ui.iniciales(api.admin_email)),
            unsafe_allow_html=True,
        )

    sin_resultado = st.session_state.pop("_busqueda_sin_resultado", None)
    if sin_resultado:
        st.caption(
            "No encontré una sección para «%s». Prueba con viajes, chóferes, "
            "clientes, mapa o ingresos." % sin_resultado
        )


def _sidebar(api: ApiClient, permitidas: Optional[list[str]] = None) -> None:
    with st.sidebar:
        st.markdown(ui.marca_html(38), unsafe_allow_html=True)

        st.markdown(
            '<div class="rt-sidebar-status">%s</div>'
            '<div class="rt-sidebar-user">%s</div>'
            % (ui.badge("Panel operativo", "emerald"),
               ui.esc(api.admin_email or "Administrador")),
            unsafe_allow_html=True,
        )

        # Navegacion agrupada en tres secciones. Se usan botones (no radio)
        # para poder pintar el activo con el amarillo de la marca y conservar
        # el orden aprobado sin pelearse con el DOM de Streamlit.
        if permitidas:
            activa = st.session_state.get("pestana_activa")
            for grupo, items in GRUPOS_NAV:
                visibles = [i for i in items if i in permitidas]
                if not visibles:
                    continue
                st.markdown(
                    '<div class="rt-nav-group">%s</div>' % ui.esc(grupo),
                    unsafe_allow_html=True,
                )
                for nombre in visibles:
                    icono = ICONOS_NAV.get(nombre, "")
                    etiqueta = ("%s  %s" % (icono, nombre)).strip()
                    if st.button(
                        etiqueta,
                        key="nav_%s" % TAB_SLUGS.get(nombre, nombre),
                        use_container_width=True,
                        type="primary" if nombre == activa else "secondary",
                    ):
                        st.session_state["pestana_activa"] = nombre
                        st.query_params["tab"] = TAB_SLUGS.get(nombre, "")
                        st.rerun()
            st.divider()

        if st.button("↻  Actualizar datos", key="btn_actualizar",
                     use_container_width=True):
            ui.invalidar()
            st.rerun()

        if st.button("🔔  Probar aviso", key="btn_probar_aviso",
                     use_container_width=True):
            _probar_aviso(api)

        st.caption(
            "Viajes críticos se actualiza solo cada 10 s. Las demás pestañas "
            "usan caché para no saturar el backend."
        )
        st.divider()

        if st.button("Cerrar sesión", key="btn_logout",
                     use_container_width=True):
            _cerrar_sesion(api)
            st.rerun()


@st.fragment(run_every=240)
def _keep_alive(api: ApiClient) -> None:
    """Ping periodico para mantener Render despierto y renovar el access token."""
    try:
        api.ping()
    except Exception:
        pass


@st.fragment(run_every=120)
def _avisos(api: ApiClient) -> None:
    """Mantiene vivo el vigilante de eventos y le pasa el token al día.

    El access token caduca a las 2 h. `_keep_alive` lo renueva y este fragmento
    reinyecta la configuración; si el token cambió, el JavaScript se actualiza
    y reanuda el polling sin recargar la página.
    """
    notificaciones.campana(api)


def _panel(api: ApiClient) -> None:
    # Refresca la cookie de sesion en cada carga (si el paquete esta instalado).
    _guardar_cookies(api)
    # Keep-alive: evita que Render duerma la instancia y renueva el access
    # token de forma proactiva cada 4 min (antes de que caduque a las 2 h).
    _keep_alive(api)
    # Vigilante de eventos críticos: notificación + sonido en el navegador.
    _avisos(api)
    if not st.session_state.get("admin_rol"):
        _cargar_rol(api)

    rol = (st.session_state.get("admin_rol") or "").strip()
    # Un rol retirado se trata como el que hereda sus permisos (el backend lo
    # corrige en la base al vuelo); asi la cuenta no se queda sin pestanas.
    rol = ROLES_RETIRADOS.get(rol, rol)
    permitidas = TABS_POR_ROL.get(rol, [])

    if not permitidas:
        _sidebar(api)
        st.error(
            "Tu cuenta de administrador no tiene un rol operativo asignado. "
            "Pide al **super_admin** (malcolmlamar308@gmail.com) que te asigne "
            "uno: user_operator o wallet_operator."
            if rol else
            "No se pudo identificar el rol de tu cuenta. Inicia sesión de nuevo.")
        return

    activa = _resolver_pestana(permitidas)
    _sidebar(api, permitidas)
    _topbar(api, activa, permitidas)

    # Resumen, Mapa en vivo y Analytics traen sus propias tarjetas; en las
    # demás se mantiene la cabecera compacta del día como contexto.
    if activa not in ("Resumen", "Mapa en vivo", "Ingresos / Analytics"):
        try:
            _cabecera(api)
        except SesionExpirada as exc:
            _manejar_sesion(exc)

    st.markdown(
        '<div style="height:1px;background:#1e293b;margin:1rem 0 1.2rem">'
        "</div>",
        unsafe_allow_html=True,
    )

    render_por_nombre = dict(TABS_BASE)
    _seguro(render_por_nombre[activa], api)


# ===================== ARRANQUE =====================

def main() -> None:
    # Primer punto del run: aqui el `st.radio` de pestanas aun no existe, asi
    # que es el unico sitio seguro para borrar su clave tras un cierre de
    # sesion.
    if st.session_state.pop("_olvidar_pestana", False):
        st.session_state.pop("pestana_activa", None)
        st.session_state.pop("busqueda_global", None)
        st.session_state.pop("_busqueda_sin_resultado", None)
    api = st.session_state.get("api")
    if api is None or not api.autenticado:
        api = _restaurar_sesion()
        if api is None:
            _login()
            return
    _panel(api)


if __name__ == "__main__":
    main()
