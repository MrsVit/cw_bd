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
