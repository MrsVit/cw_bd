-- Automated control-data checks; run as the schema owner. All fixture data is rolled back.
BEGIN;
SET LOCAL search_path = park, pg_catalog;
DO $$
DECLARE
    z bigint; a bigint; v bigint; v2 bigint; v3 bigint; s bigint; typ bigint; emp bigint;
    c membership_cards%ROWTYPE; t tickets%ROWTYPE; ct tickets%ROWTYPE;
    start_at timestamptz := clock_timestamp()+interval '10 days';
    failed boolean; n integer; x numeric; previous_audit bigint; cancelled_id bigint;
BEGIN
    IF (SELECT count(*) FROM information_schema.tables WHERE table_schema='park' AND table_type='BASE TABLE') <> 12 THEN
        RAISE EXCEPTION 'Expected 12 persistent base tables';
    END IF;
    IF (SELECT count(*) FROM tickets) < 1000 THEN RAISE EXCEPTION 'Seed does not meet minimum volume'; END IF;
    INSERT INTO zones(name,kind) VALUES ('Контрольная зона '||gen_random_uuid(),'CHILDREN') RETURNING id INTO z;
    INSERT INTO attractions(zone_id,name,base_price,min_age,capacity)
    VALUES (z,'Контрольный аттракцион',1000,5,2) RETURNING id INTO a;
    INSERT INTO visitors(full_name,birth_date,email) VALUES ('Контрольный взрослый',DATE '1990-01-01',gen_random_uuid()||'@example.test') RETURNING id INTO v;
    INSERT INTO visitors(full_name,birth_date,email) VALUES ('Контрольный второй взрослый',DATE '1995-01-01',gen_random_uuid()||'@example.test') RETURNING id INTO v2;
    INSERT INTO visitors(full_name,birth_date,email) VALUES ('Контрольный третий взрослый',DATE '1994-01-01',gen_random_uuid()||'@example.test') RETURNING id INTO v3;
    SELECT id INTO typ FROM ticket_types WHERE code='ADULT';
    INSERT INTO attraction_sessions(attraction_id,starts_at,ends_at,capacity)
    VALUES (a,start_at,start_at+interval '1 hour',2) RETURNING id INTO s;
    c := issue_card(v,10,(clock_timestamp() AT TIME ZONE 'Europe/Moscow')::date+100,100);
    IF c.balance <> 100 THEN RAISE EXCEPTION 'Card issuance failed'; END IF;
    SELECT count(*) INTO previous_audit FROM audit_log WHERE entity_name='tickets';

    -- Failure happens AFTER the seat increment and ticket insertion, in ledger trigger.
    -- EXCEPTION block is a subtransaction: counter, ticket, audit and ledger must all roll back.
    failed:=false;
    BEGIN PERFORM buy_ticket(s,v,typ,'CARD',c.id);
    EXCEPTION WHEN raise_exception THEN failed:=true; END;
    IF NOT failed THEN RAISE EXCEPTION 'Insufficient funds should fail'; END IF;
    SELECT booked_count INTO n FROM attraction_sessions WHERE id=s;
    IF n<>0 OR EXISTS (SELECT 1 FROM tickets WHERE session_id=s)
       OR (SELECT count(*) FROM audit_log WHERE entity_name='tickets')<>previous_audit
       OR (SELECT count(*) FROM card_transactions WHERE card_id=c.id)<>1
       OR (SELECT balance FROM membership_cards WHERE id=c.id)<>100 THEN
        RAISE EXCEPTION 'Partial transaction survived failure';
    END IF;

    c := top_up_card(c.id,900);
    t := buy_ticket(s,v,typ,'CARD',c.id);
    IF t.amount<>900 OR (SELECT balance FROM membership_cards WHERE id=c.id)<>100 THEN RAISE EXCEPTION 'Card sale price or balance wrong'; END IF;
    t := cancel_ticket(t.id); cancelled_id:=t.id;
    IF t.status<>'CANCELLED' OR (SELECT balance FROM membership_cards WHERE id=c.id)<>1000
       OR (SELECT booked_count FROM attraction_sessions WHERE id=s)<>0 THEN RAISE EXCEPTION 'Refund failed'; END IF;
    failed:=false;
    BEGIN PERFORM cancel_ticket(cancelled_id); EXCEPTION WHEN raise_exception THEN failed:=true; END;
    IF NOT failed THEN RAISE EXCEPTION 'Double refund allowed'; END IF;

    ct := buy_ticket(s,v2,typ,'CASH',NULL);
    failed:=false;
    BEGIN PERFORM buy_ticket(s,v2,typ,'CASH',NULL); EXCEPTION WHEN unique_violation THEN failed:=true; END;
    IF NOT failed THEN RAISE EXCEPTION 'Duplicate ticket allowed'; END IF;
    IF (SELECT booked_count FROM attraction_sessions WHERE id=s)<>1 THEN RAISE EXCEPTION 'Duplicate ticket consumed a seat'; END IF;
    t := buy_ticket(s,v,typ,'CARD',c.id);
    failed:=false;
    BEGIN PERFORM buy_ticket(s,v3,typ,'CASH',NULL); EXCEPTION WHEN raise_exception THEN failed:=true; END;
    IF NOT failed THEN RAISE EXCEPTION 'Oversale allowed'; END IF;

    UPDATE attractions SET base_price=1200 WHERE id=a;
    IF (SELECT amount FROM tickets WHERE id=t.id)<>900 OR (SELECT amount FROM tickets WHERE id=ct.id)<>1000 THEN
        RAISE EXCEPTION 'Historical amount changed after price update';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM audit_log WHERE entity_name='attractions' AND entity_id=a AND operation='UPDATE'
                   AND (old_data->>'base_price')::numeric=1000 AND (new_data->>'base_price')::numeric=1200)
       OR NOT EXISTS (SELECT 1 FROM audit_log WHERE entity_name='tickets' AND entity_id=cancelled_id AND operation='UPDATE') THEN
        RAISE EXCEPTION 'Missing audit history';
    END IF;

    -- Four reports with predetermined expected results.
    IF NOT EXISTS (SELECT 1 FROM v_session_load WHERE session_id=s AND booked_count=2 AND free_seats=0 AND occupancy_pct=100) THEN
        RAISE EXCEPTION 'R1 wrong'; END IF;
    IF NOT EXISTS (SELECT 1 FROM r_attraction_revenue WHERE attraction_id=a AND sold_count=2 AND cancelled_count=1 AND net_revenue=1900 AND cash_revenue=1000 AND card_revenue=900) THEN
        RAISE EXCEPTION 'R2 wrong'; END IF;
    IF EXISTS (SELECT 1 FROM r_repeat_visitors WHERE visitor_id=v) THEN
        RAISE EXCEPTION 'R3 wrong'; END IF;
    IF NOT EXISTS (SELECT 1 FROM r_card_reconciliation WHERE card_id=c.id AND ledger_balance=100 AND balance=100 AND difference=0) THEN
        RAISE EXCEPTION 'R5 wrong'; END IF;
    IF NOT EXISTS (SELECT 1 FROM r_zone_efficiency WHERE attraction_id=a AND offered_seats=2 AND sold_count=2 AND occupancy_pct=100 AND zone_revenue_share_pct=100) THEN
        RAISE EXCEPTION 'R8 wrong'; END IF;
    IF NOT EXISTS (SELECT 1 FROM r_visitors_without_tickets WHERE visitor_id=v3) THEN RAISE EXCEPTION 'R4 wrong'; END IF;

    INSERT INTO employees(full_name,email,job_title) VALUES ('Контрольный оператор',gen_random_uuid()||'@example.test','Оператор') RETURNING id INTO emp;
    INSERT INTO shifts(employee_id,attraction_id,starts_at,ends_at) VALUES (emp,a,start_at,start_at+interval '2 hours');
    failed:=false;
    BEGIN INSERT INTO shifts(employee_id,zone_id,starts_at,ends_at) VALUES (emp,z,start_at+interval '1 hour',start_at+interval '3 hours');
    EXCEPTION WHEN exclusion_violation THEN failed:=true; END;
    IF NOT failed THEN RAISE EXCEPTION 'Overlapping shift allowed'; END IF;
    IF NOT EXISTS (SELECT 1 FROM r_staff_coverage WHERE session_id=s AND staff_count=1 AND NOT needs_staff) THEN RAISE EXCEPTION 'Staff coverage wrong'; END IF;
    failed:=false;
    BEGIN INSERT INTO attraction_sessions(attraction_id,starts_at,ends_at,capacity) VALUES (a,start_at+interval '20 minutes',start_at+interval '2 hours',2);
    EXCEPTION WHEN exclusion_violation THEN failed:=true; END;
    IF NOT failed THEN RAISE EXCEPTION 'Overlapping session allowed'; END IF;
    failed:=false;
    BEGIN UPDATE card_transactions SET delta=1 WHERE card_id=c.id;
    EXCEPTION WHEN raise_exception THEN failed:=true; END;
    IF NOT failed THEN RAISE EXCEPTION 'Ledger modification allowed'; END IF;
    RAISE NOTICE 'SQL control checks passed (schema, business rules, rollback, audit, reports, shifts)';
END; $$;
ROLLBACK;
