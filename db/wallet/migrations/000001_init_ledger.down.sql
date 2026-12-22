BEGIN;

DROP VIEW account_balances;

DROP TABLE entries;

DROP TABLE transactions;

DROP TABLE accounts;

DROP FUNCTION check_transaction_balanced();

DROP FUNCTION forbid_ledger_changes();

DROP TYPE entry_direction;

COMMIT;
