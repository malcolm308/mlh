"""Genera `static/styles/taxi.json` a partir del estilo de Martin.

El estilo de `tileserver/styles/taxi.json` usa rutas relativas (`/cuba` y
`/fonts/...`) porque Martin lo sirve desde su propio host. La copia que sirve
el backend necesita URLs absolutas para que MapLibre encuentre las teselas y
las fuentes aunque el JSON venga de otro origen (por ejemplo, el backend de
Render).

Uso:
    python scripts/exportar_estilo_publico.py

El resultado se publica en `/static/styles/taxi.json` y la app DEV puede
apuntar ahi con:

    --dart-define=MAP_STYLE_URL=https://<api>/static/styles/taxi.json

Asi el estilo se puede actualizar desplegando solo el backend, sin esperar a
que se reconstruya el servicio de Martin.
"""
import json
from pathlib import Path

RAIZ = Path(__file__).resolve().parent.parent
ORIGEN = RAIZ / "tileserver" / "styles" / "taxi.json"
DESTINO = RAIZ / "static" / "styles" / "taxi.json"

MARTIN = "https://mlh-tdyg.onrender.com"
API = "https://rapitaxi-api-fws6.onrender.com"


def main() -> None:
    estilo = json.loads(ORIGEN.read_text(encoding="utf-8"))

    estilo["sources"]["openmaptiles"]["url"] = f"{MARTIN}/cuba"
    estilo["sources"]["openmaptiles"]["maxzoom"] = 16
    estilo["glyphs"] = f"{MARTIN}/fonts/{{fontstack}}/{{range}}.pbf"

    sprite = estilo.get("sprite")
    if isinstance(sprite, str) and sprite.startswith("/"):
        estilo["sprite"] = API + sprite

    DESTINO.parent.mkdir(parents=True, exist_ok=True)
    DESTINO.write_text(
        json.dumps(estilo, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )

    print(f"estilo publico: {DESTINO}")
    print(f"capas: {len(estilo['layers'])}")
    print(f"fuente: {estilo['sources']['openmaptiles']['url']}")
    print(f"glyphs: {estilo['glyphs']}")
    print(f"sprite: {estilo.get('sprite')}")


if __name__ == "__main__":
    main()
