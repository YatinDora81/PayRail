

# PayRail

### A production-grade, multi-gateway payments & promotions platform

**Checkout → Gateway → Webhook → Kafka → Settlement → Ledger → Receipt**
— with exactly-once money movement, self-healing reconciliation, and a full admin back-office.

![Go](https://img.shields.io/badge/Go-1.25-00ADD8?logo=go&logoColor=white)
![Bun](https://img.shields.io/badge/Bun-1.3-000000?logo=bun&logoColor=white)
![TypeScript](https://img.shields.io/badge/TypeScript-5.9-3178C6?logo=typescript&logoColor=white)
![PostgreSQL](https://img.shields.io/badge/PostgreSQL-Prisma%207-4169E1?logo=postgresql&logoColor=white)
![Kafka](https://img.shields.io/badge/Kafka-event%20bus-231F20?logo=apachekafka&logoColor=white)
![Redis](https://img.shields.io/badge/Redis-budget%20gate-DC382D?logo=redis&logoColor=white)
![gRPC](https://img.shields.io/badge/gRPC-gateway-244c5a?logo=grpc&logoColor=white)
![OpenTelemetry](https://img.shields.io/badge/OpenTelemetry-traced-7B5EA7?logo=opentelemetry&logoColor=white)
![Turborepo](https://img.shields.io/badge/Turborepo-monorepo-EF4444?logo=turborepo&logoColor=white)



---



## Table of contents

- [What is PayRail?](#what-is-payrail)
- [Highlights](#highlights)
- [Architecture](#architecture)
  - [System overview](#system-overview)
  - [Services](#services)
  - [The money path, end to end](#the-money-path-end-to-end)
  - [Kafka topics](#kafka-topics)
  - [State machines](#state-machines)
  - [Data model](#data-model)
- [Feature catalogue](#feature-catalogue)
  - [Checkout & pricing engine](#checkout--pricing-engine)
  - [Promotions, coupons & budgets](#promotions-coupons--budgets)
  - [Bank offers & BIN ranges](#bank-offers--bin-ranges)
  - [Multi-gateway abstraction](#multi-gateway-abstraction)
  - [Webhook ingestion](#webhook-ingestion)
  - [Settlement, credits ledger & invoices](#settlement-credits-ledger--invoices)
  - [Refunds & disputes](#refunds--disputes)
  - [Reconciliation & self-healing](#reconciliation--self-healing)
  - [Admin API](#admin-api)
  - [Transactional email](#transactional-email)
  - [Reliability patterns](#reliability-patterns)
  - [Security](#security)
  - [Observability](#observability)
- [API reference](#api-reference)
- [Repository layout](#repository-layout)
- [Tech stack](#tech-stack)
- [Getting started](#getting-started)
- [Configuration](#configuration)
- [Docker](#docker)
- [Project status](#project-status)

---



## What is PayRail?

PayRail is the payments backbone for a **credits-based subscription product**. A user picks a plan, the platform prices it (country-specific pricing, promotions, coupons, bank offers), charges through one of **four payment gateways**, and — once the money has *provably* landed — grants credits to the user's ledger, issues a GST invoice and emails a receipt.

It is built as a set of small, single-purpose services (Go on the hot path, Bun/TypeScript for the back-office) that talk over **gRPC** and **Kafka**, share one **PostgreSQL** schema, and use **Redis** as a fast, atomic budget gate.

The design goal is simple to state and hard to achieve: **money is never lost, never double-counted, and every discrepancy heals itself or lands in front of a human.**

---



## Highlights


|                                     |                                                                                                                                        |
| ----------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| 💳 **4 gateways, one interface**    | Razorpay, Stripe, Cashfree and PayPal behind a single gRPC `GatewayService`.                                                           |
| 🧮 **Deterministic pricing engine** | Stacking modes, priority ordering, a global max-discount clamp and exact integer minor-unit math — rounding always favours the ledger. |
| 🎟️ **Budget-capped promotions**    | Per-currency spend caps enforced atomically in Redis (Lua), reserved at checkout, consumed on payment, released on failure/expiry.     |
| 📬 **Transactional outbox**         | Every domain event is written in the *same* DB transaction as the state change, then relayed to Kafka by a leader-elected relay.       |
| 🔁 **Exactly-once effects**         | Webhook dedup on event id, claim-first idempotency keys, ledger unique constraints and advisory locks — retries are always safe.       |
| 🩺 **Self-healing reconciliation**  | A gateway reconciler polls providers for stuck orders, stuck refunds and orphan captures, then repairs state or auto-refunds.          |
| 🧾 **Gapless GST invoices**         | Sequential numbering per series, assigned under an advisory lock, with CGST/SGST/IGST split.                                           |
| 🛡️ **RBAC back-office**            | Five admin roles, audit log on every write, DLQ inspection and replay.                                                                 |
| 🔭 **Fully observable**             | OpenTelemetry traces across HTTP, gRPC and Kafka; Prometheus metrics; trace-correlated JSON logs.                                      |


---



## Architecture



### System overview

```mermaid
flowchart LR
    subgraph Clients
        U[👤 Customer app]
        A[🛠️ Admin console]
        GW[(🏦 Razorpay · Stripe<br/>Cashfree · PayPal)]
    end

    subgraph Edge["Edge services"]
        CO[checkout-api<br/><sub>Go · HTTP :8080</sub>]
        WI[webhook-ingest<br/><sub>Go · HTTP :8082</sub>]
        AD[admin-api<br/><sub>Bun · Express :4001</sub>]
    end

    GG[gateway-go<br/><sub>Go · gRPC :8081</sub>]

    subgraph Async["Async workers"]
        SW[settlement-worker]
        EW[email-worker]
        RC[reconciler]
        GR[gateway-reconciler]
        SP[sweeper]
    end

    PG[(PostgreSQL<br/>+ outbox)]
    RD[(Redis<br/>budget gate · rate limit)]
    K{{Kafka}}

    U -->|JWT| CO
    A -->|JWT + RBAC| AD
    GW -->|signed webhooks| WI

    CO -->|CreateOrder| GG
    WI -->|VerifyWebhook| GG
    GR -->|Fetch / Refund| GG
    AD -->|Refund| GG
    GG <--> GW

    CO --> PG
    CO --> RD
    WI --> PG
    AD --> PG

    PG -. outbox relay .-> K
    K --> SW
    K --> EW
    K --> RC
    SW --> PG
    RC --> RD
    SP --> PG
    SP --> RD
    GR --> PG
    EW -->|SMTP| M[📧 Mail]
```





### Services


| Service              | Lang     | Kind               | Responsibility                                                                                                                                                           |
| -------------------- | -------- | ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `checkout-api`       | Go       | HTTP               | Public customer API: plans, bank offers, order preview & creation, order history, credits balance. Runs the pricing engine and reserves promotion budget.                |
| `gateway-go`         | Go       | gRPC               | The only service that talks to payment providers. Creates gateway orders, verifies webhook signatures, fetches payments/refunds, captures and refunds.                   |
| `webhook-ingest`     | Go       | HTTP               | Receives provider webhooks, verifies the signature via `gateway-go`, normalises 4 payload shapes into one `PaymentEvent`, dedups and writes it to the outbox. Acks fast. |
| `settlement-worker`  | Go       | Kafka consumer     | Applies payment, refund and dispute events: marks orders `PAID`, writes the credits ledger, consumes budget, assigns invoice numbers. Hosts the outbox relay.            |
| `reconciler`         | Go       | Kafka + periodic   | Keeps Redis budget counters in sync with Postgres (seeds on activation / budget upsert, corrects drift periodically).                                                    |
| `gateway-reconciler` | Go       | Periodic / CronJob | Compares our state with the provider's: heals stuck orders and refunds, catches orphan captures, auto-refunds below a configurable limit.                                |
| `sweeper`            | Go       | Periodic / CronJob | Expires abandoned orders and releases their reservations; purges old webhook bodies and published outbox rows past retention.                                            |
| `admin-api`          | Bun + TS | HTTP               | Back-office API: catalog, promotions, coupons, bank offers, BIN ranges, orders, refunds, disputes, invoices, reconciliation logs, audit, DLQ replay.                     |
| `email-worker`       | Bun + TS | Kafka consumer     | Sends receipt and refund emails over SMTP, idempotently logged in `EmailLog`; permanent failures go to the dead-letter table.                                            |


Every periodic Go worker supports `--once` for running as a Kubernetes **CronJob**, and exposes an ops server with readiness checks.

### The money path, end to end

```mermaid
sequenceDiagram
    autonumber
    actor U as Customer
    participant CO as checkout-api
    participant R as Redis
    participant DB as Postgres
    participant GG as gateway-go
    participant P as Provider
    participant WI as webhook-ingest
    participant K as Kafka
    participant SW as settlement-worker
    participant EW as email-worker

    U->>CO: POST /v1/orders (plan, coupon, card BIN)
    CO->>DB: load plan price, promos, rules, bank offers
    CO->>CO: pricing engine → final amount + credits
    CO->>R: ReserveN (atomic Lua, per-currency budget)
    CO->>DB: tx: Order + reservations + discounts
    CO->>GG: CreateOrder (gRPC)
    GG->>P: create provider order / intent
    P-->>GG: gateway order id + client params
    GG-->>CO: client params
    CO-->>U: order + checkout params

    U->>P: pays (card / UPI / 3DS)
    P->>WI: POST /webhooks/{provider} (signed)
    WI->>GG: VerifyWebhook(raw body, headers)
    WI->>DB: tx: WebhookEvents (dedup on eventId) + OutboxEvent
    WI-->>P: 200 OK (fast ack)

    DB-->>K: outbox relay → payment.events
    K->>SW: PaymentEvent{kind: PAYMENT}
    SW->>SW: verify amount + currency match order exactly
    SW->>DB: tx: Order PAID · Payment · CreditsLedger · consume budget · outbox order.paid
    DB-->>K: order.paid
    K->>EW: send receipt
    K->>SW: assign gapless invoice number
```



If any step is lost — a webhook never arrives, a worker crashes mid-flight, a provider reports a payment we never saw — the **sweeper** and **gateway-reconciler** detect the gap and repair it (see [Reconciliation & self-healing](#reconciliation--self-healing)).

### Kafka topics


| Topic                       | Producer                                       | Consumer(s)                                        | Payload                                                      |
| --------------------------- | ---------------------------------------------- | -------------------------------------------------- | ------------------------------------------------------------ |
| `payment.events`            | webhook-ingest, gateway-reconciler (synthetic) | settlement-worker                                  | Normalised `PaymentEvent` — `PAYMENT`, `REFUND` or `DISPUTE` |
| `order.paid`                | settlement-worker                              | email-worker, settlement-worker (invoice assigner) | `OrderPaid` — order, user, email, credits, amount            |
| `order.refunded`            | settlement-worker                              | email-worker                                       | `OrderRefunded` — refund, credits clawed back, amount        |
| `promotion.budget.upserted` | admin-api                                      | reconciler                                         | Promotion, currency, new cap                                 |
| `promotion.activated`       | admin-api                                      | reconciler                                         | Promotion id                                                 |


All events are produced **via the outbox**, partitioned by a stable key (order / promotion id) so per-entity ordering is preserved. Money amounts travel as strings to avoid float or JS-number precision loss.

### State machines

**Order**

```mermaid
stateDiagram-v2
    [*] --> CREATED
    CREATED --> PENDING_PAYMENT
    PENDING_PAYMENT --> AUTHORIZED
    CREATED --> PAID: capture
    PENDING_PAYMENT --> PAID: capture
    AUTHORIZED --> PAID: capture
    PENDING_PAYMENT --> FAILED
    PENDING_PAYMENT --> EXPIRED: sweeper (TTL)
    CREATED --> CANCELLED
    PAID --> PARTIALLY_REFUNDED
    PAID --> REFUNDED
    PARTIALLY_REFUNDED --> REFUNDED
    PAID --> DISPUTED
    PAID --> [*]
```



A capture is applied **only** from `CREATED`, `PENDING_PAYMENT` or `AUTHORIZED`, and only if the event's amount and currency match the order exactly. Anything else is parked for review rather than silently applied.

**Promotion budget reservation:** `RESERVED → CONSUMED` (payment captured) or `RESERVED → RELEASED` (payment failed / order expired).

**Dispute:** `NEEDS_RESPONSE → UNDER_REVIEW → WON | LOST | ACCEPTED` — `LOST` and `ACCEPTED` claw credits back through the ledger.

**Idempotency record:** `IN_PROGRESS → DONE` (response replayable) or `FAILED` (reclaimable).

### Data model

The schema lives in `[packages/db/prisma/schema.prisma](packages/db/prisma/schema.prisma)` and is shared by every service (Prisma for TypeScript, `pgx` + hand-written SQL for Go).

```mermaid
erDiagram
    User ||--o{ Order : places
    User ||--o{ CreditsLedger : owns
    Plan ||--o{ PlanPrice : "priced per country/city"
    Plan ||--o{ Order : for
    Order ||--o{ Payment : "attempts"
    Order ||--o{ Refund : has
    Order ||--o{ OrderDiscount : "applied promos"
    Order ||--o{ OrderBankOffer : "applied bank offers"
    Order ||--o| Invoice : "issues"
    Payment ||--o{ Dispute : "may raise"
    Promotions ||--o{ PromotionRules : "eligibility"
    Promotions ||--o{ PromotionEffects : "what it gives"
    Promotions ||--o{ PromotionBudget : "cap per currency"
    Promotions ||--o{ PromotionSpend : "reservations"
    Promotions ||--o{ PromotionUsage : "per-user usage"
    Promotions ||--o{ CouponCode : "redeemable via"
    BinRange ||--o{ BankOffer : targets
    BankOffer ||--o{ OrderBankOffer : "applied as"
```




| Domain             | Models                                                                                                                                   |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------- |
| Identity & catalog | `User`, `Plan`, `PlanPrice`, `SupportedCurrency`                                                                                         |
| Promotions         | `Promotions`, `PromotionRules`, `PromotionEffects`, `CouponCode`, `PromotionUsage`, `PromotionBudget`, `PromotionSpend`, `OrderDiscount` |
| Orders & money     | `Order`, `Payment`, `Refund`, `Dispute`, `CreditsLedger`                                                                                 |
| Bank offers        | `BankOffer`, `OrderBankOffer`, `BinRange`                                                                                                |
| Billing            | `Invoice`, `InvoiceCounter`                                                                                                              |
| Infrastructure     | `OutboxEvent`, `WebhookEvents`, `EmailLog`, `PaymentGatewayConfig`, `IdempotencyRecord`, `DeadLetterEvent`, `ReconciliationLog`          |
| Admin              | `AdminUser`, `AdminAuditLog`                                                                                                             |


**Supported currencies:** INR, USD, EUR, GBP, AED, SGD — all amounts stored as `BigInt` minor units.

---



## Feature catalogue



### Checkout & pricing engine

- **Country- and city-specific plan pricing** via `PlanPrice`.
- **Order preview** (`POST /v1/orders/preview`) returns the exact quote without reserving anything.
- **Pure, deterministic pricing core** in `[go/internal/domain/pricing.go](go/internal/domain/pricing.go)`:
  - Effect types: `PERCENT_BPS` (basis points), `FLAT_AMOUNT`, `BONUS_CREDITS`.
  - Stacking modes: `EXCLUSIVE` (default — a promo must opt in to combining) or `STACKABLE`. Mixing an exclusive promo with anything else is rejected.
  - A **global max-discount clamp** (in bps) caps the total discount.
  - When the clamp bites, the cap is distributed by **priority → creation time → id**, so the result is reproducible and every promotion's contribution is recorded.
  - Integer-only math; percentage discounts **floor**, so rounding never costs the ledger.
- **Eligibility rules** (`PromotionRules`) with JSON config so new rule kinds need no migration: `PLAN_IN`, `MIN_AMOUNT_MINOR` (per currency), `FIRST_PURCHASE_ONLY`, `COUNTRY_IN`, `USER_SEGMENT`. Unknown rule types **fail closed**.
- **Order TTL** — unpaid orders expire (default 15 min) and their budget is released.
- **Per-user rate limiting** backed by a Redis Lua script.
- **Cursor-paginated** order history and credits ledger.



### Promotions, coupons & budgets

- Promotions with start/end windows, priority, stacking mode, multiple effects and multiple rules.
- **Coupon codes** attached to a promotion, with their own validity windows and per-user limits.
- **Per-currency budget caps** (`PromotionBudget`). Budget is enforced in Redis with an atomic multi-key Lua script (`ReserveN`) — a promotion whose counter was never seeded is refused rather than given away for free.
- Reservations are tracked in `PromotionSpend` and move `RESERVED → CONSUMED | RELEASED`.
- **Per-user and global redemption limits** serialised with Postgres advisory locks, so two concurrent checkouts can't both take the last redemption.
- The **reconciler** seeds Redis when a promotion is activated or its budget changes, and periodically corrects drift between Redis and Postgres.



### Bank offers & BIN ranges

- Bank offers by type — `INSTANT_DISCOUNT`, `CASHBACK`, `NO_COST_EMI`, `EMI_DISCOUNT` — and funding source — `BANK`, `MERCHANT`, `SHARED`.
- Targeted by bank, card network (Visa, Mastercard, Amex, RuPay, Discover), card type (credit, debit, prepaid) and **BIN range** (`binLow`–`binHigh`).
- Minimum order amount, maximum discount, optional merchant budget cap and gateway-side offer ids.
- Applied offers are snapshotted per order in `OrderBankOffer`.



### Multi-gateway abstraction

- One gRPC contract — `[go/proto/gateway/v1/gateway.proto](go/proto/gateway/v1/gateway.proto)`:

  | RPC                    | Purpose                                                                |
  | ---------------------- | ---------------------------------------------------------------------- |
  | `CreateOrder`          | Create a provider order / payment intent and return client-side params |
  | `VerifyWebhook`        | Verify the signature over the **raw** body                             |
  | `FetchPayment`         | Source-of-truth payment status for reconciliation                      |
  | `FetchRefund`          | Source-of-truth refund status                                          |
  | `CapturePayment`       | Capture an authorised payment                                          |
  | `CreateRefund`         | Idempotent refund creation                                             |
  | `FindOrderByReference` | Look up a provider order by our reference (orphan detection)           |

- Provider adapters: **Razorpay**, **Stripe**, **Cashfree**, **PayPal**. A provider is enabled simply by setting its credentials; the service refuses to start with none configured.
- Constant-time HMAC comparison, optional TLS, gRPC health checks and reflection.



### Webhook ingestion

- Single endpoint `POST /webhooks/{provider}` with a 2 MB body limit and a concurrency cap.
- Signature verified by `gateway-go` **before** anything is parsed or stored.
- **Normalises four different payload shapes** into one `PaymentEvent` (payments, refunds, disputes), including decimal-to-minor-unit conversion for Cashfree and PayPal and using Stripe's *received/captured* amount rather than the authorised one.
- **Deduplication** on the provider event id — with a deterministic fallback id when a provider doesn't send one, so dedup can never be bypassed.
- Raw body hash (`bodySha`) and signature kept for audit; bodies purged after the retention window.
- Unroutable events are acknowledged and skipped instead of being retried forever.



### Settlement, credits ledger & invoices

- Consumes `payment.events` and applies each kind in its own transaction.
- **Strict capture validation:** amount and currency must equal the order's final amount; unknown capture-like event types, unknown orders and stale captures are **parked** for review, not applied.
- One transaction marks the order `PAID`, records the payment, writes the **credits ledger** entry, consumes the promotion budget and enqueues `order.paid`.
- **Append-only credits ledger** — `User.creditsBalance` is a cache of the ledger sum, and `(referenceType, referenceId)` uniqueness makes double-crediting impossible.
- **Gapless GST invoices** — numbers come from `InvoiceCounter` under an advisory lock, unique on `(series, number)`, with CGST/SGST/IGST split and place of supply.



### Refunds & disputes

- Admin-initiated refunds (FINANCE role) are **idempotent** end to end: an `Idempotency-Key` at the API and a provider-side idempotency key at the gateway.
- Refund webhooks move refunds `PENDING → PROCESSING → PROCESSED | FAILED`, claw back credits through the ledger and emit `order.refunded`.
- Full and partial refunds (`PARTIALLY_REFUNDED`).
- Dispute lifecycle tracked from provider webhooks; admins can submit evidence or accept a dispute. Lost or accepted disputes reverse the credits.



### Reconciliation & self-healing


| Sweep                         | What it catches                                                                | What it does                                                                                                         |
| ----------------------------- | ------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------- |
| **Stuck orders**              | Orders still pending long after creation                                       | Asks the provider; if captured, emits a synthetic `payment.captured.reconciled` event; if failed, fails the order    |
| **Orphan orders**             | Orders whose gateway order creation outcome is unknown                         | Looks the order up at the provider by our reference                                                                  |
| **Stuck refunds**             | Refunds that never got a webhook                                               | Fetches status; emits `refund.processed.reconciled` or marks failed                                                  |
| **Orphan captures**           | Money captured at the provider for an order we can't pay (expired, cancelled…) | Hands it back to settlement or **auto-refunds** it below `ORPHAN_AUTOREFUND_MAX_MINOR`; larger amounts go to a human |
| **Budget drift** (reconciler) | Redis counters out of sync with Postgres                                       | Re-seeds / adjusts the counter                                                                                       |
| **Expiry** (sweeper)          | Orders past their TTL                                                          | Marks `EXPIRED` and releases reservations                                                                            |


Every correction is written to `ReconciliationLog` and counted in metrics. Synthetic events reuse the normal settlement path, so there's only one code path that moves money.

### Admin API

- **Express 5 on Bun**, with Helmet, request context (AsyncLocalStorage), structured access logs and optional Node cluster mode.
- **JWT auth + five-tier RBAC:** `READONLY < SUPPORT < FINANCE < ADMIN < OWNER`.
- **Zod** validation of body, query and params on every route; consistent error envelope.
- **Claim-first idempotency middleware** — a key reused with a different body returns `409`; a key still in flight returns `409`; a finished key replays the stored response; failed or expired claims can be retried.
- **Audit log** on every write (`AdminAuditLog`).
- Writes that other services need to know about go through the **outbox** in the same transaction, with the trace id propagated as `traceparent`.
- Includes a **fake gateway** and an end-to-end **smoke test** script.



### Transactional email

- Consumes `order.paid` and `order.refunded`; renders HTML + text receipts and refund confirmations.
- Each send is recorded in `EmailLog` keyed by template and reference, so a redelivered Kafka message never emails twice.
- Transient SMTP errors are retried; permanent `5xx` errors are parked in `DeadLetterEvent`.
- Prometheus metrics on `:9464`.



### Reliability patterns


| Pattern                  | Where                                                                        |
| ------------------------ | ---------------------------------------------------------------------------- |
| **Transactional outbox** | All producers; relay in settlement-worker                                    |
| **Leader election**      | Outbox relay holds a `pg_try_advisory_lock` so exactly one replica publishes |
| **Per-key ordering**     | Outbox batches grouped by partition key before publishing                    |
| **Idempotent consumers** | Webhook dedup, ledger uniqueness, `EmailLog`, state-guarded SQL updates      |
| **Idempotency keys**     | Admin refunds (claim-first) and provider refund calls                        |
| **Advisory locks**       | Per-user promo limits, global redemptions, invoice numbering                 |
| **Atomic budget gate**   | Redis Lua `ReserveN` / `ReleaseN`                                            |
| **Dead-letter queue**    | `DeadLetterEvent`, inspectable and replayable from admin-api                 |
| **Fail closed**          | Unknown rules, unknown capture events, unseeded budgets, amount mismatches   |
| **Graceful shutdown**    | Every service drains on `SIGINT` / `SIGTERM`                                 |
| **Timeouts & limits**    | 15 s request ceiling, body limits, concurrency caps, `ReadHeaderTimeout`     |




### Security

- Webhook signatures verified on the **raw body** with constant-time comparison.
- Customer JWTs (HS256) with **multi-secret rotation** and `iss` / `aud` / `nbf` checks.
- Admin JWTs with role-based access control and a full audit trail.
- No raw secrets in `PaymentGatewayConfig` — non-secret settings only.
- Optional TLS on the internal gRPC link; distroless, non-root container images.



### Observability

- **OpenTelemetry** tracing across HTTP (`otelhttp`), gRPC (`otelgrpc`) and Kafka headers, exported over OTLP.
- **Prometheus** metrics, e.g. `payrail_webhook_duplicates_total`, `payrail_dlq_parked_total`, outbox lag gauges, reconciliation correction counters.
- **Structured logs** — `slog` JSON in Go, `pino` in TypeScript — with the trace id injected automatically.
- `/healthz` and `/readyz` (checks Postgres and Redis) on every HTTP service.

---



## API reference



### Customer API — `checkout-api`

All `/v1/*` routes require a user JWT and are rate limited.


| Method | Path                  | Description                                    |
| ------ | --------------------- | ---------------------------------------------- |
| `GET`  | `/v1/plans`           | Plans with prices for the user's country       |
| `GET`  | `/v1/bank-offers`     | Active bank offers                             |
| `POST` | `/v1/orders/preview`  | Price an order without reserving anything      |
| `POST` | `/v1/orders`          | Create an order and a gateway checkout session |
| `GET`  | `/v1/orders`          | List the user's orders (cursor paginated)      |
| `GET`  | `/v1/orders/{id}`     | Get one order                                  |
| `GET`  | `/v1/me/credits`      | Credits balance and ledger                     |
| `GET`  | `/healthz`, `/readyz` | Liveness / readiness                           |




### Webhooks — `webhook-ingest`


| Method | Path                   | Description                                  |
| ------ | ---------------------- | -------------------------------------------- |
| `POST` | `/webhooks/{provider}` | `razorpay`, `stripe`, `cashfree` or `paypal` |




### Admin API — `admin-api` (`/v1/admin`)


| Resource           | Endpoints                                                                                                                                                              | Min role          |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------- |
| **Plans**          | `GET /plans` · `POST /plans` · `GET/PATCH/DELETE /plans/:id`                                                                                                           | READONLY / ADMIN  |
| **Promotions**     | `GET/POST /promotions` · `GET/PATCH/DELETE /promotions/:id` · `POST /promotions/:id/activate` · `GET/PUT /promotions/:id/budgets` · `GET/POST /promotions/:id/coupons` | READONLY / ADMIN  |
| **Coupons**        | `GET/POST /coupons` · `GET/PATCH/DELETE /coupons/:id`                                                                                                                  | READONLY / ADMIN  |
| **Bank offers**    | `GET/POST /bank-offers` · `GET/PATCH/DELETE /bank-offers/:id`                                                                                                          | READONLY / ADMIN  |
| **BIN ranges**     | `GET/POST /bin-ranges` · `GET /bin-ranges/:id`                                                                                                                         | READONLY / ADMIN  |
| **Orders**         | `GET /orders` · `GET /orders/:id` · `GET /orders/:id/ledger` · `GET /orders/:id/invoice`                                                                               | SUPPORT / FINANCE |
| **Refunds**        | `POST /refunds` *(Idempotency-Key)* · `GET /refunds/:id`                                                                                                               | FINANCE           |
| **Disputes**       | `GET /disputes` · `GET /disputes/:id` · `PATCH /disputes/:id/evidence` · `PATCH /disputes/:id/accept`                                                                  | FINANCE           |
| **Invoices**       | `GET /invoices` · `GET /invoices/:id` · `GET /invoices/:id/pdf`                                                                                                        | FINANCE           |
| **Reconciliation** | `GET /reconciliation` · `GET /reconciliation/:id`                                                                                                                      | FINANCE           |
| **Audit**          | `GET /audit` · `GET /audit/:id`                                                                                                                                        | ADMIN             |
| **DLQ**            | `GET /dlq` · `GET /dlq/:id` · `POST /dlq/:id/replay`                                                                                                                   | ADMIN             |


---



## Repository layout

```text
PayRail/
├── apps/
│   ├── admin-api/            # Bun + Express back-office API
│   │   └── src/
│   │       ├── modules/      # plans, promotions, coupons, bank-offers, bin-ranges,
│   │       │                 # orders, refunds, disputes, invoices, reconciliation, audit, dlq
│   │       │                 # (each: routes · controller · service · repository · schema)
│   │       ├── middleware/   # auth, rbac, idempotency, validate, requestContext, errors
│   │       ├── lib/          # outbox, audit, pagination, cache, logger, prisma
│   │       ├── clients/      # gateway, kafka producer, redis
│   │       └── scripts/      # fake-gateway, smoke test
│   ├── email-worker/         # Bun Kafka consumer → SMTP
│   ├── web/                  # Next.js customer app (scaffold)
│   └── docs/                 # Next.js docs site (scaffold)
├── go/
│   ├── cmd/                  # one main.go per binary
│   │   ├── checkout-api/
│   │   ├── gateway-go/
│   │   ├── webhook-ingest/
│   │   ├── settlement-worker/
│   │   ├── reconciler/
│   │   ├── gateway-reconciler/
│   │   └── sweeper/
│   ├── internal/
│   │   ├── domain/           # pure pricing engine
│   │   ├── checkout/         # HTTP handlers + service
│   │   ├── gateway/          # provider adapters + gRPC server
│   │   ├── gatewayclient/    # gRPC client
│   │   ├── gatewaypb/        # generated protobuf code
│   │   ├── webhookingest/    # verify · normalise · dedup
│   │   ├── settlement/       # payment / refund / dispute application
│   │   ├── gatewayrecon/     # provider reconciliation sweeps
│   │   ├── reconciler/       # Redis ↔ Postgres budget sync
│   │   ├── sweeper/          # expiry + retention purge
│   │   ├── outbox/           # leader-elected relay
│   │   ├── budget/           # Redis Lua budget gate + rate limiter
│   │   ├── store/            # pgx data access
│   │   ├── events/           # topics + event contracts
│   │   ├── kafka/ middleware/ httpx/ telemetry/ ops/ config/
│   ├── proto/gateway/v1/     # gateway.proto
│   └── Makefile              # proto · build · vet · tidy
├── packages/
│   ├── db/                   # Prisma schema, migrations, seed, shared client
│   ├── ui/                   # shared React components
│   ├── eslint-config/
│   └── typescript-config/
├── docker/                   # go.Dockerfile · typescript.Dockerfile
└── turbo.json
```

---



## Tech stack


| Layer                 | Technology                                                                          |
| --------------------- | ----------------------------------------------------------------------------------- |
| Hot-path services     | Go 1.25, `net/http`, `pgx/v5`, `segmentio/kafka-go`, `go-redis/v9`, gRPC + Protobuf |
| Back-office & workers | Bun, TypeScript, Express 5, Zod 4, KafkaJS, ioredis, Nodemailer, Pino               |
| Database              | PostgreSQL, Prisma 7 (`@prisma/adapter-pg`)                                         |
| Messaging             | Apache Kafka                                                                        |
| Cache / gate          | Redis (Lua scripts)                                                                 |
| Observability         | OpenTelemetry (OTLP), Prometheus, `slog` / Pino                                     |
| Monorepo              | Turborepo + Bun workspaces                                                          |
| Containers            | Multi-stage Docker builds, distroless runtime                                       |


---



## Getting started



### Prerequisites

- [Bun](https://bun.sh) ≥ 1.3
- [Go](https://go.dev) ≥ 1.25
- PostgreSQL, Redis and Kafka running locally (or hosted — e.g. Neon for Postgres)
- `protoc` with `protoc-gen-go` and `protoc-gen-go-grpc` (only if you change the `.proto`)
- Credentials for at least one payment gateway sandbox



### 1. Install dependencies

```sh
bun install
cd go && go mod download && cd ..
```



### 2. Set up the database

```sh
cd packages/db
echo 'DATABASE_URL="postgresql://payrail:payrail@localhost:5432/payrail"' > .env

bun run migrate     # apply migrations
bun run generate    # generate the Prisma client
bun run seed        # load sample plans, promotions, users…
cd ../..
```



### 3. Configure services

Every service ships an example env file. Copy and fill them in:

```sh
cd go
for f in .env.*.example; do cp "$f" "${f%.example}"; done
cd ..
cp apps/admin-api/.env.admin-api.example     apps/admin-api/.env
cp apps/email-worker/.env.email-worker.example apps/email-worker/.env
```



### 4. Run the Go services

Go services read plain environment variables, so load the matching file before each one:

```sh
cd go
run() { (set -a; source ".env.$1"; set +a; go run "./cmd/$2"); }

run gateway             gateway-go          # gRPC :8081  — start first
run checkout            checkout-api        # HTTP :8080
run webhook             webhook-ingest      # HTTP :8082
run settlement          settlement-worker
run reconciler          reconciler
run gateway-reconciler  gateway-reconciler
run sweeper             sweeper
```

Periodic workers accept `--once` to run a single pass and exit.

### 5. Run the TypeScript services

```sh
bun run dev                               # everything via Turborepo
# or individually
cd apps/admin-api    && bun run dev       # :4001
cd apps/email-worker && bun run dev
```



### Useful commands


| Command                             | What it does                      |
| ----------------------------------- | --------------------------------- |
| `bun run build`                     | Build all workspaces              |
| `bun run lint`                      | Lint all workspaces               |
| `bun run check-types`               | Type-check all workspaces         |
| `make -C go build`                  | Compile every Go binary           |
| `make -C go vet`                    | `go vet` everything               |
| `make -C go proto`                  | Regenerate gRPC stubs             |
| `bun run --cwd packages/db migrate` | Create / apply a Prisma migration |


---



## Configuration


| Variable                                                        | Used by                               | Description                                                      |
| --------------------------------------------------------------- | ------------------------------------- | ---------------------------------------------------------------- |
| `DATABASE_URL`                                                  | all                                   | Postgres connection string                                       |
| `REDIS_URL`                                                     | checkout, reconciler, sweeper, admin  | Redis connection                                                 |
| `KAFKA_BROKERS`                                                 | settlement, reconciler, admin, email  | Comma-separated brokers                                          |
| `GROUP_ID` / `KAFKA_GROUP_ID`                                   | consumers                             | Kafka consumer group                                             |
| `PORT`                                                          | HTTP / gRPC services                  | Listen address                                                   |
| `GATEWAY_TARGET`, `GATEWAY_TLS`                                 | checkout, webhook, gateway-reconciler | Address of `gateway-go`                                          |
| `ORDER_TTL`                                                     | checkout                              | Time before an unpaid order expires (default `15m`)              |
| `USER_JWT_SECRETS`, `USER_JWT_ISS`, `USER_JWT_AUD`              | checkout                              | Customer JWT verification (comma-separated secrets for rotation) |
| `ADMIN_JWT_SECRET`                                              | admin-api                             | Admin JWT signing secret                                         |
| `RAZORPAY_*`, `STRIPE_*`, `CASHFREE_*`, `PAYPAL_*`              | gateway-go                            | Provider credentials and webhook secrets                         |
| `GATEWAY_TLS_CERT`, `GATEWAY_TLS_KEY`                           | gateway-go                            | Optional TLS for gRPC                                            |
| `STUCK_ORDER_GRACE`, `ORPHAN_ORDER_GRACE`, `STUCK_REFUND_GRACE` | gateway-reconciler                    | How long before something counts as stuck                        |
| `ORPHAN_AUTOREFUND_MAX_MINOR`                                   | gateway-reconciler                    | Auto-refund ceiling for orphan captures                          |
| `SWEEP_INTERVAL`, `SWEEP_BATCH`                                 | sweeper, gateway-reconciler           | Pass interval and batch size                                     |
| `WEBHOOK_RETENTION`, `OUTBOX_RETENTION`                         | sweeper                               | Retention before purge                                           |
| `RECONCILE_INTERVAL`                                            | reconciler                            | Budget drift check interval                                      |
| `SMTP_*`, `MAIL_FROM`                                           | email-worker                          | Outgoing mail                                                    |
| `CLUSTER_ENABLED`, `CLUSTER_WORKERS`                            | admin-api                             | Node cluster mode                                                |


See each `.env.*.example` for the full list and defaults.

---



## Docker

One parameterised Dockerfile per language:

```sh
# Any Go service — multi-stage, static binary on distroless, runs as non-root
docker build -f docker/go.Dockerfile --build-arg SERVICE=checkout-api --build-arg VERSION=1.0.0 -t payrail/checkout-api .

# TypeScript services
docker build -f docker/typescript.Dockerfile --build-arg SERVICE=admin-api -t payrail/admin-api .
```

---



## Project status


| Area                                     | Status                                                                    |
| ---------------------------------------- | ------------------------------------------------------------------------- |
| checkout-api, gateway-go, webhook-ingest | ✅ Implemented                                                             |
| settlement-worker, outbox relay          | ✅ Implemented — explicit state-transition table (`transition.go`) planned |
| reconciler, gateway-reconciler, sweeper  | ✅ Implemented                                                             |
| email-worker                             | ✅ Implemented                                                             |
| admin-api modules                        | ✅ Implemented — router wiring in `app.ts` / `routes.ts` in progress       |
| Prisma schema, migrations, seed          | ✅ Implemented                                                             |
| TypeScript Dockerfile                    | 🚧 In progress                                                            |
| `web` customer app, `docs` site          | 🚧 Scaffold                                                               |
| Automated test suite & CI                | 🗺️ Planned                                                               |


---



**PayRail** — because every rupee, dollar and dirham should arrive exactly once.

