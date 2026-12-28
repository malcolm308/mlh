-- =====================================================================
--  0007_promo_saldo_tope_rollback.sql
--  Revierte la migracion 0007 (tope de saldo promocional por distancia).
-- =====================================================================

BEGIN;

ALTER TABLE promociones
    DROP COLUMN IF EXISTS promo_tope_corto,
    DROP COLUMN IF EXISTS promo_tope_medio,
    DROP COLUMN IF EXISTS promo_tope_largo;

DELETE FROM schema_migrations WHERE version = '0007_promo_saldo_tope';

COMMIT;
