CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE IF NOT EXISTS users (
  id integer PRIMARY KEY,
  email TEXT NOT NULL UNIQUE,
  name TEXT,
  created_at TIMESTAMPTZ DEFAULT now()
);

CREATE TABLE IF NOT EXISTS accounts (
  id integer PRIMARY KEY,
  user_id integer REFERENCES users(id) ON DELETE CASCADE,
  name TEXT,
  mt5_account_id TEXT NOT NULL,
  api_key TEXT UNIQUE NOT NULL,
  hmac_secret TEXT,
  push_url TEXT NULL, -- optional endpoint for hybrid push delivery
  created_at TIMESTAMPTZ DEFAULT now()
);

CREATE TABLE IF NOT EXISTS leader_followers (
  id integer PRIMARY KEY,
  leader_account_id integer REFERENCES accounts(id) ON DELETE CASCADE,
  follower_account_id integer REFERENCES accounts(id) ON DELETE CASCADE,
  multiplier NUMERIC DEFAULT 1.0,
  active boolean DEFAULT true,
  created_at timestamptz DEFAULT now()
);

CREATE TABLE IF NOT EXISTS signals (
  id integer PRIMARY KEY,
  leader_id integer REFERENCES accounts(id),
  follower_id integer REFERENCES accounts(id),
  client_order_id TEXT NOT NULL,
  symbol TEXT NOT NULL,
  side TEXT NOT NULL,
  lots NUMERIC NOT NULL,
  order_type TEXT NOT NULL,
  price NUMERIC NULL,
  stop_loss NUMERIC NULL,
  take_profit NUMERIC NULL,
  state TEXT NOT NULL DEFAULT 'PENDING', -- PENDING, DELIVERED, PUSHED, ACKED, FAILED
  attempts INT DEFAULT 0,
  last_error TEXT NULL,
  created_at TIMESTAMPTZ DEFAULT now(),
  delivered_at TIMESTAMPTZ NULL,
  pushed_at TIMESTAMPTZ NULL,
  acked_at TIMESTAMPTZ NULL,
  UNIQUE(follower_id, client_order_id)
);

CREATE TABLE IF NOT EXISTS signal_events (
  id integer PRIMARY KEY,
  signal_id integer REFERENCES signals(id) ON DELETE CASCADE,
  event_type TEXT NOT NULL,
  details JSONB NULL,
  created_at TIMESTAMPTZ DEFAULT now()
);
