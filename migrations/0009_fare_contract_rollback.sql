BEGIN;

ALTER TABLE trips DROP COLUMN IF EXISTS fare_contract;
DELETE FROM schema_migrations WHERE version = '0009_fare_contract';

COMMIT;
