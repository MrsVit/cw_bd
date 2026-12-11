BEGIN;
SET LOCAL search_path=park,pg_catalog;
DO $$ BEGIN
 IF current_database() NOT LIKE 'park_bench%' THEN RAISE EXCEPTION 'Use a separate park_bench database'; END IF;
 IF current_setting('park.benchmark_rows')::integer NOT BETWEEN 100000 AND 1000000 THEN
    RAISE EXCEPTION 'benchmark_rows must be in [100000,1000000]'; END IF;
END $$;
CREATE TEMP TABLE bench_session_map (id bigint PRIMARY KEY, starts_at timestamptz NOT NULL, batch_no bigint UNIQUE NOT NULL) ON COMMIT DROP;
WITH inserted AS (
    INSERT INTO attraction_sessions(attraction_id,starts_at,ends_at,capacity)
    SELECT 1+(i%8),
           date_trunc('day',now())-interval '60 days'-i*interval '3 hours',
           date_trunc('day',now())-interval '60 days'-i*interval '3 hours'+interval '1 hour',
           100
    FROM generate_series(1,(current_setting('park.benchmark_rows')::integer+99)/100) g(i)
    RETURNING id,starts_at
)
INSERT INTO bench_session_map(id,starts_at,batch_no)
SELECT id,starts_at,row_number() OVER (ORDER BY starts_at DESC) AS batch_no FROM inserted;
INSERT INTO tickets(session_id,visitor_id,ticket_type_id,payment_method,purchased_at)
SELECT m.id, 1+((m.batch_no*31+((g.i-1)%100)*7)%300), CASE WHEN g.i%10=0 THEN 4 ELSE 3 END,
       'CASH',m.starts_at-interval '2 hours'-(g.i%80)*interval '1 minute'
FROM generate_series(1,current_setting('park.benchmark_rows')::integer) g(i)
JOIN bench_session_map m ON m.batch_no=1+(g.i-1)/100
ORDER BY g.i;
UPDATE tickets t SET status='USED',status_changed_at=s.starts_at+interval '20 minutes'
FROM attraction_sessions s JOIN bench_session_map m ON m.id=s.id
WHERE t.session_id=s.id AND t.id%4<>0;
UPDATE attraction_sessions s SET status='CLOSED' FROM bench_session_map m WHERE s.id=m.id;
COMMIT;
ANALYZE park.tickets;
ANALYZE park.attraction_sessions;
