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
    IF TG_OP = 'UPDATE' THEN
        IF NEW.zone_id <> OLD.zone_id AND EXISTS (
            SELECT 1 FROM attraction_sessions WHERE attraction_id = OLD.id
        ) THEN
            RAISE EXCEPTION 'Нельзя переносить аттракцион с существующими сеансами' USING ERRCODE = 'P0001';
        END IF;
        IF NEW.capacity < OLD.capacity AND EXISTS (
            SELECT 1 FROM attraction_sessions WHERE attraction_id = OLD.id
                AND ends_at > clock_timestamp() AND status <> 'CANCELLED' AND capacity > NEW.capacity  #канселед вместо завплан
        ) THEN
            RAISE EXCEPTION 'Вместимость меньше вместимости незавершённого сеанса' USING ERRCODE = 'P0001';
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
        IF OLD.status IN ('CANCELLED','CLOSED') AND NEW.status <> OLD.status THEN #lj,fdktyj rkjecl
            RAISE EXCEPTION 'Завершённый или отменённый сеанс нельзя возобновить' USING ERRCODE = 'P0001';
        END IF;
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

CREATE FUNCTION guard_employee() RETURNS trigger LANGUAGE plpgsql #не было. Чтобы не деактивировать сотрудника с текущими или будущими сменами
SET search_path = pg_catalog, park, pg_temp AS $$
BEGIN
    IF OLD.active AND NOT NEW.active AND EXISTS (
        SELECT 1 FROM shifts WHERE employee_id = OLD.id AND ends_at > clock_timestamp()
    ) THEN
        RAISE EXCEPTION 'Сначала отмените или переназначьте незавершённые смены' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END; $$;
CREATE TRIGGER employees_guard BEFORE UPDATE OF active ON employees
FOR EACH ROW EXECUTE FUNCTION guard_employee();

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
        IF NEW.status_changed_at < s.starts_at OR NEW.status_changed_at >= s.ends_at OR s.status <> 'SCHEDULED' THEN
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
    PERFORM id FROM attraction_sessions WHERE id=p_session_id FOR UPDATE;
    PERFORM a.id FROM attractions a JOIN attraction_sessions s ON s.attraction_id=a.id
        WHERE s.id=p_session_id FOR SHARE OF a;
    PERFORM id FROM visitors WHERE id=p_visitor_id FOR SHARE;
    PERFORM id FROM ticket_types WHERE id=p_type_id FOR SHARE;
    IF p_method = 'CARD' THEN
        PERFORM id FROM membership_cards WHERE id=p_card_id FOR UPDATE;
    END IF;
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
