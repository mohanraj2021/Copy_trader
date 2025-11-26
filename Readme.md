# CopyTrader Backend (Hybrid)

## Quick start (Docker)

1. Build & run:

- docker compose up --build -d

2. Apply DB migration:

- docker compose exec db bash -c "psql -U postgres -d copytrader -f /var/lib/postgresql/data/migrations/001_init.sql"


3. Seed demo account:

- docker compose exec -T db psql -U postgres -d copytrader <<'SQL'
INSERT INTO accounts (id, user_id, name, mt5_account_id, api_key, hmac_secret)
VALUES ('11111111-1111-1111-1111-111111111111', NULL, 'demo', 'demo-mt5', 'demo-api-key', 'secret123') ON CONFLICT DO NOTHING;
INSERT INTO signals (leader_id, follower_id, client_order_id, symbol, side, lots, order_type)
VALUES ('11111111-1111-1111-1111-111111111111','11111111-1111-1111-1111-111111111111','test-001','EURUSD','buy',0.1,'market') ON CONFLICT DO NOTHING;


4. Poll test:
- curl "http://localhost:8080/api/v1/signals?account_id=11111111-1111-1111-1111-111111111111"


## How hybrid works
- EA polls `GET /api/v1/signals?account_id=...`
- Backend marks signals `DELIVERED`.
- Worker attempts push to `push_url` per follower for lower-latency delivery (if follower runs a webhook or bridge).
- EA still required for final execution on MT5 accounts, unless you have broker manager + permission to place trades directly.

## Security
- Use HTTPS in production.
- Use per-account `hmac_secret` to sign payloads (header `X-SIGNATURE`).
