-- =====================================================================
--  0009_fare_contract.sql
--  Contrato tarifario congelado del viaje (cierre offline determinista)
-- =====================================================================

BEGIN;

ALTER TABLE trips
    ADD COLUMN IF NOT EXISTS fare_contract JSONB;

CREATE TABLE IF NOT EXISTS schema_migrations (
    version     TEXT PRIMARY KEY,
    applied_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    notas       TEXT
);

INSERT INTO schema_migrations (version, notas)
VALUES ('0009_fare_contract',
        'Contrato tarifario congelado por viaje para cierre offline con precio definitivo')
ON CONFLICT (version) DO NOTHING;

COMMIT;
