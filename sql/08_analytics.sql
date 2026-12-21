-- Read-only demonstration queries; actual SQL definitions are in 03_reports.sql.
SET search_path = park, pg_catalog;
-- 1. Upcoming availability (including empty sessions)
SELECT * FROM v_session_load WHERE starts_at > now() AND status='SCHEDULED' ORDER BY starts_at,session_id;
-- 2. Income by attraction; inactive/empty attraction included
SELECT * FROM r_attraction_revenue ORDER BY net_revenue DESC,attraction_id;
-- 3. Repeat customers
SELECT * FROM r_repeat_visitors ORDER BY total_spend DESC,visitor_id LIMIT 20;
-- 4. Potential marketing audience
SELECT * FROM r_visitors_without_tickets ORDER BY visitor_id LIMIT 20;
-- 5. Ledger reconciliation and low balance
SELECT * FROM r_card_reconciliation WHERE difference<>0 OR balance<500 ORDER BY difference DESC,card_id;
-- 6. Upcoming sessions without staff
SELECT * FROM r_staff_coverage WHERE needs_staff AND starts_at>now() AND status='SCHEDULED' ORDER BY starts_at,session_id;
-- 7. Complex monthly report with ranks, LAG and running total
SELECT * FROM r_monthly_ranking ORDER BY month DESC,revenue_rank,attraction_id;
-- 8. Complex zone report, capacity without duplicate counts
SELECT * FROM r_zone_efficiency ORDER BY zone_id,zone_rank,attraction_id;
-- 9. Engaged members
SELECT * FROM r_active_card_users ORDER BY card_id;
-- 10. Outlet schedule
SELECT * FROM r_outlet_shifts ORDER BY outlet_id,starts_at,shift_id;
-- 11. Materialized dashboard
SELECT * FROM mv_daily_revenue ORDER BY sale_day DESC,attraction_id;
-- Refresh (controlled function): SELECT refresh_daily_revenue();
-- 12. VIP queue for one session (priority snapshot, then time/id)
SELECT id, visitor_name, ticket_type, priority_access, purchased_at
FROM v_ticket_details WHERE session_id=1 AND status='PAID'
ORDER BY priority_access DESC,purchased_at,id;
