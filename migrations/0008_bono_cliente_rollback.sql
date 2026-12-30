-- =====================================================================
--  0008_bono_cliente_rollback.sql
--  Revierte la migracion 0008 (bonificacion al cliente por viajes).
-- =====================================================================

BEGIN;

ALTER TABLE promociones
    DROP COLUMN IF EXISTS bono_cliente_activo,
    DROP COLUMN IF EXISTS bono_cliente_tipo,
    DROP COLUMN IF EXISTS bono_cliente_viajes_requeridos,
    DROP COLUMN IF EXISTS bono_cliente_monto,
    DROP COLUMN IF EXISTS bono_cliente_descuento;

ALTER TABLE trips
    DROP COLUMN IF EXISTS descuento_bono_cliente;

DELETE FROM schema_migrations WHERE version = '0008_bono_cliente';

COMMIT;
