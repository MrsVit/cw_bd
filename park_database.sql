-- Парк аттракционов. Полная установка для PostgreSQL 16+ на пустой БД.
-- Выполнять владельцем БД/администратором, НЕ ролью park_app.
-- Этот файл объединяет sql/01..07; при Docker Compose его запускать НЕ нужно.
-- В psql после установки задайте пароль интерактивно: \password park_app
-- Затем ALTER ROLE park_app LOGIN; (если создана роль NOLOGIN).
-- В исходном коде нет паролей. Используйте отдельные учётные данные.
DO $$ BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='park_app') THEN
    CREATE ROLE park_app NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
 END IF;
 IF current_user='park_app' THEN RAISE EXCEPTION 'Execute as a separate database owner'; END IF;
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='park_app' AND (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls)) THEN
    RAISE EXCEPTION 'park_app must be a non-privileged dedicated application role'; END IF;
 EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC',current_database());
 EXECUTE format('GRANT CONNECT ON DATABASE %I TO park_app',current_database());
END; $$;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
SET TIME ZONE 'Europe/Moscow';

-- ===== sql/01_schema.sql =====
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

-- ===== sql/02_logic.sql =====
-- All mutations of tickets and money are controlled by SQL, not by client calculations.
BEGIN;
SET LOCAL search_path = park, pg_catalog;
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

CREATE FUNCTION guard_visitor() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, park, pg_temp AS $$
BEGIN
    IF NEW.birth_date > (clock_timestamp() AT TIME ZONE 'Europe/Moscow')::date THEN
        RAISE EXCEPTION 'Дата рождения не может быть в будущем' USING ERRCODE = '22023';
    END IF;
    RETURN NEW;
END; $$;
CREATE TRIGGER visitors_birth_date BEFORE INSERT OR UPDATE OF birth_date ON visitors
FOR EACH ROW EXECUTE FUNCTION guard_visitor();

CREATE FUNCTION guard_zone() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, park, pg_temp AS $$
BEGIN
    IF NEW.kind = 'FOOD' AND OLD.kind <> 'FOOD' AND EXISTS (SELECT 1 FROM attractions WHERE zone_id = OLD.id) THEN
        RAISE EXCEPTION 'Зона с аттракционами не может стать зоной питания' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END; $$;
CREATE TRIGGER zones_guard BEFORE UPDATE OF kind ON zones
FOR EACH ROW EXECUTE FUNCTION guard_zone();

CREATE FUNCTION guard_attraction() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE v_kind text;
BEGIN
    SELECT kind INTO v_kind FROM zones WHERE id=NEW.zone_id FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Зона не найдена' USING ERRCODE = '23503'; END IF;
    IF v_kind = 'FOOD' THEN
        RAISE EXCEPTION 'Аттракцион нельзя размещать в зоне питания' USING ERRCODE = '22023';
    END IF;
    -- Keep location history unambiguous: an attraction with a schedule cannot be moved.
    IF TG_OP = 'UPDATE' THEN
        IF NEW.zone_id <> OLD.zone_id AND EXISTS (
            SELECT 1 FROM attraction_sessions WHERE attraction_id = OLD.id
        ) THEN
            RAISE EXCEPTION 'Нельзя переносить аттракцион с существующими сеансами' USING ERRCODE = 'P0001';
        END IF;
        IF NEW.capacity < OLD.capacity AND EXISTS (
            SELECT 1 FROM attraction_sessions WHERE attraction_id = OLD.id
                AND starts_at > clock_timestamp() AND status = 'SCHEDULED' AND capacity > NEW.capacity
        ) THEN
            RAISE EXCEPTION 'Вместимость меньше вместимости будущего сеанса' USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NEW;
END; $$;
CREATE TRIGGER attractions_guard BEFORE INSERT OR UPDATE ON attractions
FOR EACH ROW EXECUTE FUNCTION guard_attraction();

CREATE FUNCTION guard_session() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE v_capacity integer;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF (NEW.attraction_id, NEW.starts_at, NEW.ends_at) IS DISTINCT FROM
           (OLD.attraction_id, OLD.starts_at, OLD.ends_at) AND EXISTS (
               SELECT 1 FROM tickets WHERE session_id = OLD.id
           ) THEN
            RAISE EXCEPTION 'Нельзя переносить сеанс с историей продаж' USING ERRCODE = 'P0001';
        END IF;
        IF OLD.status = 'CANCELLED' AND NEW.status <> OLD.status THEN
            RAISE EXCEPTION 'Отменённый сеанс нельзя возобновить' USING ERRCODE = 'P0001';
        END IF;
        -- Internal counter updates must not re-read mutable attraction attributes.
        IF (NEW.attraction_id, NEW.starts_at, NEW.ends_at, NEW.capacity) IS NOT DISTINCT FROM
           (OLD.attraction_id, OLD.starts_at, OLD.ends_at, OLD.capacity)
           AND (NEW.status = OLD.status OR NEW.status <> 'SCHEDULED') THEN
            RETURN NEW;
        END IF;
    END IF;
    SELECT capacity INTO v_capacity FROM attractions WHERE id = NEW.attraction_id FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Аттракцион не найден' USING ERRCODE = '23503'; END IF;
    IF NEW.capacity > v_capacity THEN
        RAISE EXCEPTION 'Вместимость сеанса превышает вместимость аттракциона' USING ERRCODE = '22023';
    END IF;
    RETURN NEW;
END; $$;
CREATE TRIGGER sessions_guard BEFORE INSERT OR UPDATE ON attraction_sessions
FOR EACH ROW EXECUTE FUNCTION guard_session();

CREATE FUNCTION guard_shift() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE v_active boolean;
BEGIN
    SELECT active INTO v_active FROM employees WHERE id = NEW.employee_id FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Сотрудник не найден' USING ERRCODE = '23503'; END IF;
    IF NOT v_active AND NEW.ends_at > clock_timestamp() THEN
        RAISE EXCEPTION 'Нельзя назначить будущую смену неактивному сотруднику' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END; $$;
CREATE TRIGGER shifts_guard BEFORE INSERT OR UPDATE ON shifts
FOR EACH ROW EXECUTE FUNCTION guard_shift();

-- A used tariff code is an immutable classification; its price factor may change.
CREATE FUNCTION guard_ticket_type() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, park, pg_temp AS $$
BEGIN
    IF NEW.code <> OLD.code AND EXISTS (SELECT 1 FROM tickets WHERE ticket_type_id=OLD.id) THEN
        RAISE EXCEPTION 'Нельзя менять код использованного тарифа' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END; $$;
CREATE TRIGGER ticket_types_guard BEFORE UPDATE OF code ON ticket_types
FOR EACH ROW EXECUTE FUNCTION guard_ticket_type();

-- Ledger is append-only. A row is the source of truth; the card balance is an atomic cache.
CREATE FUNCTION apply_card_transaction() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE t tickets%ROWTYPE;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'Журнал движений неизменяем' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.kind IN ('PURCHASE','REFUND') THEN
        SELECT * INTO t FROM tickets WHERE id = NEW.ticket_id;
        IF NOT FOUND OR t.card_id IS DISTINCT FROM NEW.card_id OR t.payment_method <> 'CARD'
           OR (NEW.kind = 'PURCHASE' AND (NEW.delta <> -t.amount OR t.status <> 'PAID'))
           OR (NEW.kind = 'REFUND' AND (NEW.delta <> t.amount OR t.status <> 'CANCELLED')) THEN
            RAISE EXCEPTION 'Движение не соответствует билету' USING ERRCODE = '22023';
        END IF;
    END IF;
    UPDATE membership_cards
    SET balance = balance + NEW.delta
    WHERE id = NEW.card_id AND balance + NEW.delta >= 0
      AND (NEW.kind = 'REFUND' OR (active AND valid_until >=
                 (NEW.created_at AT TIME ZONE 'Europe/Moscow')::date));
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Недостаточно средств, карта неактивна или не найдена' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END; $$;
CREATE TRIGGER card_ledger_apply BEFORE INSERT OR UPDATE OR DELETE ON card_transactions
FOR EACH ROW EXECUTE FUNCTION apply_card_transaction();

-- Both purchase and cancellation acquire the session row before the card row.
-- The trigger owns validation, historical price snapshots and seat count.
CREATE FUNCTION guard_ticket() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE
    s attraction_sessions%ROWTYPE;
    a attractions%ROWTYPE;
    v visitors%ROWTYPE;
    tt ticket_types%ROWTYPE;
    c membership_cards%ROWTYPE;
    v_age integer;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Билет нельзя удалять; используйте отмену' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PAID' THEN RAISE EXCEPTION 'Новый билет должен быть оплачен' USING ERRCODE = '22023'; END IF;
        SELECT * INTO s FROM attraction_sessions WHERE id = NEW.session_id FOR UPDATE;
        IF NOT FOUND THEN RAISE EXCEPTION 'Сеанс не найден' USING ERRCODE = 'P0002'; END IF;
        IF s.status <> 'SCHEDULED' OR NEW.purchased_at >= s.starts_at THEN
            RAISE EXCEPTION 'Продажа на данный сеанс закрыта' USING ERRCODE = 'P0001';
        END IF;
        SELECT * INTO a FROM attractions WHERE id = s.attraction_id FOR SHARE;
        IF NOT a.active THEN RAISE EXCEPTION 'Аттракцион не работает' USING ERRCODE = 'P0001'; END IF;
        SELECT * INTO v FROM visitors WHERE id = NEW.visitor_id FOR SHARE;
        IF NOT FOUND THEN RAISE EXCEPTION 'Посетитель не найден' USING ERRCODE = 'P0002'; END IF;
        SELECT * INTO tt FROM ticket_types WHERE id = NEW.ticket_type_id FOR SHARE;
        IF NOT FOUND THEN RAISE EXCEPTION 'Тип билета не найден' USING ERRCODE = 'P0002'; END IF;
        v_age := extract(year FROM age((s.starts_at AT TIME ZONE 'Europe/Moscow')::date, v.birth_date))::integer;
        IF v.birth_date > (s.starts_at AT TIME ZONE 'Europe/Moscow')::date OR v_age < a.min_age
           OR v_age NOT BETWEEN tt.min_age AND tt.max_age OR (tt.student_only AND NOT v.is_student) THEN
            RAISE EXCEPTION 'Посетитель не соответствует возрасту или категории билета' USING ERRCODE = '22023';
        END IF;
        NEW.base_price := a.base_price;
        NEW.type_factor := tt.price_factor;
        NEW.priority_access := tt.priority_access;
        NEW.card_discount_pct := 0;
        IF NEW.payment_method = 'CARD' THEN
            SELECT * INTO c FROM membership_cards WHERE id = NEW.card_id FOR UPDATE;
            IF NOT FOUND THEN RAISE EXCEPTION 'Карта не найдена' USING ERRCODE = 'P0002'; END IF;
            IF c.visitor_id <> NEW.visitor_id THEN
                RAISE EXCEPTION 'Карта принадлежит другому посетителю' USING ERRCODE = '22023';
            END IF;
            IF NOT c.active OR c.valid_until < (NEW.purchased_at AT TIME ZONE 'Europe/Moscow')::date
                OR c.created_at > NEW.purchased_at THEN
                RAISE EXCEPTION 'Карта не действует' USING ERRCODE = 'P0001';
            END IF;
            NEW.card_discount_pct := c.discount_pct;
        ELSIF NEW.payment_method <> 'CASH' OR NEW.card_id IS NOT NULL THEN
            RAISE EXCEPTION 'Неверный способ оплаты или указана лишняя карта' USING ERRCODE = '22023';
        END IF;
        UPDATE attraction_sessions SET booked_count = booked_count + 1
        WHERE id = s.id AND booked_count < capacity;
        IF NOT FOUND THEN RAISE EXCEPTION 'Нет свободных мест' USING ERRCODE = 'P0001'; END IF;
        NEW.status_changed_at := NEW.purchased_at;
        RETURN NEW;
    END IF;
    -- UPDATE: only status and its event time are allowed to change.
    IF (NEW.id, NEW.session_id, NEW.visitor_id, NEW.ticket_type_id, NEW.payment_method,
        NEW.card_id, NEW.base_price, NEW.type_factor, NEW.card_discount_pct,
        NEW.priority_access, NEW.purchased_at) IS DISTINCT FROM
       (OLD.id, OLD.session_id, OLD.visitor_id, OLD.ticket_type_id, OLD.payment_method,
        OLD.card_id, OLD.base_price, OLD.type_factor, OLD.card_discount_pct,
        OLD.priority_access, OLD.purchased_at) THEN
        RAISE EXCEPTION 'Условия совершённой продажи неизменяемы' USING ERRCODE = 'P0001';
    END IF;
    IF OLD.status <> 'PAID' OR NEW.status NOT IN ('CANCELLED','USED') THEN
        RAISE EXCEPTION 'Недопустимый переход статуса билета' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status_changed_at < OLD.status_changed_at THEN
        RAISE EXCEPTION 'Некорректное время изменения статуса' USING ERRCODE = '22023';
    END IF;
    SELECT * INTO s FROM attraction_sessions WHERE id = OLD.session_id FOR UPDATE;
    IF NEW.status = 'CANCELLED' THEN
        IF NEW.status_changed_at >= s.starts_at THEN
            RAISE EXCEPTION 'Отмена разрешена только до начала сеанса' USING ERRCODE = 'P0001';
        END IF;
        UPDATE attraction_sessions SET booked_count = booked_count - 1 WHERE id = s.id;
    ELSE
        IF NEW.status_changed_at < s.starts_at OR NEW.status_changed_at >= s.ends_at OR s.status = 'CANCELLED' THEN
            RAISE EXCEPTION 'Погашение допускается только во время сеанса' USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NEW;
END; $$;
CREATE TRIGGER tickets_guard BEFORE INSERT OR UPDATE OR DELETE ON tickets
FOR EACH ROW EXECUTE FUNCTION guard_ticket();

CREATE FUNCTION ticket_payment() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, park, pg_temp AS $$
BEGIN
    IF NEW.payment_method = 'CARD' THEN
        IF TG_OP = 'INSERT' THEN
            INSERT INTO card_transactions(card_id, ticket_id, kind, delta, created_at)
            VALUES (NEW.card_id, NEW.id, 'PURCHASE', -NEW.amount, NEW.purchased_at);
        ELSIF NEW.status = 'CANCELLED' THEN
            INSERT INTO card_transactions(card_id, ticket_id, kind, delta, created_at)
            VALUES (NEW.card_id, NEW.id, 'REFUND', NEW.amount, NEW.status_changed_at);
        END IF;
    END IF;
    RETURN NULL;
END; $$;
CREATE TRIGGER tickets_payment AFTER INSERT OR UPDATE ON tickets
FOR EACH ROW EXECUTE FUNCTION ticket_payment();

CREATE FUNCTION audit_change() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE v_old jsonb; v_new jsonb; v_id bigint;
BEGIN
    IF TG_OP <> 'INSERT' THEN v_old := to_jsonb(OLD); v_id := OLD.id; END IF;
    IF TG_OP <> 'DELETE' THEN v_new := to_jsonb(NEW); v_id := NEW.id; END IF;
    IF TG_OP = 'UPDATE' AND v_old = v_new THEN RETURN NULL; END IF;
    INSERT INTO audit_log(entity_name, entity_id, operation, actor, old_data, new_data)
    VALUES (TG_TABLE_NAME, v_id, TG_OP, session_user, v_old, v_new);
    RETURN NULL;
END; $$;
CREATE TRIGGER attractions_audit AFTER INSERT OR UPDATE OR DELETE ON attractions
FOR EACH ROW EXECUTE FUNCTION audit_change();
CREATE TRIGGER tickets_audit AFTER INSERT OR UPDATE OR DELETE ON tickets
FOR EACH ROW EXECUTE FUNCTION audit_change();

-- Functions called by backend. SECURITY DEFINER has fixed trusted search_path.
CREATE FUNCTION issue_card(p_visitor_id bigint, p_discount numeric, p_valid_until date,
                           p_initial_amount numeric DEFAULT 0)
RETURNS membership_cards LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE c membership_cards%ROWTYPE;
BEGIN
    IF p_visitor_id IS NULL OR p_discount IS NULL OR p_discount NOT BETWEEN 0 AND 50
       OR p_discount <> round(p_discount,2) OR p_valid_until IS NULL
       OR p_valid_until < (clock_timestamp() AT TIME ZONE 'Europe/Moscow')::date
       OR p_initial_amount IS NULL OR p_initial_amount NOT BETWEEN 0 AND 1000000
       OR p_initial_amount <> round(p_initial_amount,2) THEN
        RAISE EXCEPTION 'Некорректные параметры карты' USING ERRCODE = '22023';
    END IF;
    INSERT INTO membership_cards(visitor_id, discount_pct, valid_until)
    VALUES (p_visitor_id, p_discount, p_valid_until) RETURNING * INTO c;
    IF p_initial_amount > 0 THEN
        INSERT INTO card_transactions(card_id, kind, delta) VALUES (c.id, 'TOPUP', p_initial_amount);
    END IF;
    SELECT * INTO c FROM membership_cards WHERE id = c.id;
    RETURN c;
END; $$;
CREATE FUNCTION top_up_card(p_card_id bigint, p_amount numeric)
RETURNS membership_cards LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE c membership_cards%ROWTYPE;
BEGIN
    IF p_amount IS NULL OR p_amount <= 0 OR p_amount > 1000000 OR p_amount <> round(p_amount,2) THEN
        RAISE EXCEPTION 'Некорректная сумма пополнения' USING ERRCODE = '22023';
    END IF;
    PERFORM id FROM membership_cards WHERE id = p_card_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Карта не найдена' USING ERRCODE = 'P0002'; END IF;
    INSERT INTO card_transactions(card_id, kind, delta) VALUES (p_card_id, 'TOPUP', p_amount);
    SELECT * INTO c FROM membership_cards WHERE id = p_card_id;
    RETURN c;
END; $$;
CREATE FUNCTION configure_card(p_card_id bigint, p_discount numeric, p_active boolean, p_valid_until date)
RETURNS membership_cards LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE c membership_cards%ROWTYPE;
BEGIN
    IF p_discount IS NULL OR p_discount NOT BETWEEN 0 AND 50 OR p_discount <> round(p_discount,2)
       OR p_active IS NULL OR p_valid_until IS NULL THEN
        RAISE EXCEPTION 'Некорректные параметры карты' USING ERRCODE = '22023';
    END IF;
    UPDATE membership_cards SET discount_pct = p_discount, active = p_active, valid_until = p_valid_until
    WHERE id = p_card_id RETURNING * INTO c;
    IF NOT FOUND THEN RAISE EXCEPTION 'Карта не найдена' USING ERRCODE = 'P0002'; END IF;
    RETURN c;
END; $$;
CREATE FUNCTION buy_ticket(p_session_id bigint, p_visitor_id bigint, p_type_id bigint,
                           p_method text, p_card_id bigint DEFAULT NULL)
RETURNS tickets LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE t tickets%ROWTYPE;
BEGIN
    -- Take the session lock before assigning the sale timestamp (the trigger validates).
    PERFORM id FROM attraction_sessions WHERE id=p_session_id FOR UPDATE;
    INSERT INTO tickets(session_id, visitor_id, ticket_type_id, payment_method, card_id)
    VALUES (p_session_id, p_visitor_id, p_type_id, p_method, p_card_id) RETURNING * INTO t;
    RETURN t;
END; $$;
CREATE FUNCTION cancel_ticket(p_ticket_id bigint) RETURNS tickets
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE t tickets%ROWTYPE; v_session_id bigint;
BEGIN
    SELECT session_id INTO v_session_id FROM tickets WHERE id=p_ticket_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Билет не найден' USING ERRCODE = 'P0002'; END IF;
    PERFORM id FROM attraction_sessions WHERE id=v_session_id FOR UPDATE;
    UPDATE tickets SET status = 'CANCELLED', status_changed_at = clock_timestamp()
    WHERE id = p_ticket_id RETURNING * INTO t;
    IF NOT FOUND THEN RAISE EXCEPTION 'Билет не найден' USING ERRCODE = 'P0002'; END IF;
    RETURN t;
END; $$;
CREATE FUNCTION redeem_ticket(p_ticket_id bigint) RETURNS tickets
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, park, pg_temp AS $$
DECLARE t tickets%ROWTYPE; v_session_id bigint;
BEGIN
    SELECT session_id INTO v_session_id FROM tickets WHERE id=p_ticket_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Билет не найден' USING ERRCODE = 'P0002'; END IF;
    PERFORM id FROM attraction_sessions WHERE id=v_session_id FOR UPDATE;
    UPDATE tickets SET status = 'USED', status_changed_at = clock_timestamp()
    WHERE id = p_ticket_id RETURNING * INTO t;
    IF NOT FOUND THEN RAISE EXCEPTION 'Билет не найден' USING ERRCODE = 'P0002'; END IF;
    RETURN t;
END; $$;
COMMIT;

-- ===== sql/03_reports.sql =====
BEGIN;
SET LOCAL search_path = park, pg_catalog;
-- Live operational views. Never use a delayed aggregate to authorize a purchase.
CREATE VIEW v_ticket_details AS
SELECT t.id, t.session_id, t.visitor_id, v.full_name AS visitor_name,
       a.id AS attraction_id, a.name AS attraction_name, z.id AS zone_id,
       z.name AS zone_name, tt.code AS ticket_type, t.payment_method, t.card_id,
       t.base_price, t.type_factor, t.card_discount_pct, t.amount, t.priority_access,
       t.status, t.purchased_at, t.status_changed_at, s.starts_at, s.ends_at
FROM tickets t
JOIN visitors v ON v.id = t.visitor_id
JOIN attraction_sessions s ON s.id = t.session_id
JOIN attractions a ON a.id = s.attraction_id
JOIN zones z ON z.id = a.zone_id
JOIN ticket_types tt ON tt.id = t.ticket_type_id;

CREATE VIEW v_session_load AS
SELECT s.id AS session_id, a.id AS attraction_id, a.name AS attraction_name,
       z.id AS zone_id, z.name AS zone_name, s.starts_at, s.ends_at, s.status,
       s.capacity, s.booked_count, s.capacity - s.booked_count AS free_seats,
       round(100.0 * s.booked_count / s.capacity, 2) AS occupancy_pct
FROM attraction_sessions s
JOIN attractions a ON a.id = s.attraction_id
JOIN zones z ON z.id = a.zone_id;

-- R1: session load is v_session_load (including empty sessions).
-- R2: revenue per attraction. LEFT JOIN preserves attractions without sales.
CREATE VIEW r_attraction_revenue AS
SELECT a.id AS attraction_id, a.name AS attraction_name, z.id AS zone_id,
       z.name AS zone_name, count(t.id) FILTER (WHERE t.status <> 'CANCELLED') AS sold_count,
       count(t.id) FILTER (WHERE t.status = 'USED') AS used_count,
       count(t.id) FILTER (WHERE t.status = 'CANCELLED') AS cancelled_count,
       coalesce(sum(t.amount) FILTER (WHERE t.status <> 'CANCELLED'), 0) AS net_revenue,
       coalesce(sum(t.amount) FILTER (WHERE t.status <> 'CANCELLED' AND t.payment_method = 'CASH'),0) AS cash_revenue,
       coalesce(sum(t.amount) FILTER (WHERE t.status <> 'CANCELLED' AND t.payment_method = 'CARD'),0) AS card_revenue
FROM attractions a JOIN zones z ON z.id = a.zone_id
LEFT JOIN attraction_sessions s ON s.attraction_id = a.id
LEFT JOIN tickets t ON t.session_id = s.id
GROUP BY a.id, a.name, z.id, z.name;

-- R3: repeat customers with at least two non-refunded tickets, with their total spend.
CREATE VIEW r_repeat_visitors AS
SELECT v.id AS visitor_id, v.full_name, count(t.id) AS ticket_count,
       count(DISTINCT t.session_id) AS sessions_count, sum(t.amount) AS total_spend
FROM visitors v JOIN tickets t ON t.visitor_id = v.id
WHERE t.status <> 'CANCELLED'
GROUP BY v.id, v.full_name HAVING count(t.id) >= 2;

-- R4: visitors who have not yet bought a non-refunded ticket.
CREATE VIEW r_visitors_without_tickets AS
SELECT v.id AS visitor_id, v.full_name, v.created_at
FROM visitors v WHERE NOT EXISTS (
    SELECT 1 FROM tickets t WHERE t.visitor_id = v.id AND t.status <> 'CANCELLED'
);

-- R5: ledger reconciliation. All opening amounts are TOPUP rows, so SUM(delta) is authoritative.
CREATE VIEW r_card_reconciliation AS
SELECT c.id AS card_id, c.visitor_id, c.balance, c.active, c.valid_until,
       coalesce(sum(m.delta), 0) AS ledger_balance,
       c.balance - coalesce(sum(m.delta), 0) AS difference,
       count(m.id) AS operation_count
FROM membership_cards c LEFT JOIN card_transactions m ON m.card_id = c.id
GROUP BY c.id, c.visitor_id, c.balance, c.active, c.valid_until;

-- R6: staff covering the entire session, either at the ride itself or its zone.
-- A shift is a single workplace; employee overlap is forbidden.
CREATE VIEW r_staff_coverage AS
SELECT s.id AS session_id, a.id AS attraction_id, a.name AS attraction_name,
       s.starts_at, s.ends_at, s.status,
       count(DISTINCT e.id) AS staff_count,
       (count(DISTINCT e.id) = 0) AS needs_staff
FROM attraction_sessions s JOIN attractions a ON a.id = s.attraction_id
LEFT JOIN shifts sh ON (sh.attraction_id = a.id OR sh.zone_id = a.zone_id)
    AND sh.starts_at <= s.starts_at AND sh.ends_at >= s.ends_at
LEFT JOIN employees e ON e.id = sh.employee_id
    AND (e.active OR s.ends_at <= CURRENT_TIMESTAMP)
GROUP BY s.id, a.id, a.name, s.starts_at, s.ends_at, s.status;

-- R7: complex report, attraction revenue ranking by calendar month, previous active month,
-- growth and running total. Uses sale-month allocation of current net sales (not cashflow).
CREATE VIEW r_monthly_ranking AS
WITH monthly AS (
    SELECT date_trunc('month', t.purchased_at AT TIME ZONE 'Europe/Moscow')::date AS month,
           a.id AS attraction_id, a.name AS attraction_name, a.zone_id,
           count(*) AS sold_count, sum(t.amount) AS revenue
    FROM tickets t JOIN attraction_sessions s ON s.id = t.session_id
    JOIN attractions a ON a.id = s.attraction_id
    WHERE t.status <> 'CANCELLED'
    GROUP BY 1, a.id, a.name, a.zone_id
), trends AS (
    SELECT monthly.*,
           rank() OVER (PARTITION BY month ORDER BY revenue DESC) AS revenue_rank,
           lag(revenue) OVER (PARTITION BY attraction_id ORDER BY month) AS previous_active_month_revenue,
           sum(revenue) OVER (PARTITION BY attraction_id ORDER BY month
             ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_revenue
    FROM monthly
)
SELECT trends.*,
       round(100.0 * (revenue - previous_active_month_revenue) /
             nullif(previous_active_month_revenue, 0), 2) AS growth_pct
FROM trends;

-- R8: complex report, occupancy and revenue share within the zone.
-- Preaggregate tickets per session to avoid counting the same capacity repeatedly.
CREATE VIEW r_zone_efficiency AS
WITH per_session AS (
    SELECT s.id, s.attraction_id, s.capacity,
           count(t.id) FILTER (WHERE t.status <> 'CANCELLED') AS sold_count,
           coalesce(sum(t.amount) FILTER (WHERE t.status <> 'CANCELLED'),0) AS revenue
    FROM attraction_sessions s LEFT JOIN tickets t ON t.session_id = s.id
    WHERE s.status <> 'CANCELLED'
    GROUP BY s.id, s.attraction_id, s.capacity
), per_ride AS (
    SELECT a.id AS attraction_id, a.name AS attraction_name, a.zone_id,
           count(p.id) AS sessions_count, coalesce(sum(p.capacity),0) AS offered_seats,
           coalesce(sum(p.sold_count),0) AS sold_count, coalesce(sum(p.revenue),0) AS revenue
    FROM attractions a LEFT JOIN per_session p ON p.attraction_id = a.id
    GROUP BY a.id, a.name, a.zone_id
), metrics AS (
    SELECT per_ride.*, round(100.0 * sold_count / nullif(offered_seats,0),2) AS occupancy_pct,
           sum(revenue) OVER (PARTITION BY zone_id) AS zone_revenue,
           dense_rank() OVER (PARTITION BY zone_id ORDER BY revenue DESC) AS zone_rank
    FROM per_ride
)
SELECT metrics.*, round(100.0 * revenue / nullif(zone_revenue,0),2) AS zone_revenue_share_pct
FROM metrics;

-- R9: membership engagement; EXISTS checks use without multiplying visitors by purchases.
CREATE VIEW r_active_card_users AS
SELECT c.id AS card_id, c.visitor_id, v.full_name, c.discount_pct, c.balance
FROM membership_cards c JOIN visitors v ON v.id = c.visitor_id
WHERE c.active AND c.valid_until >= (CURRENT_TIMESTAMP AT TIME ZONE 'Europe/Moscow')::date
  AND EXISTS (SELECT 1 FROM tickets t WHERE t.card_id = c.id AND t.status <> 'CANCELLED');

-- R10: schedule for outlets (shops/restaurants/cafes/kiosks).
CREATE VIEW r_outlet_shifts AS
SELECT o.id AS outlet_id, o.name AS outlet_name, o.kind, z.name AS zone_name,
       sh.id AS shift_id, e.id AS employee_id, e.full_name, sh.starts_at, sh.ends_at
FROM outlets o JOIN zones z ON z.id = o.zone_id
LEFT JOIN shifts sh ON sh.outlet_id = o.id LEFT JOIN employees e ON e.id = sh.employee_id;

-- R11: physical snapshot for the dashboard. Current net ticket revenue allocated to sale day.
-- A refund removes the old sale from that sale day's net total after REFRESH.
CREATE MATERIALIZED VIEW mv_daily_revenue AS
SELECT (t.purchased_at AT TIME ZONE 'Europe/Moscow')::date AS sale_day,
       a.id AS attraction_id, a.zone_id, count(*) AS ticket_count,
       sum(t.amount) AS net_revenue,
       coalesce(sum(t.amount) FILTER (WHERE t.payment_method = 'CASH'), 0) AS cash_revenue,
       coalesce(sum(t.amount) FILTER (WHERE t.payment_method = 'CARD'), 0) AS card_revenue
FROM tickets t JOIN attraction_sessions s ON s.id = t.session_id
JOIN attractions a ON a.id = s.attraction_id
WHERE t.status <> 'CANCELLED'
GROUP BY 1, a.id, a.zone_id;
CREATE UNIQUE INDEX mv_daily_revenue_key ON mv_daily_revenue (sale_day, attraction_id);

CREATE FUNCTION refresh_daily_revenue() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, park, pg_temp AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY park.mv_daily_revenue;
END; $$;
COMMIT;

-- ===== sql/04_seed.sql =====
-- Run once on a clean schema. Deterministic business data, time-relative demonstration.
BEGIN;
SET LOCAL search_path = park, pg_catalog;
INSERT INTO zones(name,kind,description) VALUES
 ('Сказочный остров','CHILDREN','Семейные и детские аттракционы'),
 ('Адреналин','ADULT','Экстремальные аттракционы'),
 ('Гастрономическая аллея','FOOD','Рестораны, кафе и магазины');
INSERT INTO attractions(zone_id,name,base_price,min_age,capacity) VALUES
 (1,'Карусель',350,3,100),(1,'Мини-поезд',400,3,100),
 (1,'Колесо обозрения',650,5,100),(1,'Лабиринт',300,5,100),
 (2,'Американские горки',1200,12,100),(2,'Башня падения',1000,16,100),
 (2,'Автодром',700,10,100),(2,'Маятник',900,14,100),
 (2,'Ночной полёт',1500,18,30);
INSERT INTO ticket_types(code,name,price_factor,min_age,max_age,student_only,priority_access) VALUES
 ('CHILD','Детский',0.65,0,13,false,false),
 ('STUDENT','Студенческий',0.80,14,120,true,false),
 ('ADULT','Взрослый',1.00,14,120,false,false),
 ('VIP','VIP',1.50,0,120,false,true);
INSERT INTO visitors(full_name,birth_date,email,is_student)
SELECT (ARRAY['Анна','Михаил','Елена','Иван','Софья','Даниил','Мария','Алексей'])[1+(i%8)] || ' ' ||
       (ARRAY['Иваненко','Петров','Смирнова','Кузнецов','Орлова','Волков','Соколова','Лебедев'])[1+((i/8)%8)],
       (CURRENT_DATE - make_interval(years => 22+(i%28), days => i%300))::date,
       'visitor' || lpad(i::text,4,'0') || '@example.test', i%5=0
FROM generate_series(1,300) AS g(i) ORDER BY i;
INSERT INTO visitors(full_name,birth_date,email,is_student) VALUES
 ('Алиса Новикова',(CURRENT_DATE - interval '8 years')::date,'child@example.test',false),
 ('Павел Юдин',(CURRENT_DATE - interval '19 years')::date,'student@example.test',true),
 ('Лев Котов',(CURRENT_DATE - interval '30 years')::date,'new@example.test',false);
INSERT INTO employees(full_name,email,job_title,active)
SELECT (ARRAY['Ирина','Виктор','Олег','Татьяна','Ольга','Артём'])[1+i%6] || ' ' ||
       (ARRAY['Белов','Котова','Громов','Николаева','Морозов','Фёдорова'])[1+((i/6)%6)],
       'employee' || i || '@example.test',
       CASE WHEN i<=16 THEN 'Оператор аттракциона' WHEN i<=24 THEN 'Кассир' ELSE 'Сотрудник ресторана' END,
       i<>40
FROM generate_series(1,40) AS g(i) ORDER BY i;
INSERT INTO outlets(zone_id,name,kind) VALUES
 (3,'Бургерная у фонтана','RESTAURANT'),(3,'Кафе Сладкоежка','CAFE'),
 (3,'Лимонадная','KIOSK'),(3,'Сувениры парка','SHOP'),(1,'Игрушки','SHOP'),(2,'Фото на память','KIOSK');
-- Moscow calendar days. 80 sessions across 10 days, eight rides; one ride has no sales.
INSERT INTO attraction_sessions(attraction_id,starts_at,ends_at,capacity,status)
SELECT a.id, d.base + interval '12 hours', d.base + interval '13 hours', 30, 'SCHEDULED'
FROM attractions a CROSS JOIN (
    SELECT ((CURRENT_TIMESTAMP AT TIME ZONE 'Europe/Moscow')::date + i)::timestamp
              AT TIME ZONE 'Europe/Moscow' AS base
    FROM generate_series(-7,2) AS g(i)
) d WHERE a.id <= 8 ORDER BY d.base,a.id;
-- One separate future session on ride 9 with no purchases (outer-join example).
INSERT INTO attraction_sessions(attraction_id, starts_at, ends_at, capacity)
VALUES (9, (((CURRENT_TIMESTAMP AT TIME ZONE 'Europe/Moscow')::date+3)::timestamp AT TIME ZONE 'Europe/Moscow') + interval '12 hours',
          (((CURRENT_TIMESTAMP AT TIME ZONE 'Europe/Moscow')::date+3)::timestamp AT TIME ZONE 'Europe/Moscow') + interval '13 hours', 10);
-- Baseline: 1,280 sales with recorded past purchase time; triggers compute amounts and counters.
-- No direct card sales are backdated; historical cash tickets simulate previous transactions.
INSERT INTO tickets(session_id,visitor_id,ticket_type_id,payment_method,purchased_at)
SELECT s.id, 1 + ((s.id*31+k*7) % 300),
       CASE WHEN k%8=0 THEN 4 ELSE 3 END, 'CASH',
       least(s.starts_at - interval '2 hours' - (k%6)*interval '1 minute', clock_timestamp() - interval '1 minute')
FROM attraction_sessions s CROSS JOIN generate_series(1,16) g(k)
WHERE s.attraction_id<=8 ORDER BY s.id,k;
-- Historically cancelled sales have a cancellation time before start.
UPDATE tickets t SET status = 'CANCELLED', status_changed_at = least(s.starts_at-interval '30 minutes', clock_timestamp())
FROM attraction_sessions s WHERE s.id=t.session_id AND t.id%13=0;
-- Some past tickets used; remaining paid tickets are no-shows or unredeemed future tickets.
UPDATE tickets t SET status='USED',status_changed_at=s.starts_at+interval '10 minutes'
FROM attraction_sessions s WHERE s.id=t.session_id AND s.ends_at < clock_timestamp()
AND t.status='PAID' AND t.id%5<>0;
UPDATE attraction_sessions SET status='CLOSED' WHERE ends_at<clock_timestamp();
-- A new ride-1 session for member purchases, separate from the historical cash sample.
INSERT INTO attraction_sessions(attraction_id,starts_at,ends_at,capacity)
VALUES (1, (((CURRENT_TIMESTAMP AT TIME ZONE 'Europe/Moscow')::date+3)::timestamp AT TIME ZONE 'Europe/Moscow')+interval '12 hours',
           (((CURRENT_TIMESTAMP AT TIME ZONE 'Europe/Moscow')::date+3)::timestamp AT TIME ZONE 'Europe/Moscow')+interval '13 hours',30);
-- 30 cards, opening balance written only through the ledger.
DO $$
DECLARE i integer; s_id bigint;
BEGIN
    FOR i IN 1..30 LOOP
        PERFORM issue_card(i, (i%4)*5, (CURRENT_TIMESTAMP AT TIME ZONE 'Europe/Moscow')::date+365,
                           CASE WHEN i=30 THEN 0 ELSE 5000+i*100 END);
    END LOOP;
    FOR i IN 1..12 LOOP
        SELECT id INTO s_id FROM attraction_sessions WHERE attraction_id=1 AND starts_at>clock_timestamp()+interval '1 day' ORDER BY starts_at DESC LIMIT 1;
        PERFORM buy_ticket(s_id,i,3,'CARD',i);
    END LOOP;
    SELECT id INTO s_id FROM attraction_sessions WHERE attraction_id=2 AND starts_at>clock_timestamp()+interval '1 day' ORDER BY starts_at LIMIT 1;
    PERFORM buy_ticket(s_id,301,1,'CASH',NULL);
    PERFORM buy_ticket(s_id,302,2,'CASH',NULL);
END; $$;
-- Shift rosters across 4 days, with exactly one workplace per shift.
INSERT INTO shifts(employee_id,zone_id,attraction_id,outlet_id,starts_at,ends_at)
SELECT e.id,
       CASE WHEN e.id BETWEEN 17 AND 24 THEN 1+(e.id%3) END,
       CASE WHEN e.id<=16 THEN 1+(e.id%8) END,
       CASE WHEN e.id>=25 THEN 1+(e.id%6) END,
       d.base+interval '9 hours',d.base+interval '17 hours'
FROM employees e CROSS JOIN (
    SELECT ((CURRENT_TIMESTAMP AT TIME ZONE 'Europe/Moscow')::date+i)::timestamp AT TIME ZONE 'Europe/Moscow' AS base
    FROM generate_series(-1,2) g(i)
) d WHERE e.active ORDER BY e.id,d.base;
-- Demonstrate price history; already sold tickets keep their original price.
UPDATE attractions SET base_price=base_price+50 WHERE id=1;
REFRESH MATERIALIZED VIEW mv_daily_revenue;
COMMIT;

-- ===== sql/05_migration_outlet_description.sql =====
-- Incremental migration M001, applied after initial data is inserted.
-- Existing rows/keys are retained; old outlets receive a meaningful description.
BEGIN;
SET LOCAL search_path = park, pg_catalog;
ALTER TABLE outlets ADD COLUMN description text;
UPDATE outlets SET description=CASE kind
    WHEN 'SHOP' THEN 'Торговая точка на территории парка'
    WHEN 'RESTAURANT' THEN 'Ресторан для посетителей парка'
    WHEN 'CAFE' THEN 'Кафе и напитки'
    ELSE 'Киоск быстрого обслуживания' END;
ALTER TABLE outlets ALTER COLUMN description SET DEFAULT '';
ALTER TABLE outlets ALTER COLUMN description SET NOT NULL;
COMMIT;

-- ===== sql/06_indexes.sql =====
-- Separate from schema to measure real baseline and optimized plans.
BEGIN;
SET LOCAL search_path = park, pg_catalog;
CREATE INDEX tickets_visitor_history_idx ON tickets(visitor_id, purchased_at DESC, id DESC);
CREATE INDEX tickets_session_status_idx ON tickets(session_id, status, id);
CREATE INDEX tickets_net_sale_date_idx ON tickets(purchased_at) WHERE status <> 'CANCELLED';
CREATE INDEX tickets_card_idx ON tickets(card_id) WHERE card_id IS NOT NULL;
CREATE INDEX card_transactions_card_time_idx ON card_transactions(card_id, created_at DESC, id DESC);
CREATE INDEX sessions_attraction_start_idx ON attraction_sessions(attraction_id, starts_at);
CREATE INDEX shifts_attraction_time_idx ON shifts(attraction_id, starts_at, ends_at) WHERE attraction_id IS NOT NULL;
CREATE INDEX shifts_zone_time_idx ON shifts(zone_id, starts_at, ends_at) WHERE zone_id IS NOT NULL;
CREATE INDEX shifts_outlet_time_idx ON shifts(outlet_id, starts_at) WHERE outlet_id IS NOT NULL;
CREATE INDEX audit_entity_time_idx ON audit_log(entity_name, entity_id, changed_at DESC);
COMMIT;
ANALYZE park.tickets;
ANALYZE park.attraction_sessions;
ANALYZE park.card_transactions;
ANALYZE park.shifts;

-- ===== sql/07_grants.sql =====
-- The login role park_app must exist. init/00-init.sh provisions it from env.
BEGIN;
REVOKE ALL ON SCHEMA park FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA park FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA park FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA park FROM PUBLIC;
GRANT USAGE ON SCHEMA park TO park_app;
GRANT SELECT ON park.zones, park.attractions, park.ticket_types, park.visitors,
    park.membership_cards, park.employees, park.outlets, park.shifts,
    park.attraction_sessions, park.tickets, park.card_transactions TO park_app;
GRANT SELECT ON park.v_ticket_details, park.v_session_load,
    park.r_attraction_revenue, park.r_repeat_visitors, park.r_visitors_without_tickets,
    park.r_card_reconciliation, park.r_staff_coverage, park.r_monthly_ranking,
    park.r_zone_efficiency, park.r_active_card_users, park.r_outlet_shifts,
    park.mv_daily_revenue TO park_app;
-- Editable dictionaries and schedule. No direct writes to the balance, counters, tickets or ledger.
GRANT INSERT(name,kind,description), UPDATE(name,kind,description), DELETE ON park.zones TO park_app;
GRANT INSERT(zone_id,name,base_price,min_age,capacity,active), UPDATE(zone_id,name,base_price,min_age,capacity,active), DELETE ON park.attractions TO park_app;
GRANT INSERT(code,name,price_factor,min_age,max_age,student_only,priority_access), UPDATE(code,name,price_factor,min_age,max_age,student_only,priority_access), DELETE ON park.ticket_types TO park_app;
GRANT INSERT(full_name,birth_date,email,is_student), UPDATE(full_name,birth_date,email,is_student), DELETE ON park.visitors TO park_app;
GRANT INSERT(full_name,email,job_title,active), UPDATE(full_name,email,job_title,active), DELETE ON park.employees TO park_app;
GRANT INSERT(zone_id,name,kind,active,description), UPDATE(zone_id,name,kind,active,description), DELETE ON park.outlets TO park_app;
GRANT INSERT(employee_id,zone_id,attraction_id,outlet_id,starts_at,ends_at), UPDATE(employee_id,zone_id,attraction_id,outlet_id,starts_at,ends_at), DELETE ON park.shifts TO park_app;
GRANT INSERT(attraction_id,starts_at,ends_at,capacity,status), UPDATE(attraction_id,starts_at,ends_at,capacity,status), DELETE ON park.attraction_sessions TO park_app;
-- Identity-generated IDs do not require direct sequence privileges for INSERT.
GRANT EXECUTE ON FUNCTION park.issue_card(bigint,numeric,date,numeric),
    park.top_up_card(bigint,numeric), park.configure_card(bigint,numeric,boolean,date),
    park.buy_ticket(bigint,bigint,bigint,text,bigint), park.cancel_ticket(bigint),
    park.redeem_ticket(bigint), park.refresh_daily_revenue() TO park_app;
COMMIT;
