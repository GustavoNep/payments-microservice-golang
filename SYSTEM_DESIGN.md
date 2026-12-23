# Wallet service system design

The wallet package records money movements in a PostgreSQL double-entry ledger. The [HTTP server](cmd/wallet/main.go) exposes health checks on port 8081. It opens a database pool at startup, but does not yet construct the wallet repository or expose a transfer endpoint.

## Service lifecycle

### PostgreSQL connection pool

The service reads `WALLET_DATABASE_URL` and defaults to the local wallet database in [Docker Compose](docker-compose.yml). It uses PostgreSQL 17. Redis and NATS are available locally but have no role in the current wallet flow.

[NewPool](internal/platform/postgres/postgres.go) creates a shared `pgxpool.Pool` and gives the initial ping five seconds. If the ping fails, it closes the pool and startup fails.

| Setting | Current value | Purpose |
| --- | --- | --- |
| Minimum and maximum connections | 2–10 per instance | Keep connections warm and cap each replica's use of PostgreSQL. |
| Connection lifetime | 1 hour plus up to 5 minutes of jitter | Stagger connection replacement. |
| Idle timeout and maintenance interval | 15 minutes and 30 seconds | Periodically retire idle connections. |
| Connect timeout | 5 seconds | Bound each connection attempt. |

### Health checks

| Route | Check | Response |
| --- | --- | --- |
| `GET /healthz` | Can the HTTP server respond? | 200 with `{"status":"ok"}` |
| `GET /readyz` | Does a pool ping succeed within two seconds? | 200 with `{"status":"ready"}` or 503 with `{"status":"unavailable"}` |

If PostgreSQL becomes unreachable after startup, the server can remain live while reporting that it is unavailable for database work.

### Graceful shutdown

The server allows five seconds to read request headers. On SIGINT or SIGTERM, the main goroutine calls `srv.Shutdown` to stop accepting connections and gives active requests up to ten seconds to finish. It logs any shutdown error and then calls `pool.Close()`. Closing the pool last keeps database access available while requests finish. The ten-second deadline applies only to HTTP shutdown.

## Wallet persistence

### SQL generation with sqlc

[sqlc.yaml](sqlc.yaml) tells sqlc to check the [SQL queries](db/wallet/queries) against the schema defined by the [migrations](db/wallet/migrations). After editing the SQL, run `sqlc generate` from the repository root to regenerate the typed Go models and query methods in [walletdb](internal/wallet/walletdb).

### Wallet repository

[wallet.Store](internal/wallet/store.go) wraps the generated queries. Callers use `CreateAccount`, `Account`, `Balance`, `Entries` and `PostTransaction` through the wallet package. For example, when a lookup returns `pgx.ErrNoRows`, the repository returns `wallet.ErrAccountNotFound` so callers can handle a missing account without importing the database driver.

### Atomic posting with inTx

[PostTransaction](internal/wallet/ledger.go) uses the private `inTx` helper to record a journal row and all its entries in one PostgreSQL transaction.

```mermaid
sequenceDiagram
    participant S as wallet.Store
    participant Q as walletdb.Queries
    participant P as PostgreSQL
    S->>P: BEGIN via pgxpool
    S->>Q: WithTx(tx)
    S->>Q: CreateTransaction
    Q->>P: Insert journal row
    loop Each posting
        S->>Q: CreateEntry
        Q->>P: Insert entry
    end
    S->>P: COMMIT
    alt Deferred checks pass
        P-->>S: All rows committed
    else Unbalanced journal
        P-->>S: Transaction rejected (23514)
    end
```

The helper defers rollback immediately after opening the transaction. An insert error or panic triggers cleanup before commit. A successful commit makes the deferred rollback a no-op. Even when every insert succeeds, the caller must check the commit result because PostgreSQL validates the complete journal at that point.

## Double-entry ledger

### Money and balances

Store amounts as positive integers in the currency's minor unit, using Go `int64` and PostgreSQL `BIGINT`. For BRL, R$10.50 is 1,050 centavos, stored as `1050`. Keep the currency with the amount. The entry direction carries the accounting meaning.

The [ledger migration](db/wallet/migrations/000001_init_ledger.up.sql) defines the `account_balances` view, which derives balances from entry history. An account starts at zero. Add entries that match its normal balance direction and subtract the others.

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

`PK` means primary key. The foreign keys (`FK`) link `entries.transaction_id` to `transactions.id` and `entries.account_id` to `accounts.id`. The `entry_direction` enum accepts `debit` and `credit`.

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

### Database guarantees

| Rule | Enforcement |
| --- | --- |
| Each entry has a positive amount and a valid direction. | Require non-null values, check `amount > 0` and use the direction enum. |
| Currency codes contain three uppercase letters. | Require a non-null code matching `^[A-Z]{3}$`. This checks the format only. |
| Each entry uses its account's currency. | Reference a unique `accounts(id, currency)` pair from `entries(account_id, currency)`. |
| Each transaction has at least two entries and equal debit and credit totals per currency. | Validate the complete transaction at commit, including transactions with no entries. A check on one entry cannot verify the totals. |
| Posted history is append-only. | Restrict updates and deletes on posted transactions and entries. Correct mistakes with reversing transactions. |

## Integration tests

[store_test.go](internal/wallet/store_test.go) exercises the repository against real PostgreSQL. Set `WALLET_TEST_DATABASE_URL` to a dedicated database with the wallet migration applied, then run `go test -v -count=1 ./internal/wallet`. Without the variable, all three tests skip.

| Test | Expected behavior |
| --- | --- |
| `TestPostTransaction` | A USD 50 deposit gives the debit-normal bank account and Alice's credit-normal wallet a balance of 5,000 cents each. Alice's entry references the posted transaction. |
| `TestPostTransactionRejectsUnbalanced` | A USD 20 debit paired with a USD 15 credit fails at commit with SQLSTATE `23514`. Both balances remain zero. |
| `TestAccountNotFound` | Looking up an unknown UUID returns `wallet.ErrAccountNotFound`. |

Tests run in parallel and use fresh account IDs. Each test closes its own pool during cleanup. Committed rows remain in the test database.

## Open design questions

- **Concurrent spending.** How should the service prevent two simultaneous transfers from spending the same funds? Balanced entries alone do not prevent overdrafts.
- **Retries.** How should repeated requests identify the same transfer so that it posts only once?
- **Reversals.** How should a reversal reference the original transaction and prevent duplicate refunds?

## Next steps

1. Extend integration coverage to currency mismatches, empty journals, append-only enforcement and reversals.
2. Define the transfer API and settle the concurrency and retry rules before enabling writes.
3. Construct the repository with `wallet.NewStore(pool)` at startup and connect it to the transfer logic and HTTP handlers.
