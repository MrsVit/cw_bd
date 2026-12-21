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
