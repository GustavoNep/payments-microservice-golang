# Wallet service system design

The wallet service will record transfers in a PostgreSQL double-entry ledger. Each transfer must explain where the money came from and where it went. The ledger must preserve enough history to reconstruct each account's balance.

## Current implementation

The [Go service](cmd/wallet/main.go) listens on port 8081. Its only route, `GET /healthz`, returns HTTP 200 and `{"status": "ok"}`. This checks whether the HTTP server responds. It does not check dependencies.

The server allows five seconds to read request headers. It runs in a goroutine while the main goroutine waits for SIGINT or SIGTERM. On either signal, the service stops accepting new connections and allows up to ten seconds for active requests to finish.

[Docker Compose](docker-compose.yml) provides PostgreSQL 17, Redis 8 and NATS 2.11 locally. The Go service does not connect to them yet. The ledger, database constraints and transfer API described below are planned. The roles of Redis and NATS remain open.

## Proposed ledger

### Money and balances

Store amounts as positive integers in the currency's minor unit, using Go `int64` and PostgreSQL `BIGINT`. For BRL, R$10.50 is 1,050 centavos, stored as `1050`. Keep the currency with the amount. The entry direction carries the accounting meaning.

The source of truth is the history of entries. An account starts at zero. Add entries that match its normal balance direction and subtract the others.

| Account normal balance | Balance formula |
| --- | --- |
| Credit | Total credits − total debits |
| Debit | Total debits − total credits |

Customer wallets in this design are credit-normal. A credit increases the wallet balance and a debit decreases it. If balance reads become expensive, a stored balance can be introduced later and checked against the entries.

### Data model

Each entry belongs to one account and one transaction. An account can have many entries. A posted transaction must have at least two entries.

```mermaid
erDiagram
    accounts ||--o{ entries : receives
    transactions ||--|{ entries : groups
```

| Table | Fields | Purpose |
| --- | --- | --- |
| `accounts` | `id UUID PK`, `owner_id UUID`, `name TEXT`, `currency TEXT`, `normal_balance entry_direction`, `created_at TIMESTAMPTZ` | Identifies the account, its owner, currency and normal balance direction. |
| `transactions` | `id UUID PK`, `description TEXT`, `created_at TIMESTAMPTZ` | Records the business event shared by all its entries. |
| `entries` | `id BIGINT PK`, `transaction_id UUID FK`, `account_id UUID FK`, `direction entry_direction`, `amount BIGINT`, `currency TEXT`, `created_at TIMESTAMPTZ` | Records one side of the event for one account. |

`PK` means primary key. The foreign keys (`FK`) link `entries.transaction_id` to `transactions.id` and `entries.account_id` to `accounts.id`. The proposed `entry_direction` enum accepts `debit` and `credit`.

### Example transfer

Gustavo sends João R$50.00. Both wallets use BRL and have a credit normal balance. The example uses short labels in place of UUIDs.

Create one row in `transactions` for T1 and two rows in `entries`.

| Transaction | Account | Direction | Amount in centavos | Balance before | Balance after |
| --- | --- | --- | ---: | ---: | ---: |
| T1 | A1 · Gustavo | debit | 5000 | R$100.00 | R$50.00 |
| T1 | A2 · João | credit | 5000 | R$20.00 | R$70.00 |

The two wallets still hold R$120.00 in total. The before and after balances are calculated from the history. Neither account row changes.

The ledger transaction T1 identifies the transfer. A PostgreSQL transaction makes the three inserts atomic. Commit them together or roll them all back if any step fails.

To reverse T1, post a new transaction that credits Gustavo and debits João by 5000 centavos each. Keep the original entries intact.

### Database guarantees to implement

| Rule | Proposed enforcement |
| --- | --- |
| Each entry has a positive amount and a valid direction. | Require non-null values, check `amount > 0` and use the direction enum. |
| Currency codes contain three uppercase letters. | Require a non-null code matching `^[A-Z]{3}$`. This checks the format only. |
| Each entry uses its account's currency. | Reference a unique `accounts(id, currency)` pair from `entries(account_id, currency)`. |
| Each transaction has at least two entries and equal debit and credit totals per currency. | Validate the complete transaction at commit, including transactions with no entries. A check on one entry cannot verify the totals. |
| Posted history is append-only. | Restrict updates and deletes on posted transactions and entries. Correct mistakes with reversing transactions. |

## Open design questions

- **Concurrent spending.** How should the service prevent two simultaneous transfers from spending the same funds? Balanced entries alone do not prevent overdrafts.
- **Retries.** How should repeated requests identify the same transfer so that it posts only once?
- **Reversals.** How should a reversal reference the original transaction and prevent duplicate refunds?

## Next steps

1. Add PostgreSQL migrations for the three tables and their constraints.
2. Test a successful transfer, an unbalanced transfer, a currency mismatch, a rollback and a reversal.
3. Define the transfer API and settle the concurrency and retry rules before enabling writes.
