-- =====================================================================
-- HPCL Trust360 · PostgreSQL schema (concept)
-- Target: PostgreSQL 15+. Run:  psql -d trust360 -f schema.sql
-- Covers the entities the dashboards read from: users, vehicles,
-- drivers, fuel transactions, digital receipts, loyalty, complaints,
-- outlets, trust scores, AI predictions and ESG metrics.
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;   -- gen_random_uuid(), digest()

-- ---------- reference ----------
CREATE TYPE user_role        AS ENUM ('customer','fleet_admin','outlet_manager','regional_manager','hq_executive','system');
CREATE TYPE fuel_type        AS ENUM ('petrol','premium_petrol','diesel','premium_diesel','cng','ev_kwh');
CREATE TYPE payment_mode     AS ENUM ('upi','card','wallet','fleet_card','cash');
CREATE TYPE complaint_status AS ENUM ('raised','acknowledged','investigating','resolved','rejected');
CREATE TYPE alert_severity   AS ENUM ('info','opportunity','watch','critical');

CREATE TABLE regions (
  code        text PRIMARY KEY,                 -- NORTH, WEST, CENTRAL, EAST, SOUTH
  name        text NOT NULL
);

CREATE TABLE states (
  code        char(2) PRIMARY KEY,              -- UK, UP, MH ...
  name        text NOT NULL,
  region_code text NOT NULL REFERENCES regions(code)
);

-- ---------- people ----------
CREATE TABLE users (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  role          user_role NOT NULL,
  full_name     text NOT NULL,
  phone_e164    text UNIQUE,
  email         text UNIQUE,
  region_code   text REFERENCES regions(code),  -- regional managers
  outlet_id     uuid,                           -- outlet managers (FK added below)
  fleet_id      uuid,                           -- fleet admins (FK added below)
  loyalty_tier  text DEFAULT 'silver',
  preferences   jsonb NOT NULL DEFAULT '{}',
  created_at    timestamptz NOT NULL DEFAULT now()
);

-- ---------- outlets ----------
CREATE TABLE outlets (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code          text UNIQUE NOT NULL,           -- OUT-1001
  name          text NOT NULL,
  state_code    char(2) NOT NULL REFERENCES states(code),
  city          text NOT NULL,
  latitude      numeric(9,6) NOT NULL,
  longitude     numeric(9,6) NOT NULL,
  dealer_type   text,                           -- DODO, COCO ...
  amenities     text[] NOT NULL DEFAULT '{}',
  is_active     boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE users ADD CONSTRAINT users_outlet_fk FOREIGN KEY (outlet_id) REFERENCES outlets(id);

CREATE TABLE nozzles (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  outlet_id          uuid NOT NULL REFERENCES outlets(id),
  label              text NOT NULL,             -- N1..N12
  fuel               fuel_type NOT NULL,
  last_calibrated_on date,
  UNIQUE (outlet_id, label)
);

-- 5-litre test-measure checks. Legal limit is ±25 mL; the app warns at ±15 mL.
CREATE TABLE nozzle_tests (
  id            bigserial PRIMARY KEY,
  nozzle_id     uuid NOT NULL REFERENCES nozzles(id),
  tested_at     timestamptz NOT NULL DEFAULT now(),
  variance_ml   numeric(5,1) NOT NULL,
  tested_by     uuid REFERENCES users(id),
  CHECK (variance_ml BETWEEN -200 AND 200)
);

CREATE TABLE fuel_prices (
  state_code    char(2) NOT NULL REFERENCES states(code),
  fuel          fuel_type NOT NULL,
  effective_at  timestamptz NOT NULL,
  rate_per_unit numeric(8,2) NOT NULL CHECK (rate_per_unit > 0),
  PRIMARY KEY (state_code, fuel, effective_at)
);

-- ---------- fleets ----------
CREATE TABLE fleets (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code          text UNIQUE NOT NULL,           -- FLT-2207
  name          text NOT NULL,
  gstin         text,
  hq_city       text,
  credit_limit  numeric(14,2) NOT NULL DEFAULT 0,
  created_at    timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE users ADD CONSTRAINT users_fleet_fk FOREIGN KEY (fleet_id) REFERENCES fleets(id);

CREATE TABLE drivers (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  fleet_id      uuid NOT NULL REFERENCES fleets(id),
  full_name     text NOT NULL,
  phone_e164    text NOT NULL,
  pin_hash      text NOT NULL,                  -- crypt(pin, gen_salt('bf')); never store raw PINs
  is_active     boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (fleet_id, phone_e164)
);

CREATE TABLE vehicles (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  fleet_id           uuid NOT NULL REFERENCES fleets(id),
  registration_no    text UNIQUE NOT NULL,
  vehicle_type       text NOT NULL,
  fuel               fuel_type NOT NULL,
  tank_capacity      numeric(7,1) NOT NULL CHECK (tank_capacity > 0),
  target_km_per_unit numeric(5,2),
  qr_tag             text UNIQUE NOT NULL,      -- HPF-XXXXX; QR carries only this ID
  per_fill_limit     numeric(12,2),
  assigned_driver_id uuid REFERENCES drivers(id),
  route_corridor     text,
  status             text NOT NULL DEFAULT 'active',
  created_at         timestamptz NOT NULL DEFAULT now()
);

-- ---------- the ledger ----------
CREATE TABLE fuel_transactions (
  id               uuid NOT NULL DEFAULT gen_random_uuid(),
  ref              text NOT NULL,               -- T360-RC-xxxxxx / FT-xxxxxx
  occurred_at      timestamptz NOT NULL,
  outlet_id        uuid NOT NULL REFERENCES outlets(id),
  nozzle_id        uuid REFERENCES nozzles(id),
  customer_id      uuid REFERENCES users(id),
  vehicle_id       uuid REFERENCES vehicles(id),
  driver_id        uuid REFERENCES drivers(id),
  fuel             fuel_type NOT NULL,
  quantity         numeric(9,2) NOT NULL CHECK (quantity > 0),
  rate_per_unit    numeric(8,2) NOT NULL CHECK (rate_per_unit > 0),
  amount           numeric(12,2) NOT NULL,
  payment_mode     payment_mode NOT NULL,
  odometer_km      integer CHECK (odometer_km >= 0),
  density_kg_m3    numeric(6,1),
  temperature_c    numeric(4,1),
  totalizer_start  numeric(14,2),
  totalizer_end    numeric(14,2),
  driver_pin_ok    boolean,
  pos_signature    text NOT NULL,               -- HMAC of the sealed POS record
  source           text NOT NULL DEFAULT 'pos', -- pos | dispenser | manual
  created_at       timestamptz NOT NULL DEFAULT now(),
  CHECK (abs(amount - quantity * rate_per_unit) < 1),
  CHECK (totalizer_end IS NULL OR totalizer_start IS NULL OR totalizer_end >= totalizer_start),
  PRIMARY KEY (id, occurred_at),
  UNIQUE (ref, occurred_at)          -- partition key must be part of every unique constraint
) PARTITION BY RANGE (occurred_at);

-- one partition per month; create ahead with a scheduler (pg_partman or cron)
CREATE TABLE fuel_transactions_2026_11 PARTITION OF fuel_transactions FOR VALUES FROM ('2026-11-01') TO ('2026-12-01');
CREATE TABLE fuel_transactions_2026_12 PARTITION OF fuel_transactions FOR VALUES FROM ('2026-12-01') TO ('2027-01-01');
CREATE TABLE fuel_transactions_2027_01 PARTITION OF fuel_transactions FOR VALUES FROM ('2027-01-01') TO ('2027-02-01');

CREATE INDEX ft_outlet_time   ON fuel_transactions (outlet_id, occurred_at DESC);
CREATE INDEX ft_vehicle_time  ON fuel_transactions (vehicle_id, occurred_at DESC) WHERE vehicle_id IS NOT NULL;
CREATE INDEX ft_customer_time ON fuel_transactions (customer_id, occurred_at DESC) WHERE customer_id IS NOT NULL;

CREATE TABLE digital_receipts (
  receipt_id      text PRIMARY KEY,             -- same as fuel_transactions.ref
  transaction_ref text NOT NULL,
  qr_payload      text NOT NULL,                -- "<receipt_id>|<signature>"
  delivered_via   text[] NOT NULL DEFAULT '{sms,app}',
  delivered_at    timestamptz,
  verified_count  integer NOT NULL DEFAULT 0,
  last_verified_at timestamptz
);

-- Rule results written by the ingestion service (tank capacity, repeat fill, off-route ...)
CREATE TABLE transaction_flags (
  transaction_ref text NOT NULL,
  rule            text NOT NULL,
  detail          jsonb,
  raised_at       timestamptz NOT NULL DEFAULT now(),
  cleared_by      uuid REFERENCES users(id),
  cleared_at      timestamptz,
  PRIMARY KEY (transaction_ref, rule)
);

-- ---------- loyalty & wallet ----------
CREATE TABLE loyalty_ledger (
  id              bigserial PRIMARY KEY,
  user_id         uuid REFERENCES users(id),
  fleet_id        uuid REFERENCES fleets(id),
  points          integer NOT NULL,             -- + earned, − redeemed
  reason          text NOT NULL,                -- fill, verified_bonus, redemption ...
  transaction_ref text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  CHECK ((user_id IS NULL) <> (fleet_id IS NULL))
);
CREATE INDEX loyalty_user ON loyalty_ledger (user_id, created_at DESC);

CREATE TABLE wallet_ledger (
  id              bigserial PRIMARY KEY,
  user_id         uuid NOT NULL REFERENCES users(id),
  amount          numeric(12,2) NOT NULL,       -- + top-up, − spend
  kind            text NOT NULL,
  reference       text,
  created_at      timestamptz NOT NULL DEFAULT now()
);

-- ---------- complaints ----------
CREATE TABLE complaints (
  id              text PRIMARY KEY,             -- CMP-1042
  raised_by       uuid REFERENCES users(id),
  outlet_id       uuid NOT NULL REFERENCES outlets(id),
  transaction_ref text,
  category        text NOT NULL,
  description     text NOT NULL,
  status          complaint_status NOT NULL DEFAULT 'raised',
  raised_at       timestamptz NOT NULL DEFAULT now(),
  acknowledged_at timestamptz,
  resolved_at     timestamptz,
  customer_rating smallint CHECK (customer_rating BETWEEN 1 AND 5)
);
-- SLA view: anything unresolved after 48 h escalates to the regional office
CREATE VIEW complaints_sla AS
SELECT c.*, (resolved_at IS NULL AND raised_at < now() - interval '48 hours') AS escalated,
       extract(epoch FROM coalesce(resolved_at, now()) - raised_at) / 3600 AS age_hours
FROM complaints c;
CREATE INDEX complaints_outlet_open ON complaints (outlet_id) WHERE status <> 'resolved';

CREATE TABLE ratings (
  transaction_ref text PRIMARY KEY,
  outlet_id       uuid NOT NULL REFERENCES outlets(id),
  stars           smallint NOT NULL CHECK (stars BETWEEN 1 AND 5),
  comment         text,
  created_at      timestamptz NOT NULL DEFAULT now()
);

-- ---------- trust ----------
CREATE TABLE trust_weights (
  version         integer PRIMARY KEY,
  w_rating        numeric(4,3) NOT NULL,
  w_complaints    numeric(4,3) NOT NULL,
  w_resolution    numeric(4,3) NOT NULL,
  w_verify        numeric(4,3) NOT NULL,
  w_repeat        numeric(4,3) NOT NULL,
  w_service       numeric(4,3) NOT NULL,
  approved_by     uuid REFERENCES users(id),
  effective_from  date NOT NULL
);
INSERT INTO trust_weights VALUES (1, .25, .15, .15, .20, .15, .10, NULL, '2026-04-01');

CREATE TABLE trust_scores (
  outlet_id           uuid NOT NULL REFERENCES outlets(id),
  score_date          date NOT NULL,
  weights_version     integer NOT NULL REFERENCES trust_weights(version),
  avg_rating          numeric(3,2),
  complaints_per_1k   numeric(6,2),
  resolution_hours    numeric(6,1),
  verification_pct    numeric(5,2),
  repeat_pct          numeric(5,2),
  service_quality     numeric(5,1),
  score               numeric(5,1) NOT NULL,
  PRIMARY KEY (outlet_id, score_date)
);

-- Normalisation used by the dashboard (keep in sync with trustParts() in index.html)
CREATE OR REPLACE FUNCTION trust_score(
  rating numeric, cpk numeric, res_h numeric, verify numeric, repeat_pct numeric, service numeric, v integer DEFAULT 1)
RETURNS numeric LANGUAGE sql STABLE AS $$
  WITH w AS (SELECT * FROM trust_weights WHERE version = v),
  p AS (SELECT
    rating / 5 * 100                                         AS s_rating,
    greatest(0, least(100, 100 - cpk * 7))                   AS s_cpk,
    greatest(0, least(100, 100 - (res_h - 2) * 1.3))         AS s_res,
    greatest(0, least(100, (verify - 90) / 10 * 100))        AS s_ver,
    greatest(0, least(100, (repeat_pct - 35) / 45 * 100))    AS s_rep,
    service                                                  AS s_svc)
  SELECT round((w_rating*s_rating + w_complaints*s_cpk + w_resolution*s_res + w_verify*s_ver + w_repeat*s_rep + w_service*s_svc)
         / (w_rating+w_complaints+w_resolution+w_verify+w_repeat+w_service), 1)
  FROM w, p;
$$;

-- ---------- AI & ESG ----------
CREATE TABLE ai_predictions (
  id              bigserial PRIMARY KEY,
  model           text NOT NULL,                -- demand_forecast, churn, fraud, nozzle_drift ...
  model_version   text NOT NULL,
  subject_type    text NOT NULL,                -- outlet, vehicle, driver, customer, region
  subject_id      text NOT NULL,
  headline        text NOT NULL,
  value           numeric,
  confidence      numeric(4,3) CHECK (confidence BETWEEN 0 AND 1),
  severity        alert_severity NOT NULL DEFAULT 'info',
  recommendation  text,
  features        jsonb,                        -- the signals that triggered it, for explainability
  assigned_to     uuid REFERENCES users(id),
  action_status   text NOT NULL DEFAULT 'open',
  created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ai_open ON ai_predictions (severity, created_at DESC) WHERE action_status = 'open';

CREATE TABLE esg_metrics (
  scope           text NOT NULL,                -- outlet | fleet | region | national
  scope_id        text NOT NULL,
  period_month    date NOT NULL,
  co2e_tonnes     numeric(12,2),
  co2e_avoided_t  numeric(12,2),
  solar_kwh       numeric(14,1),
  paper_receipts_avoided bigint,
  ev_cng_points   integer,
  PRIMARY KEY (scope, scope_id, period_month)
);

-- ---------- views the dashboards call ----------
CREATE MATERIALIZED VIEW outlet_daily AS
SELECT outlet_id,
       date_trunc('day', occurred_at)::date AS day,
       count(*)                               AS txns,
       sum(quantity)                          AS litres,
       sum(amount)                            AS revenue,
       avg((driver_pin_ok IS NOT FALSE)::int) * 100 AS verified_pct
FROM fuel_transactions
GROUP BY 1, 2;
CREATE UNIQUE INDEX ON outlet_daily (outlet_id, day);

CREATE VIEW vehicle_efficiency AS
SELECT vehicle_id,
       sum(km)::numeric / nullif(sum(quantity), 0) AS km_per_unit
FROM (
  SELECT vehicle_id, quantity,
         odometer_km - lag(odometer_km) OVER (PARTITION BY vehicle_id ORDER BY occurred_at) AS km
  FROM fuel_transactions WHERE vehicle_id IS NOT NULL AND odometer_km IS NOT NULL
) t
WHERE km > 0
GROUP BY vehicle_id;

-- Row-level security: each role sees only its slice. Enable per table as needed.
ALTER TABLE fuel_transactions ENABLE ROW LEVEL SECURITY;
CREATE POLICY ft_customer ON fuel_transactions FOR SELECT
  USING (customer_id = current_setting('app.user_id', true)::uuid);
CREATE POLICY ft_fleet ON fuel_transactions FOR SELECT
  USING (vehicle_id IN (SELECT id FROM vehicles WHERE fleet_id = current_setting('app.fleet_id', true)::uuid));
CREATE POLICY ft_outlet ON fuel_transactions FOR SELECT
  USING (outlet_id = current_setting('app.outlet_id', true)::uuid);
