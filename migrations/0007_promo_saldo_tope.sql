-- =====================================================================
--  0007_promo_saldo_tope.sql
--  RapiTaxi -- Tope del saldo promocional segun la distancia del viaje
-- =====================================================================
--  Que hace
--  --------
--  * Anade a `promociones` la fraccion maxima del precio que la bolsa
--    promocional (campana masiva) puede cubrir en cada tramo de distancia:
--      - carreras cortas  (<= coef_corto_km)  : promo_tope_corto = 0.50 (50 %)
--      - carreras medias  (<= coef_medio_km)  : promo_tope_medio = 0.80 (80 %)
--      - carreras largas  (>  coef_medio_km)  : promo_tope_largo = 1.00 (100 %)
--
--  Garantias
--  ---------
--  * 100 % ADITIVA e IDEMPOTENTE: solo anade columnas con DEFAULT.
--  * Con los valores por defecto, la regla 50/80/100 queda activa al
--    aplicar la migracion (no requiere configurar nada en el panel).
--
--  Reversion: 0007_promo_saldo_tope_rollback.sql
-- =====================================================================

BEGIN;

ALTER TABLE promociones
    ADD COLUMN IF NOT EXISTS promo_tope_corto NUMERIC(5,4) NOT NULL DEFAULT 0.5000,
    ADD COLUMN IF NOT EXISTS promo_tope_medio NUMERIC(5,4) NOT NULL DEFAULT 0.8000,
    ADD COLUMN IF NOT EXISTS promo_tope_largo NUMERIC(5,4) NOT NULL DEFAULT 1.0000;

CREATE TABLE IF NOT EXISTS schema_migrations (
    version     TEXT PRIMARY KEY,
    applied_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    notas       TEXT
);

INSERT INTO schema_migrations (version, notas)
VALUES ('0007_promo_saldo_tope',
        'Tope del saldo promocional por distancia: cortas 50 %, medias 80 %, largas 100 %')
ON CONFLICT (version) DO NOTHING;

COMMIT;
