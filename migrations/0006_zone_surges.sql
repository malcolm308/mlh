-- =====================================================================
--  0006_zone_surges.sql
--  RapiTaxi -- Demanda dinamica: multiplicadores por municipio (La Habana)
-- =====================================================================
--  Que hace
--  --------
--  * Crea `zone_surges`: multiplicador vigente (0.50-1.50, paso 0.01),
--    modo manual/automatic, activo y pesos del modo automatico, por zona.
--  * Crea `zone_surge_history`: historial de cambios del multiplicador.
--  * Anade a `trips` las columnas del multiplicador CONGELADO al pedir
--    el viaje: surge_multiplier_applied, surge_zone_id, surge_locked_at.
--  * Inserta las 15 filas por defecto (multiplicador 1.00, modo manual).
--
--  Garantias
--  ---------
--  * 100% ADITIVA y IDEMPOTENTE. No modifica ni elimina nada existente.
--  * Los viajes ya guardados quedan con surge_* en NULL: el cierre los
--    interpreta como multiplicador 1.00, igual que antes de la migracion.
--  * Los poligonos de los municipios se cargan aparte con
--    scripts/cargar_zonas_habana.py (fuente: static/zonas_habana_raw.geojson).
--
--  Reversion: 0006_zone_surges_rollback.sql
-- =====================================================================

BEGIN;

CREATE TABLE IF NOT EXISTS zone_surges (
    zone_code  TEXT PRIMARY KEY,
    multiplier NUMERIC(4,2) NOT NULL DEFAULT 1.00
               CHECK (multiplier >= 0.5 AND multiplier <= 1.5),
    mode       TEXT NOT NULL DEFAULT 'manual'
               CHECK (mode IN ('manual', 'automatic')),
    active     BOOLEAN NOT NULL DEFAULT TRUE,
    weights    JSONB NOT NULL DEFAULT '{}'::jsonb,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_by TEXT
);

CREATE TABLE IF NOT EXISTS zone_surge_history (
    id          BIGSERIAL PRIMARY KEY,
    zone_code   TEXT NOT NULL,
    multiplier  NUMERIC(4,2) NOT NULL,
    mode        TEXT NOT NULL,
    reason      TEXT NOT NULL DEFAULT '',
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    created_by  TEXT
);
CREATE INDEX IF NOT EXISTS idx_surge_history_zona
    ON zone_surge_history (zone_code, created_at DESC);

-- Congelamiento del multiplicador en el viaje al solicitarse.
ALTER TABLE trips
    ADD COLUMN IF NOT EXISTS surge_multiplier_applied NUMERIC(4,2),
    ADD COLUMN IF NOT EXISTS surge_zone_id TEXT,
    ADD COLUMN IF NOT EXISTS surge_locked_at TIMESTAMPTZ;

-- Los 15 municipios, con multiplicador 1.00 (comportamiento actual) y
-- modo manual: la politica automatica la activa el panel por zona.
INSERT INTO zone_surges (zone_code, multiplier, mode, active)
VALUES
    ('habana_playa',          1.00, 'manual', TRUE),
    ('habana_plaza_rev',      1.00, 'manual', TRUE),
    ('habana_centro',         1.00, 'manual', TRUE),
    ('habana_vieja',          1.00, 'manual', TRUE),
    ('habana_regla',          1.00, 'manual', TRUE),
    ('habana_este',           1.00, 'manual', TRUE),
    ('habana_guanabacoa',     1.00, 'manual', TRUE),
    ('habana_san_miguel',     1.00, 'manual', TRUE),
    ('habana_diez_octubre',   1.00, 'manual', TRUE),
    ('habana_cerro',          1.00, 'manual', TRUE),
    ('habana_marianao',       1.00, 'manual', TRUE),
    ('habana_la_lisa',        1.00, 'manual', TRUE),
    ('habana_boyeros',        1.00, 'manual', TRUE),
    ('habana_arroyo_naranjo', 1.00, 'manual', TRUE),
    ('habana_cotorro',        1.00, 'manual', TRUE)
ON CONFLICT (zone_code) DO NOTHING;

CREATE TABLE IF NOT EXISTS schema_migrations (
    version     TEXT PRIMARY KEY,
    applied_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    notas       TEXT
);

INSERT INTO schema_migrations (version, notas)
VALUES ('0006_zone_surges',
        'Demanda dinamica: zone_surges + historial + columnas surge_* en trips; '
        'poligonos de los 15 municipios via scripts/cargar_zonas_habana.py')
ON CONFLICT (version) DO NOTHING;

COMMIT;
