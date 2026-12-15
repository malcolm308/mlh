"""Utilidades de interfaz compartidas por las pestanas del panel web.

Aqui viven tres cosas que, si estuvieran repetidas en cada pestana, se
desincronizarian a la primera:

* el formato de dinero, fechas y tiempos de espera,
* la cache por sesion con TTL (para que el auto-refresco de 10 s no dispare
  seis peticiones al backend cada vez),
* el aviso de un solo uso (`flash`) que sobrevive a un `st.rerun`.
"""

from __future__ import annotations

import html as _html
import io
import os
import time
from datetime import date, datetime, timedelta, timezone
from typing import Any, Callable, Iterable, Optional

import pandas as pd
import streamlit as st

ESTADOS_VIAJE = {
    "requested": "Solicitado",
    "accepted": "Aceptado",
    "driver_on_the_way": "Chofer en camino",
    "driver_arrived": "Chofer llegó",
    "in_progress": "En curso",
    "completed": "Completado",
    "cancelled": "Cancelado",
    "expired": "Expirado",
}

ESTADOS_CUENTA = {
    "pendiente": "Pendiente",
    "aprobado": "Aprobado",
    "rechazado": "Rechazado",
}

FOTO_LABELS = {
    "vehiculo_exterior_frente": "Exterior · frente",
    "vehiculo_exterior_atras": "Exterior · atrás",
    "vehiculo_interior_frente": "Interior · frente",
    "vehiculo_interior_atras": "Interior · atrás",
    "circulacion": "Circulación",
    "licencia_frente": "Licencia · frente",
    "licencia_atras": "Licencia · dorso",
    "license_front": "Licencia · frente",
    "license_back": "Licencia · dorso",
}


# ===================== FORMATO =====================

def dinero(valor: Any, sufijo: str = " CUP") -> str:
    """1234.5 -> '1,234.50 CUP'. Un valor vacio se pinta como raya."""
    if valor is None or valor == "":
        return "—"
    try:
        numero = float(valor)
    except (TypeError, ValueError):
        return "—"
    texto = "{:,.2f}".format(numero)
    return texto + sufijo


def numero(valor: Any, decimales: int = 2) -> str:
    if valor is None or valor == "":
        return "—"
    try:
        return ("{:,.%df}" % decimales).format(float(valor))
    except (TypeError, ValueError):
        return "—"


# ===================== HORA OFICIAL DE CUBA =====================
#
# El panel corre en Render (UTC) y los timestamps del backend llegan en UTC
# naive: Postgres guarda `datetime.now(timezone.utc)` en columnas TIMESTAMP y
# Mongo devuelve `datetime.utcnow()`. Las apps de cliente y chofer pintan la
# hora de Cuba, asi que el panel tiene que hacer la misma conversion o muestra
# las fechas 4 horas adelantadas (y de noche, un dia de mas).
#
# En 2026 Cuba NO atraso el reloj: se quedo en horario de verano (UTC-4) todo
# el ano. El desfase se puede cambiar con `CUBA_UTC_OFFSET` sin tocar codigo,
# igual que en el backend (`tiempo_cuba.py`).
_DEFECTO_CUBA = -4


def offset_cuba() -> int:
    """Desfase de Cuba respecto a UTC, en horas (negativo)."""
    try:
        return int(os.getenv("CUBA_UTC_OFFSET", str(_DEFECTO_CUBA)))
    except (TypeError, ValueError):
        return _DEFECTO_CUBA


CUBA_TZ = timezone(timedelta(hours=offset_cuba()), "Cuba")


def ahora_cuba() -> datetime:
    """Ahora en hora oficial de Cuba (aware)."""
    return datetime.now(CUBA_TZ)


def fecha_cuba() -> date:
    """Dia actual en hora oficial de Cuba."""
    return ahora_cuba().date()


def _solo_fecha(valor: Any) -> bool:
    """True si el valor es un dia sin hora (no debe cruzar de zona).

    Lo usan campos como `fecha_expiracion` o el dia de las metricas: ahi
    `2026-11-14` significa el 14, no las 20:00 del 13 en Cuba.
    """
    if isinstance(valor, datetime):
        return False
    if isinstance(valor, date):
        return True
    texto = str(valor).strip()
    return (len(texto) == 10 and texto[4] == "-" and texto[7] == "-"
            and texto.replace("-", "").isdigit())


def _parsear(valor: Any) -> Optional[datetime]:
    if valor is None or valor == "":
        return None
    if isinstance(valor, datetime):
        return valor
    if isinstance(valor, date):
        return datetime(valor.year, valor.month, valor.day)
    texto = str(valor).strip().replace("Z", "+00:00")
    try:
        return datetime.fromisoformat(texto)
    except ValueError:
        return None


def _a_hora_cuba(momento: datetime) -> datetime:
    """UTC naive (o aware) -> hora de Cuba."""
    if momento.tzinfo is None:
        momento = momento.replace(tzinfo=timezone.utc)
    return momento.astimezone(CUBA_TZ)


def fecha_hora(valor: Any) -> str:
    momento = _parsear(valor)
    if not momento:
        return "—"
    if not _solo_fecha(valor):
        momento = _a_hora_cuba(momento)
    return momento.strftime("%d/%m/%Y %H:%M")


def fecha(valor: Any) -> str:
    """Dia tal cual viene (sin conversion de zona).

    Es para fechas de calendario (`fecha_expiracion`, `dia` de las metricas),
    no para timestamps. Un timestamp se pinta con `fecha_hora`.
    """
    momento = _parsear(valor)
    if not momento:
        return "—"
    return momento.strftime("%d/%m/%Y")


def espera(segundos: Any) -> str:
    """Segundos -> '4 min 12 s'. Lo que usa la tabla de huerfanos."""
    if segundos is None:
        return "—"
    try:
        total = max(0, int(segundos))
    except (TypeError, ValueError):
        return "—"
    if total < 60:
        return "%d s" % total
    minutos, resto = divmod(total, 60)
    if minutos < 60:
        return "%d min %02d s" % (minutos, resto)
    horas, minutos = divmod(minutos, 60)
    return "%d h %02d min" % (horas, minutos)


def estado_viaje(valor: Any) -> str:
    return ESTADOS_VIAJE.get(str(valor or ""), str(valor or "—"))


def estado_cuenta(valor: Any) -> str:
    return ESTADOS_CUENTA.get(str(valor or "").lower(),
                             str(valor or "—").capitalize())


def tipo_vehiculo(valor: Any) -> str:
    texto = str(valor or "").strip()
    if not texto:
        return "—"
    return texto[0].upper() + texto[1:]


def recortar(valor: Any, largo: int = 34) -> str:
    texto = str(valor or "").strip() or "—"
    if len(texto) <= largo:
        return texto
    return texto[: largo - 1].rstrip() + "…"


# ===================== CACHE POR SESION =====================

def cargar(clave: str, ttl: int, loader: Callable[[], Any],
           forzar: bool = False) -> Any:
    """Devuelve el dato cacheado o lo pide al backend y lo guarda.

    La cache vive en `st.session_state`, asi que es por sesion de navegador y
    nunca se comparte entre administradores. `ttl` en segundos.
    """
    cache = st.session_state.setdefault("_cache", {})
    ahora = time.time()
    entrada = cache.get(clave)
    if not forzar and entrada and (ahora - entrada["t"]) < ttl:
        return entrada["data"]
    dato = loader()
    cache[clave] = {"t": ahora, "data": dato}
    return dato


def invalidar(*prefijos: str) -> None:
    """Borra la cache. Sin argumentos, la vacia entera.

    Con prefijos borra todas las claves que empiecen por ellos, porque las
    pestanas usan claves como `vehiculos:pendiente` o `viajes:resumen:2026-11-08`.
    """
    cache = st.session_state.get("_cache")
    if not cache:
        return
    if not prefijos:
        st.session_state["_cache"] = {}
        return
    for clave in list(cache):
        if any(clave.startswith(p) for p in prefijos):
            cache.pop(clave, None)


# ===================== AVISOS =====================

def flash(tipo: str, texto: str) -> None:
    """Guarda un aviso para mostrarlo despues del `st.rerun`."""
    st.session_state["_flash"] = (tipo, texto)


def mostrar_flash() -> None:
    aviso = st.session_state.pop("_flash", None)
    if not aviso:
        return
    tipo, texto = aviso
    funcion = getattr(st, tipo, st.info)
    funcion(texto)


# ===================== TABLAS =====================

def tabla(filas: Iterable[dict], vacio: str = "No hay datos para mostrar.",
          altura: Optional[int] = None) -> None:
    datos = list(filas)
    if not datos:
        st.info(vacio)
        return
    marco = pd.DataFrame(datos)
    st.dataframe(marco, hide_index=True, height=altura)


def etiqueta_viaje(v: dict) -> str:
    """Etiqueta legible para un selectbox. Nunca incluye ids."""
    pasajero = v.get("client_name") or v.get("client_phone") or "Pasajero"
    origen = recortar(v.get("request_address"), 30)
    destino = recortar(v.get("dropoff_address"), 30)
    return "%s · %s → %s" % (pasajero, origen, destino)


# ===================== IMAGENES =====================

def imagen_desde_bytes(datos: bytes):
    """Convierte JPEG/WebP/HEIC a algo que `st.image` entienda.

    Los iPhone suben HEIC y Streamlit no lo abre solo. Si Pillow no esta
    disponible se devuelven los bytes tal cual: es preferible intentarlo a
    romper la pestana entera.
    """
    try:
        from PIL import Image
    except Exception:
        return datos

    try:
        from pillow_heif import register_heif_opener

        register_heif_opener()
    except Exception:
        pass

    try:
        imagen = Image.open(io.BytesIO(datos))
        imagen.load()
        if imagen.mode not in ("RGB", "RGBA"):
            imagen = imagen.convert("RGB")
        return imagen
    except Exception:
        return datos


# ===================== SISTEMA VISUAL =====================
#
# Paleta y piezas compartidas del rediseño (Opción A). El panel sigue siendo
# Streamlit puro: no hay React ni un build aparte. Todo lo visual vive aquí
# para que las 12 vistas usen los mismos tokens.

PALETA = {
    "bg": "#020617",
    "surface": "#0b1220",
    "surface_2": "#111c2e",
    "border": "#1e293b",
    "text": "#e2e8f0",
    "muted": "#94a3b8",
    "accent": "#facc15",
    "accent_2": "#f59e0b",
}

TONOS = {
    "accent": ("#facc15", "rgba(250, 204, 21, .13)"),
    "emerald": ("#34d399", "rgba(52, 211, 153, .13)"),
    "amber": ("#fbbf24", "rgba(251, 191, 36, .13)"),
    "rose": ("#fb7185", "rgba(251, 113, 133, .13)"),
    "sky": ("#38bdf8", "rgba(56, 189, 248, .13)"),
    "violet": ("#a78bfa", "rgba(167, 139, 250, .13)"),
    "slate": ("#94a3b8", "rgba(148, 163, 184, .13)"),
}

# Estado -> tono del badge. Se usa en tablas y tarjetas.
TONO_POR_ESTADO = {
    "requested": "amber",
    "accepted": "sky",
    "driver_on_the_way": "sky",
    "driver_arrived": "violet",
    "in_progress": "emerald",
    "completed": "emerald",
    "cancelled": "rose",
    "expired": "slate",
    "pendiente": "amber",
    "aprobado": "emerald",
    "rechazado": "rose",
    "activo": "emerald",
    "inactivo": "slate",
    "en_linea": "emerald",
    "en línea": "emerald",
    "pausado": "amber",
    "bloqueado": "rose",
}


def esc(valor: Any) -> str:
    """Escapa texto para HTML. Toda tabla/tarjeta debe pasar por aquí."""
    return _html.escape(str(valor if valor is not None else ""), quote=True)


def logo_svg(size: int = 40) -> str:
    """Rayo amarillo sobre cuadrado negro redondeado, en SVG inline."""
    return (
        '<svg width="%d" height="%d" viewBox="0 0 64 64" fill="none" '
        'xmlns="http://www.w3.org/2000/svg" role="img" aria-label="RapiTaxi">'
        '<rect width="64" height="64" rx="16" fill="#05070d"/>'
        '<rect x="0.75" y="0.75" width="62.5" height="62.5" rx="15.25" '
        'stroke="#1e293b" stroke-width="1.5"/>'
        '<path d="M37.5 6L18.5 35H30.5L24.5 58L46.5 27H34.5L37.5 6Z" '
        'fill="#facc15"/>'
        "</svg>" % (size, size)
    )


def marca_html(size: int = 38) -> str:
    """Logo + nombre para la cabecera del sidebar y el login."""
    return (
        '<div class="rt-brand">%s<div class="rt-brand-text">'
        '<div class="rt-brand-name">RAPITAXI</div>'
        '<div class="rt-brand-sub">Panel de administración</div>'
        "</div></div>" % logo_svg(size)
    )


def iniciales(email: str = "") -> str:
    """Dos iniciales para el avatar del topbar."""
    limpio = (email or "").strip()
    if not limpio:
        return "RT"
    partes = [p for p in limpio.replace(".", " ").replace("_", " ").split()
              if p]
    if len(partes) >= 2:
        return (partes[0][0] + partes[1][0]).upper()
    return limpio[:2].upper()


def badge(texto: Any, tono: str = "slate", punto: bool = True) -> str:
    """Badge de estado con punto coloreado, listo para `st.markdown`."""
    color, fondo = TONOS.get(tono, TONOS["slate"])
    punto_html = ('<span class="rt-dot" style="background:%s"></span>' % color
                  if punto else "")
    return (
        '<span class="rt-badge" style="color:%s;background:%s;'
        'border-color:%s33">%s%s</span>'
        % (color, fondo, color, punto_html, esc(texto))
    )


def badge_estado(estado: Any) -> str:
    """Badge a partir de un estado interno (`completed`, `pendiente`, ...)."""
    clave = str(estado or "").strip().lower()
    tono = TONO_POR_ESTADO.get(clave, "slate")
    return badge(estado_viaje(estado) if clave in ESTADOS_VIAJE else estado,
                 tono)


def tarjeta_metrica(titulo: str, valor: Any, detalle: str = "",
                    tono: str = "accent", icono: str = "") -> str:
    """Tarjeta de KPI con etiqueta, número grande y detalle opcional."""
    color, fondo = TONOS.get(tono, TONOS["accent"])
    icono_html = ""
    if icono:
        icono_html = (
            '<span class="rt-card-icon" style="color:%s;background:%s">%s</span>'
            % (color, fondo, esc(icono))
        )
    detalle_html = ('<div class="rt-card-hint">%s</div>' % esc(detalle)
                    if detalle else "")
    return (
        '<div class="rt-card rt-metric-card">'
        '<div class="rt-card-head"><span class="rt-card-label">%s</span>%s</div>'
        '<div class="rt-card-value">%s</div>%s</div>'
        % (esc(titulo), icono_html, esc(valor), detalle_html)
    )


def donut(valor: float, total: float, etiqueta: str = "",
          tono: str = "accent", tamano: int = 132) -> str:
    """Donut conic-gradient sin librerías de gráficos."""
    try:
        total = float(total)
        valor = float(valor)
    except (TypeError, ValueError):
        total, valor = 0.0, 0.0
    pct = 0.0 if total <= 0 else max(0.0, min(100.0, valor * 100.0 / total))
    color, _ = TONOS.get(tono, TONOS["accent"])
    return (
        '<div class="rt-donut" style="width:%dpx;height:%dpx;'
        'background:conic-gradient(%s 0 %.2f%%, #1e293b %.2f%% 100%%)">'
        '<div class="rt-donut-hole" style="width:%dpx;height:%dpx">'
        '<div class="rt-donut-value">%.0f%%</div>'
        '<div class="rt-donut-label">%s</div></div></div>'
        % (tamano, tamano, color, pct, pct, int(tamano * 0.68),
           int(tamano * 0.68), pct, esc(etiqueta))
    )


def barra_zona(nombre: str, valor: float, maximo: float,
               detalle: str = "", tono: str = "accent") -> str:
    """Barra horizontal para el ranking de zonas."""
    try:
        maximo = float(maximo)
        valor = float(valor)
    except (TypeError, ValueError):
        maximo, valor = 0.0, 0.0
    pct = 0.0 if maximo <= 0 else max(0.0, min(100.0, valor * 100.0 / maximo))
    color, _ = TONOS.get(tono, TONOS["accent"])
    detalle_html = ('<div class="rt-zone-hint">%s</div>' % esc(detalle)
                    if detalle else "")
    return (
        '<div class="rt-zone">'
        '<div class="rt-zone-head"><span>%s</span><b>%s</b></div>'
        '<div class="rt-zone-bar"><div class="rt-zone-fill" '
        'style="width:%.2f%%;background:%s"></div></div>%s</div>'
        % (esc(nombre), esc(numero(valor, 0)), pct, color, detalle_html)
    )


def seccion(titulo: str, descripcion: str = "") -> None:
    """Encabezado de sección con la misma jerarquía en todas las vistas."""
    extra = ('<div class="rt-section-sub">%s</div>' % esc(descripcion)
             if descripcion else "")
    st.markdown(
        '<div class="rt-section"><div class="rt-section-title">%s</div>%s</div>'
        % (esc(titulo), extra),
        unsafe_allow_html=True,
    )


# ===================== ESTILOS =====================

def inyectar_css() -> None:
    st.markdown(
        """
        <style>
        @import url('https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700;800&display=swap');

        :root {
            --rt-bg: #020617;
            --rt-surface: #0b1220;
            --rt-surface-2: #111c2e;
            --rt-border: #1e293b;
            --rt-text: #e2e8f0;
            --rt-muted: #94a3b8;
            --rt-accent: #facc15;
            --rt-accent-2: #f59e0b;
            --rt-radius: 16px;
        }

        html, body, .stApp, .stMarkdown, .stText, button, input, textarea,
        select, [class*="st-"] {
            font-family: 'Inter', -apple-system, BlinkMacSystemFont, 'Segoe UI',
                sans-serif;
        }

        /* Streamlit dibuja los iconos con la fuente de Material Symbols y un
           texto de ligadura (`keyboard_double_arrow_right`, `keyboard_arrow_right`).
           El selector `[class*="st-"]` de arriba tambien alcanza a esos spans
           (sus clases son `st-emotion-cache-...`) y, sin esta regla, el icono
           se ve como el nombre de la ligadura. */
        [data-testid="stIconMaterial"],
        [data-testid="stIconMaterial"] *,
        .material-symbols-rounded,
        .material-symbols-outlined {
            font-family: 'Material Symbols Rounded' !important;
            font-feature-settings: 'liga' !important;
            -webkit-font-feature-settings: 'liga' !important;
            font-weight: normal !important;
            font-style: normal !important;
            letter-spacing: normal !important;
            text-transform: none !important;
            white-space: nowrap !important;
            direction: ltr !important;
        }

        .stApp {
            background:
                radial-gradient(1100px 500px at 15% -10%,
                    rgba(250, 204, 21, .06), transparent 60%),
                radial-gradient(900px 500px at 100% 0%,
                    rgba(56, 189, 248, .05), transparent 55%),
                var(--rt-bg);
        }

        [data-testid="stHeader"] { background: transparent; }
        [data-testid="stToolbar"] { right: 1rem; }
        /* El panel no se despliega desde Streamlit Cloud: se oculta el boton
           Deploy y el menu hamburguesa para dejar solo la interfaz propia. */
        [data-testid="stAppDeployButton"] { display: none !important; }
        #MainMenu { visibility: hidden; }
        [data-testid="stSidebarCollapsedControl"] button {
            background: var(--rt-surface);
            border: 1px solid var(--rt-border);
            color: var(--rt-text);
            border-radius: 10px;
        }
        .block-container {
            padding-top: 1.1rem;
            padding-bottom: 3rem;
            max-width: 1500px;
        }

        /* ---------- sidebar ---------- */
        [data-testid="stSidebar"] {
            background: #020617;
            border-right: 1px solid var(--rt-border);
        }
        [data-testid="stSidebar"] > div:first-child {
            padding-top: 1.1rem;
        }
        [data-testid="stSidebar"] .block-container { padding-top: 0; }
        [data-testid="stSidebar"] hr { border-color: var(--rt-border); }

        .rt-brand {
            display: flex;
            align-items: center;
            gap: .7rem;
            padding: .1rem .25rem 1rem;
        }
        .rt-brand-text { line-height: 1.1; }
        .rt-brand-name {
            color: #f8fafc;
            font-weight: 800;
            letter-spacing: .12em;
            font-size: .98rem;
        }
        .rt-brand-sub {
            color: var(--rt-muted);
            font-size: .7rem;
            margin-top: .18rem;
        }

        .rt-nav-group {
            color: #64748b;
            font-size: .67rem;
            font-weight: 700;
            letter-spacing: .14em;
            text-transform: uppercase;
            margin: 1.05rem .35rem .35rem;
        }
        .rt-nav-group:first-of-type { margin-top: .2rem; }

        [data-testid="stSidebar"] .stButton > button {
            width: 100%;
            justify-content: flex-start;
            text-align: left;
            background: transparent;
            color: #cbd5e1;
            border: 1px solid transparent;
            border-radius: 10px;
            padding: .52rem .7rem;
            font-weight: 500;
            transition: background .15s ease, color .15s ease,
                border-color .15s ease;
        }
        [data-testid="stSidebar"] .stButton > button:hover {
            background: rgba(148, 163, 184, .10);
            border-color: rgba(148, 163, 184, .16);
            color: #f8fafc;
        }
        [data-testid="stSidebar"] .stButton > button[kind="primary"] {
            background: linear-gradient(135deg, #facc15, #f59e0b);
            color: #0f172a;
            border-color: transparent;
            font-weight: 700;
            box-shadow: 0 10px 24px -12px rgba(250, 204, 21, .8);
        }
        [data-testid="stSidebar"] .stButton > button[kind="primary"]:hover {
            color: #0f172a;
            filter: brightness(1.04);
        }

        /* ---------- topbar ---------- */
        .rt-topbar {
            display: flex;
            align-items: center;
            justify-content: space-between;
            gap: 1rem;
            margin: .1rem 0 .9rem;
        }
        .rt-title {
            color: #f8fafc;
            font-size: 1.55rem;
            font-weight: 800;
            letter-spacing: -.02em;
            line-height: 1.15;
        }
        .rt-subtitle {
            color: var(--rt-muted);
            font-size: .82rem;
            margin-top: .2rem;
        }
        .rt-avatar {
            width: 42px;
            height: 42px;
            border-radius: 50%;
            display: grid;
            place-items: center;
            font-weight: 800;
            font-size: .82rem;
            color: #0f172a;
            background: linear-gradient(135deg, #facc15, #f59e0b);
            box-shadow: 0 8px 20px -10px rgba(250, 204, 21, .8);
        }
        .rt-sidebar-status {
            display: flex;
            flex-wrap: wrap;
            gap: .35rem;
            margin: .1rem .2rem .35rem;
        }
        .rt-sidebar-user {
            color: var(--rt-muted);
            font-size: .74rem;
            margin: 0 .35rem .55rem;
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
        }
        .rt-avatar-wrap {
            display: flex;
            align-items: center;
            justify-content: center;
            height: 42px;
        }

        /* Streamlit 1.39+ agrega `st-key-<key>` al contenedor de cada widget.
           Asi se estilizan el buscador y la campana del topbar sin depender
           de la posicion en el DOM. */
        .st-key-busqueda_global input {
            height: 42px;
            border-radius: 12px;
        }
        .st-key-btn_campana_topbar button {
            width: 42px;
            height: 42px;
            padding: 0;
            border-radius: 50%;
            background: var(--rt-surface);
            color: var(--rt-text);
            border: 1px solid var(--rt-border);
        }
        .st-key-btn_campana_topbar button:hover {
            border-color: #334155;
            background: var(--rt-surface-2);
        }
        [data-testid="stForm"] { border: none; padding: 0; }

        /* ---------- cards ---------- */
        .rt-card {
            background: linear-gradient(180deg,
                rgba(17, 28, 46, .96), rgba(11, 18, 32, .96));
            border: 1px solid var(--rt-border);
            border-radius: var(--rt-radius);
            padding: 1rem 1.1rem;
            margin-bottom: .55rem;
        }
        .rt-metric-card { min-height: 108px; }
        .rt-card-head {
            display: flex;
            align-items: center;
            justify-content: space-between;
            gap: .5rem;
        }
        .rt-card-label {
            color: var(--rt-muted);
            font-size: .7rem;
            font-weight: 700;
            letter-spacing: .1em;
            text-transform: uppercase;
        }
        .rt-card-icon {
            width: 28px;
            height: 28px;
            border-radius: 9px;
            display: grid;
            place-items: center;
            font-size: .9rem;
        }
        .rt-card-value {
            color: #f8fafc;
            font-size: 1.55rem;
            font-weight: 800;
            letter-spacing: -.02em;
            font-variant-numeric: tabular-nums;
            margin-top: .35rem;
            line-height: 1.15;
        }
        .rt-card-hint {
            color: #64748b;
            font-size: .76rem;
            margin-top: .3rem;
        }

        /* ---------- badges ---------- */
        .rt-badge {
            display: inline-flex;
            align-items: center;
            gap: .4rem;
            padding: .22rem .58rem;
            border-radius: 999px;
            border: 1px solid;
            font-size: .72rem;
            font-weight: 600;
            white-space: nowrap;
        }
        .rt-dot {
            width: 7px;
            height: 7px;
            border-radius: 50%;
            display: inline-block;
            flex: 0 0 auto;
        }

        /* ---------- donut ---------- */
        .rt-donut {
            border-radius: 50%;
            display: grid;
            place-items: center;
            margin: .2rem auto .4rem;
        }
        .rt-donut-hole {
            border-radius: 50%;
            background: var(--rt-surface);
            display: grid;
            place-items: center;
            align-content: center;
            text-align: center;
        }
        .rt-donut-value {
            color: #f8fafc;
            font-size: 1.2rem;
            font-weight: 800;
            font-variant-numeric: tabular-nums;
        }
        .rt-donut-label {
            color: var(--rt-muted);
            font-size: .68rem;
            margin-top: .1rem;
        }

        /* ---------- zone bars ---------- */
        .rt-zone { margin: .7rem 0; }
        .rt-zone-head {
            display: flex;
            justify-content: space-between;
            gap: .5rem;
            color: #cbd5e1;
            font-size: .82rem;
            margin-bottom: .3rem;
        }
        .rt-zone-head b {
            color: #f8fafc;
            font-variant-numeric: tabular-nums;
        }
        .rt-zone-bar {
            height: 8px;
            border-radius: 999px;
            background: #1e293b;
            overflow: hidden;
        }
        .rt-zone-fill {
            height: 100%;
            border-radius: 999px;
            transition: width .4s ease;
        }
        .rt-zone-hint {
            color: #64748b;
            font-size: .7rem;
            margin-top: .25rem;
        }

        /* ---------- secciones ---------- */
        .rt-section { margin: .2rem 0 .8rem; }
        .rt-section-title {
            color: #f8fafc;
            font-size: 1.05rem;
            font-weight: 700;
            letter-spacing: -.01em;
        }
        .rt-section-sub {
            color: var(--rt-muted);
            font-size: .8rem;
            margin-top: .18rem;
        }

        /* ---------- widgets de Streamlit ---------- */
        div[data-testid="stMetric"] {
            background: linear-gradient(180deg,
                rgba(17, 28, 46, .96), rgba(11, 18, 32, .96));
            border: 1px solid var(--rt-border);
            border-radius: var(--rt-radius);
            padding: .85rem 1rem;
        }
        div[data-testid="stMetricLabel"] { color: var(--rt-muted); }
        div[data-testid="stMetricValue"] {
            color: #f8fafc;
            font-variant-numeric: tabular-nums;
        }

        .stTextInput input, .stTextArea textarea, .stNumberInput input,
        .stDateInput input, .stSelectbox div[data-baseweb="select"] > div {
            background: var(--rt-surface) !important;
            color: var(--rt-text) !important;
            border-color: var(--rt-border) !important;
            border-radius: 10px !important;
        }
        .stTextInput input:focus, .stTextArea textarea:focus,
        .stNumberInput input:focus {
            border-color: var(--rt-accent) !important;
            box-shadow: 0 0 0 1px var(--rt-accent) !important;
        }

        .stButton > button {
            border-radius: 10px;
            font-weight: 600;
        }
        .stButton > button[kind="primary"] {
            background: linear-gradient(135deg, #facc15, #f59e0b);
            color: #0f172a;
            border: none;
        }
        .stButton > button[kind="secondary"] {
            background: var(--rt-surface);
            color: var(--rt-text);
            border: 1px solid var(--rt-border);
        }
        .stButton > button[kind="secondary"]:hover {
            border-color: #334155;
            background: var(--rt-surface-2);
        }

        [data-testid="stVerticalBlockBorderWrapper"] {
            background: linear-gradient(180deg,
                rgba(17, 28, 46, .96), rgba(11, 18, 32, .96));
            border: 1px solid var(--rt-border) !important;
            border-radius: var(--rt-radius) !important;
        }
        [data-testid="stExpander"] {
            background: var(--rt-surface);
            border: 1px solid var(--rt-border);
            border-radius: 14px;
        }
        [data-testid="stDataFrame"] {
            border: 1px solid var(--rt-border);
            border-radius: 14px;
            overflow: hidden;
        }
        [data-testid="stAlert"] { border-radius: 14px; }

        .stTabs [data-baseweb="tab-list"] { gap: .35rem; }
        .stTabs [data-baseweb="tab"] {
            border-radius: 10px;
            padding: .4rem .8rem;
        }
        .stTabs [aria-selected="true"] {
            background: rgba(250, 204, 21, .12);
            color: var(--rt-accent);
        }

        /* ---------- alerta critica (se conserva) ---------- */
        .alerta-critica {
            background: #5b1418;
            border: 1px solid #ff5555;
            border-left: 8px solid #ff2d2d;
            color: #ffe8e8;
            padding: 16px 20px;
            border-radius: 14px;
            font-weight: 700;
            font-size: 1.35rem;
            line-height: 1.35;
            margin: 4px 0 14px;
        }
        .alerta-critica small {
            display: inline-block;
            margin-top: 6px;
            color: #ffc9c9;
            font-weight: 400;
            font-size: .95rem;
        }
        .nota-suave { color: var(--rt-muted); font-size: .88rem; }

        /* ---------- login ---------- */
        .rt-login {
            max-width: 460px;
            margin: 2.2rem auto 0;
            text-align: center;
        }
        .rt-login h1 {
            color: #f8fafc;
            font-size: 1.6rem;
            font-weight: 800;
            letter-spacing: .14em;
            margin: .9rem 0 .2rem;
        }
        .rt-login p {
            color: var(--rt-muted);
            font-size: .86rem;
            margin: 0 0 1.2rem;
        }
        .rt-login-card {
            background: linear-gradient(180deg,
                rgba(17, 28, 46, .98), rgba(11, 18, 32, .98));
            border: 1px solid var(--rt-border);
            border-radius: 20px;
            padding: 1.2rem 1.2rem .4rem;
            text-align: left;
            box-shadow: 0 30px 80px -40px rgba(0, 0, 0, .9);
        }

        /* ---------- responsive ---------- */
        @media (max-width: 1200px) {
            .block-container {
                padding-left: 1.1rem;
                padding-right: 1.1rem;
            }
        }
        @media (max-width: 900px) {
            .rt-title { font-size: 1.3rem; }
            .rt-card-value { font-size: 1.35rem; }
            .rt-metric-card { min-height: auto; }
            .rt-topbar { flex-wrap: wrap; }
        }
        @media (max-width: 640px) {
            .block-container {
                padding-top: .7rem;
                padding-left: .75rem;
                padding-right: .75rem;
            }
            .rt-title { font-size: 1.15rem; }
            .rt-subtitle { font-size: .74rem; }
            .rt-card { padding: .8rem .85rem; }
            .rt-card-value { font-size: 1.2rem; }
            .rt-section-title { font-size: .98rem; }
            .rt-donut {
                width: 110px !important;
                height: 110px !important;
            }
            .rt-donut-hole {
                width: 76px !important;
                height: 76px !important;
            }
            /* En un telefono las columnas se apilan: una tarjeta a lo ancho
               se lee mejor que cinco tarjetas del ancho de un dedo. */
            [data-testid="stHorizontalBlock"] { flex-wrap: wrap; }
            [data-testid="stHorizontalBlock"] > [data-testid="stColumn"] {
                flex: 1 1 100% !important;
                width: 100% !important;
                min-width: 100% !important;
            }
        }

        /* ---------- scrollbar ---------- */
        ::-webkit-scrollbar { width: 9px; height: 9px; }
        ::-webkit-scrollbar-track { background: #020617; }
        ::-webkit-scrollbar-thumb {
            background: #1e293b;
            border-radius: 999px;
        }
        ::-webkit-scrollbar-thumb:hover { background: #334155; }
        </style>
        """,
        unsafe_allow_html=True,
    )
