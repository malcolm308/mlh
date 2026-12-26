-- =====================================================================
--  0006_zone_surges_rollback.sql
--  Revierte la migracion 0006 (demanda dinamica).
--
--  ADVERTENCIA: elimina zone_surges, su historial y las columnas de
--  congelamiento de `trips`. Solo se debe ejecutar si nunca se emitio
--  un viaje con multiplicador, porque los valores congelados se pierden.
-- =====================================================================

BEGIN;

DROP TABLE IF EXISTS zone_surge_history;
DROP TABLE IF EXISTS zone_surges;

ALTER TABLE trips
    DROP COLUMN IF EXISTS surge_multiplier_applied,
    DROP COLUMN IF EXISTS surge_zone_id,
    DROP COLUMN IF EXISTS surge_locked_at;

DELETE FROM schema_migrations WHERE version = '0006';

COMMIT;
