BEGIN;
SET LOCAL search_path = park, pg_catalog;
LOCK TABLE outlets IN ACCESS EXCLUSIVE MODE;  #,kjrbhjdrf nf,kbws xnj,s bcrk.xbnm gfhfkktkmyjt j,hfotybt r ytq
CREATE TEMP TABLE outlets_before_m001 ON COMMIT DROP AS
SELECT id, zone_id, name, kind, active FROM outlets;
ALTER TABLE outlets ADD COLUMN description text;
UPDATE outlets SET description=CASE kind
    WHEN 'SHOP' THEN 'Торговая точка на территории парка'
    WHEN 'RESTAURANT' THEN 'Ресторан для посетителей парка'
    WHEN 'CAFE' THEN 'Кафе и напитки'
    ELSE 'Киоск быстрого обслуживания' END;
ALTER TABLE outlets ALTER COLUMN description SET DEFAULT '';
ALTER TABLE outlets ALTER COLUMN description SET NOT NULL;
DO $$
BEGIN
    IF EXISTS (SELECT id, zone_id, name, kind, active FROM pg_temp.outlets_before_m001
               EXCEPT SELECT id, zone_id, name, kind, active FROM outlets)
       OR EXISTS (SELECT id, zone_id, name, kind, active FROM outlets
                  EXCEPT SELECT id, zone_id, name, kind, active FROM pg_temp.outlets_before_m001)
       OR EXISTS (SELECT 1 FROM outlets WHERE description IS NULL OR btrim(description) = '') THEN
        RAISE EXCEPTION 'M001: проверка сохранности данных не пройдена';
    END IF;
    RAISE NOTICE 'M001: сохранены все исходные строки outlets (%); описания заполнены',
        (SELECT count(*) FROM pg_temp.outlets_before_m001);
END; $$;
COMMIT;
