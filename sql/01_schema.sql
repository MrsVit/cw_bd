-- PostgreSQL 16+. 12 persistent base tables: 11 domain + audit_log.
BEGIN;
CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE SCHEMA park;
REVOKE ALL ON SCHEMA park FROM PUBLIC;
SET LOCAL search_path = park, public, pg_catalog;

CREATE TABLE zones (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name text NOT NULL UNIQUE CHECK (btrim(name) <> ''),
    kind text NOT NULL CHECK (kind IN ('CHILDREN','ADULT','FOOD')),
    description text NOT NULL DEFAULT ''
);
CREATE TABLE attractions (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    zone_id bigint NOT NULL REFERENCES zones(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    name text NOT NULL CHECK (btrim(name) <> ''),
    base_price numeric(10,2) NOT NULL CHECK (base_price BETWEEN 1 AND 100000),
    min_age smallint NOT NULL DEFAULT 0 CHECK (min_age BETWEEN 0 AND 100),
    capacity integer NOT NULL CHECK (capacity BETWEEN 1 AND 1000),
    active boolean NOT NULL DEFAULT true,
    UNIQUE (zone_id, name)
);
CREATE TABLE ticket_types (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code text NOT NULL UNIQUE CHECK (code IN ('CHILD','STUDENT','ADULT','VIP')),
    name text NOT NULL CHECK (btrim(name) <> ''),
    price_factor numeric(5,2) NOT NULL CHECK (price_factor BETWEEN 0.10 AND 5.00),
    min_age smallint NOT NULL DEFAULT 0 CHECK (min_age BETWEEN 0 AND 120),
    max_age smallint NOT NULL DEFAULT 120 CHECK (max_age BETWEEN 0 AND 120),
    student_only boolean NOT NULL DEFAULT false,
    priority_access boolean NOT NULL DEFAULT false,
    CHECK (min_age <= max_age)
);
CREATE TABLE visitors (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    full_name text NOT NULL CHECK (btrim(full_name) <> ''),
    birth_date date NOT NULL CHECK (birth_date >= DATE '1900-01-01'),
    email text NOT NULL UNIQUE CHECK (email = lower(email) AND position('@' IN email) > 1),
    is_student boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE membership_cards (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    visitor_id bigint NOT NULL UNIQUE REFERENCES visitors(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    card_number uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    discount_pct numeric(5,2) NOT NULL DEFAULT 0 CHECK (discount_pct BETWEEN 0 AND 50),
    balance numeric(14,2) NOT NULL DEFAULT 0 CHECK (balance >= 0),
    active boolean NOT NULL DEFAULT true,
    valid_until date NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (id, visitor_id)
);
CREATE TABLE employees (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    full_name text NOT NULL CHECK (btrim(full_name) <> ''),
    email text NOT NULL UNIQUE CHECK (email = lower(email) AND position('@' IN email) > 1),
    job_title text NOT NULL CHECK (btrim(job_title) <> ''),
    active boolean NOT NULL DEFAULT true
);
CREATE TABLE outlets (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    zone_id bigint NOT NULL REFERENCES zones(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    name text NOT NULL CHECK (btrim(name) <> ''),
    kind text NOT NULL CHECK (kind IN ('SHOP','RESTAURANT','CAFE','KIOSK')),
    active boolean NOT NULL DEFAULT true,
    UNIQUE (zone_id, name)
);
CREATE TABLE shifts (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    employee_id bigint NOT NULL REFERENCES employees(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    zone_id bigint REFERENCES zones(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    attraction_id bigint REFERENCES attractions(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    outlet_id bigint REFERENCES outlets(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    CHECK (ends_at > starts_at AND ends_at <= starts_at + interval '24 hours'),
    -- A shift has one concrete workplace, not redundant location identifiers.
    CHECK (num_nonnulls(zone_id, attraction_id, outlet_id) = 1),
    CONSTRAINT shifts_no_overlap EXCLUDE USING gist (
        employee_id WITH =, tstzrange(starts_at, ends_at, '[)') WITH &&
    )
);
CREATE TABLE attraction_sessions (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    attraction_id bigint NOT NULL REFERENCES attractions(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    capacity integer NOT NULL CHECK (capacity BETWEEN 1 AND 1000),
    -- Controlled cache: number of non-cancelled tickets, maintained by trigger.
    booked_count integer NOT NULL DEFAULT 0,
    status text NOT NULL DEFAULT 'SCHEDULED' CHECK (status IN ('SCHEDULED','CLOSED','CANCELLED')),
    CHECK (ends_at > starts_at AND ends_at <= starts_at + interval '12 hours'),
    CHECK (booked_count BETWEEN 0 AND capacity),
    CHECK (status <> 'CANCELLED' OR booked_count = 0),
    CONSTRAINT sessions_no_overlap EXCLUDE USING gist (
        attraction_id WITH =, tstzrange(starts_at, ends_at, '[)') WITH &&
    )
);
CREATE TABLE tickets (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    session_id bigint NOT NULL REFERENCES attraction_sessions(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    visitor_id bigint NOT NULL REFERENCES visitors(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    ticket_type_id bigint NOT NULL REFERENCES ticket_types(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    payment_method text NOT NULL CHECK (payment_method IN ('CASH','CARD')),
    card_id bigint,
    FOREIGN KEY (card_id, visitor_id) REFERENCES membership_cards(id, visitor_id)
        ON UPDATE RESTRICT ON DELETE RESTRICT,
    -- Independent historical facts of sale; not current catalog attributes.
    base_price numeric(10,2) NOT NULL CHECK (base_price >= 1),
    type_factor numeric(5,2) NOT NULL CHECK (type_factor BETWEEN 0.10 AND 5.00),
    card_discount_pct numeric(5,2) NOT NULL CHECK (card_discount_pct BETWEEN 0 AND 50),
    priority_access boolean NOT NULL,
    amount numeric(12,2) GENERATED ALWAYS AS
        (round(base_price * type_factor * (1 - card_discount_pct / 100), 2)) STORED,
    status text NOT NULL DEFAULT 'PAID' CHECK (status IN ('PAID','USED','CANCELLED')),
    purchased_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    status_changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((payment_method = 'CASH' AND card_id IS NULL AND card_discount_pct = 0)
        OR (payment_method = 'CARD' AND card_id IS NOT NULL)),
    CHECK (amount > 0),
    CHECK (status_changed_at >= purchased_at)
);
-- One seat/visitor/session; cancellation permits repurchase and preserves history.
CREATE UNIQUE INDEX tickets_live_visitor_session_uk ON tickets(visitor_id,session_id)
WHERE status <> 'CANCELLED';
CREATE TABLE card_transactions (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    card_id bigint NOT NULL REFERENCES membership_cards(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    ticket_id bigint REFERENCES tickets(id) ON UPDATE RESTRICT ON DELETE RESTRICT,
    kind text NOT NULL CHECK (kind IN ('TOPUP','PURCHASE','REFUND')),
    delta numeric(12,2) NOT NULL CHECK (delta <> 0),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((kind = 'TOPUP' AND ticket_id IS NULL AND delta > 0 AND delta <= 1000000)
        OR (kind = 'PURCHASE' AND ticket_id IS NOT NULL AND delta < 0)
        OR (kind = 'REFUND' AND ticket_id IS NOT NULL AND delta > 0)),
    UNIQUE (ticket_id, kind)
);
CREATE TABLE audit_log (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    entity_name text NOT NULL CHECK (entity_name IN ('attractions','tickets')),
    entity_id bigint NOT NULL,
    operation text NOT NULL CHECK (operation IN ('INSERT','UPDATE','DELETE')),
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    actor text NOT NULL,
    old_data jsonb,
    new_data jsonb,
    CHECK ((operation = 'INSERT' AND old_data IS NULL AND new_data IS NOT NULL)
        OR (operation = 'UPDATE' AND old_data IS NOT NULL AND new_data IS NOT NULL)
        OR (operation = 'DELETE' AND old_data IS NOT NULL AND new_data IS NULL))
);
COMMIT;
