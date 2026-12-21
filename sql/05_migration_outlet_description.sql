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
