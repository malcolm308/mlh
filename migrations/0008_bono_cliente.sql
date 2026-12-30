-- =====================================================================
--  0008_bono_cliente.sql
--  RapiTaxi -- Bonificacion al cliente por cantidad de viajes
-- =====================================================================
--  Que hace
--  --------
--  * Anade a `promociones` la configuracion de la bonificacion al cliente:
--      - bono_cliente_activo             (interruptor)
--      - bono_cliente_tipo               ('billetera' | 'descuento')
--      - bono_cliente_viajes_requeridos  (cada cuantos viajes se otorga)
--      - bono_cliente_monto              (CUP al Fondo si es billetera)
--      - bono_cliente_descuento          (fraccion 0..1 si es descuento)
--  * Anade a `trips` el importe del descuento por bonificacion aplicado
--    en el viaje (`descuento_bono_cliente`) para recibos y conciliacion.
--
--  Garantias
--  ---------
--  * 100 % ADITIVA e IDEMPOTENTE: solo anade columnas con DEFAULT.
--  * La bonificacion queda apagada por defecto.
--
--  Reversion: 0008_bono_cliente_rollback.sql
-- =====================================================================

BEGIN;

ALTER TABLE promociones
    ADD COLUMN IF NOT EXISTS bono_cliente_activo BOOLEAN NOT NULL DEFAULT FALSE,
    ADD COLUMN IF NOT EXISTS bono_cliente_tipo VARCHAR(20) NOT NULL DEFAULT 'billetera',
    ADD COLUMN IF NOT EXISTS bono_cliente_viajes_requeridos INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS bono_cliente_monto NUMERIC(12,2) NOT NULL DEFAULT 0.00,
    ADD COLUMN IF NOT EXISTS bono_cliente_descuento NUMERIC(5,4) NOT NULL DEFAULT 0.0000;

ALTER TABLE trips
    ADD COLUMN IF NOT EXISTS descuento_bono_cliente NUMERIC(12,2) NOT NULL DEFAULT 0.00;

CREATE TABLE IF NOT EXISTS schema_migrations (
    version     TEXT PRIMARY KEY,
    applied_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    notas       TEXT
);

INSERT INTO schema_migrations (version, notas)
VALUES ('0008_bono_cliente',
        'Bonificacion al cliente cada N viajes: billetera (Fondo) o descuento 24 h')
ON CONFLICT (version) DO NOTHING;

COMMIT;
