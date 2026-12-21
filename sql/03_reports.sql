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
