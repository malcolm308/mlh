"""Enlaces cortos de descarga.

La app del cliente ya se distribuye solo por Google Play, asi que sus enlaces
cortos redirigen a la ficha de Play. Los del chofer siguen apuntando al APK de
`/static`:

    GET /c64  -> Google Play (cliente)
    GET /c32  -> Google Play (cliente)
    GET /d64  -> APK del chofer
    GET /d32  -> APK del chofer

La redireccion del APK es **relativa** a proposito: Render termina el TLS en su
proxy y una URL absoluta construida con `request.url` podria salir en
`http://`, que Android bloquea. Con `/static/...` el telefono sigue hablando
https.
"""
from pathlib import Path

from fastapi import APIRouter, HTTPException
from fastapi.responses import RedirectResponse

router = APIRouter(tags=["descargas"])

STATIC_DIR = Path(__file__).resolve().parent.parent / "static"

# Ficha de Play del cliente. Es el destino de /c64 y /c32: la app del pasajero
# ya no se reparte como APK desde Render.
PLAY_CLIENTE = (
    "https://play.google.com/store/apps/details"
    "?id=com.taxirapid.taxi_client&pcampaignid=web_share"
)

APK_CHOFER = "RapiTaxi_Chofer.apk"


def _redirigir_al_play() -> RedirectResponse:
    """302 a la ficha de Play del cliente, sin cachear la redireccion."""
    return RedirectResponse(
        url=PLAY_CLIENTE,
        status_code=302,
        headers={"Cache-Control": "no-store"},
    )


def _redirigir_al_apk(archivo: str) -> RedirectResponse:
    """302 al APK de `/static`, o 404 claro si todavia no se publico."""
    if not (STATIC_DIR / archivo).is_file():
        raise HTTPException(
            status_code=404, detail=f"APK no publicado: {archivo}")
    # `no-store` para que WhatsApp y los navegadores no cacheen la redireccion
    # cuando se publique una version nueva con el mismo nombre.
    return RedirectResponse(
        url=f"/static/{archivo}",
        status_code=302,
        headers={"Cache-Control": "no-store"},
    )


@router.get("/c64", include_in_schema=False)
def apk_cliente_64() -> RedirectResponse:
    """El cliente se instala desde Google Play."""
    return _redirigir_al_play()


@router.get("/c32", include_in_schema=False)
def apk_cliente_32() -> RedirectResponse:
    """Compatibilidad con el enlace antiguo de 32 bits: tambien va a Play."""
    return _redirigir_al_play()


@router.get("/d64", include_in_schema=False)
def apk_chofer_64() -> RedirectResponse:
    """APK universal del chofer (sirve para 32 y 64 bits)."""
    return _redirigir_al_apk(APK_CHOFER)


@router.get("/d32", include_in_schema=False)
def apk_chofer_32() -> RedirectResponse:
    """Enlace antiguo de 32 bits: apunta al mismo APK universal."""
    return _redirigir_al_apk(APK_CHOFER)
