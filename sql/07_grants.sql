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
