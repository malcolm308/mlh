# Martin 2.0 (publicado el 2/12/2026) cambio las imagenes Docker a Wolfi sobre
# `scratch`: no traen shell ni gestor de paquetes y corren como uid 65532. Con
# `:latest` el build empezaba a fallar en el `RUN apt-get` de abajo
# (`exec /bin/sh: no such file or directory`). Este Dockerfile necesita shell,
# `wget` y root para el entrypoint, asi que se fija la ultima 1.x.
# Migrar a 2.x es un cambio aparte: `martin health` en vez del HEALTHCHECK con
# wget, usuario no root y configuracion nueva.
FROM ghcr.io/maplibre/martin:1.16.1

USER root

RUN apt-get update && apt-get install -y --no-install-recommends \
      wget ca-certificates \
    && rm -rf /var/lib/apt/lists/*

ENV MBTILES_URL=""
ENV MBTILES_SHA256=""
ENV MBTILES_PATH=/data/cuba.mbtiles

COPY tileserver/styles /styles
COPY tileserver/fonts /fonts
COPY martin/entrypoint.sh /entrypoint.sh

RUN chmod +x /entrypoint.sh

EXPOSE 10000

HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
    CMD wget -q -O /dev/null "http://127.0.0.1:${PORT:-10000}/health" || exit 1

ENTRYPOINT ["/entrypoint.sh"]
