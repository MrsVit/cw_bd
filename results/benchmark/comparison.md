# Фактические измерения PostgreSQL
Сервер: PostgreSQL 16.13 (Debian 16.13-1.pgdg13+1) on x86_64-pc-linux-gnu, compiled by gcc (Debian 14.2.0-19) 14.2.0, 64-bit
Билетов в БД: 101294; добавлено: 100000; повторов: 5 (медиана, после прогрева).
Размер индексов tickets: 11132928 → 21602304 байт; общий размер: 31809536 → 42278912 байт.

| Запрос | До, мс | После, мс | До/после | Hit до/после | Read до/после |
|---|---:|---:|---:|---:|---:|
| visitor_history | 7.930 | 0.062 | 127.903 | 2519/53 | 0/0 |
| session_manifest | 1.176 | 0.117 | 10.051 | 1013/10 | 0/0 |
| weekly_revenue | 15.983 | 5.154 | 3.101 | 2519/160 | 0/0 |
| write_ticket | 0.703 | 0.632 | 1.112 | 24/32 | 0/0 |

## Наблюдаемые планы
### visitor_history
До: Limit; Seq Scan; Sort
После: Index Scan [tickets_visitor_history_idx]; Limit
Медиана уменьшилась.

### session_manifest
До: Index Scan [tickets_live_visitor_session_uk]; Nested Loop; Seq Scan; Sort
После: Hash; Hash Join; Index Scan [tickets_session_status_idx]; Seq Scan; Sort
Медиана уменьшилась.

### weekly_revenue
До: Aggregate; Seq Scan; Sort
После: Aggregate; Bitmap Heap Scan; Bitmap Index Scan [tickets_net_sale_date_idx]; Sort
Медиана уменьшилась.

### write_ticket
До: ModifyTable; Result
После: ModifyTable; Result
Медиана уменьшилась.

write_ticket измеряет INSERT с триггерами и ROLLBACK; запись требует обслуживания дополнительных индексов. Последовательности могут продвинуться. 
Не сравнивайте эти цифры с другой машиной как абсолютную гарантию. Полные планы и времена всех повторов сохранены в JSON. Буферы root-плана не суммируются с дочерними.
