"""Real EXPLAIN ANALYZE BUFFERS benchmark. Writes raw plans and computed comparison."""
import argparse, csv, json, statistics
from pathlib import Path
from datetime import timedelta
from scripts.admin import admin_connection, apply_file, create_database, initialize

QUERIES={
 'visitor_history':'''SELECT id,session_id,amount,status,purchased_at FROM park.tickets
 WHERE visitor_id=%s ORDER BY purchased_at DESC,id DESC LIMIT 50''',
 'session_manifest':'''SELECT t.id,v.full_name,t.amount FROM park.tickets t
 JOIN park.visitors v ON v.id=t.visitor_id WHERE t.session_id=%s AND t.status='PAID' ORDER BY t.id''',
 'weekly_revenue':'''SELECT (purchased_at AT TIME ZONE 'Europe/Moscow')::date AS day,
 count(*) AS sold,sum(amount) AS revenue FROM park.tickets
 WHERE purchased_at >= %s AND purchased_at < %s AND status <> 'CANCELLED' GROUP BY 1 ORDER BY 1''',
 'write_ticket':'''INSERT INTO park.tickets(session_id,visitor_id,ticket_type_id,payment_method)
 VALUES (%s,1,3,'CASH') RETURNING id'''
}

def plan_nodes(p):
    result=[p['Node Type']+((' ['+p['Index Name']+']') if 'Index Name' in p else '')]
    for child in p.get('Plans',[]): result.extend(plan_nodes(child))
    return result

def explain(conn, query, params, write=False):
    if write:
        # No permanent sales, counter/ledger/audit updates rolled back; sequences may advance.
        conn.execute('BEGIN')
    try:
        raw=conn.execute('EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) '+query,params).fetchone()[0]
        if isinstance(raw,str): raw=json.loads(raw)
        return raw[0]
    finally:
        if write: conn.execute('ROLLBACK')

def collect(conn, phase, params, runs, output):
    print(f'Benchmark phase {phase}',flush=True)
    results={}
    for key,query in QUERIES.items():
        write=(key=='write_ticket')
        explain(conn,query,params[key],write)  # warmup, not counted
        plans=[explain(conn,query,params[key],write) for _ in range(runs)]
        (output/f'{phase}_{key}.json').write_text(json.dumps(plans,ensure_ascii=False,indent=2,default=str),encoding='utf-8')
        nodes=sorted({n for p in plans for n in plan_nodes(p['Plan'])})
        results[key]={
            'execution_ms':statistics.median(p['Execution Time'] for p in plans),
            'planning_ms':statistics.median(p.get('Planning Time',0) for p in plans),
            'hit':statistics.median(p['Plan'].get('Shared Hit Blocks',0) for p in plans),
            'read':statistics.median(p['Plan'].get('Shared Read Blocks',0) for p in plans),
            'nodes':'; '.join(nodes),
            'rows':statistics.median(p['Plan'].get('Actual Rows',0) for p in plans),
        }
        print(key,results[key],flush=True)
    return results

def size(conn):
    return conn.execute("SELECT pg_indexes_size('park.tickets'::regclass),pg_total_relation_size('park.tickets'::regclass)").fetchone()

def run(args):
    if not 100000<=args.rows<=1000000 or not 3<=args.runs<=20: raise ValueError('rows 100000..1000000; runs 3..20')
    out=Path(args.output); out.mkdir(parents=True,exist_ok=True)
    create_database(args.database,reset=args.reset)
    initialize(args.database,with_indexes=False,with_grants=False)
    with admin_connection(args.database) as conn:
        conn.execute("SELECT set_config('park.benchmark_rows',%s,false)",(str(args.rows),))
        apply_file(conn,'10_benchmark_seed.sql')
        conn.execute('VACUUM (ANALYZE) park.tickets')
        conn.execute('ANALYZE')
        count=conn.execute('SELECT count(*) FROM park.tickets').fetchone()[0]
        if count<args.rows: raise RuntimeError('Not enough benchmark rows')
        # Workload parameters selected deterministically from the benchmark dataset.
        target=conn.execute("SELECT id FROM park.attraction_sessions WHERE starts_at < now()-interval '30 days' ORDER BY id DESC LIMIT 1").fetchone()[0]
        anchor=conn.execute("SELECT max(purchased_at) FROM park.tickets WHERE purchased_at < now()-interval '30 days'").fetchone()[0]
        future=conn.execute('SELECT id FROM park.attraction_sessions WHERE attraction_id=9 AND starts_at>now() ORDER BY id LIMIT 1').fetchone()[0]
        params={'visitor_history':(42,), 'session_manifest':(target,),
                'weekly_revenue':(anchor-timedelta(days=7),anchor+timedelta(seconds=1)), 'write_ticket':(future,)}
        before_size=size(conn)
        before=collect(conn,'before',params,args.runs,out)
        apply_file(conn,'06_indexes.sql')
        conn.execute('ANALYZE')
        after_size=size(conn)
        after=collect(conn,'after',params,args.runs,out)
        server=conn.execute('SELECT version()').fetchone()[0]
    rows=[]
    for key in QUERIES:
        b,a=before[key],after[key]
        ratio=b['execution_ms']/a['execution_ms'] if a['execution_ms'] else None
        rows.append(dict(query=key,before_ms=b['execution_ms'],after_ms=a['execution_ms'],speedup=round(ratio,3) if ratio else '',
            before_planning_ms=b['planning_ms'],after_planning_ms=a['planning_ms'],before_hit=b['hit'],after_hit=a['hit'],
            before_read=b['read'],after_read=a['read'],before_rows=b['rows'],after_rows=a['rows'],before_plan=b['nodes'],after_plan=a['nodes']))
    with (out/'comparison.csv').open('w',encoding='utf-8-sig',newline='') as f:
        writer=csv.DictWriter(f,fieldnames=rows[0].keys()); writer.writeheader(); writer.writerows(rows)
    lines=['# Фактические измерения PostgreSQL',f'Сервер: {server}',f'Билетов в БД: {count}; добавлено: {args.rows}; повторов: {args.runs} (медиана, после прогрева).',
           f'Размер индексов tickets: {before_size[0]} → {after_size[0]} байт; общий размер: {before_size[1]} → {after_size[1]} байт.',
           '', '| Запрос | До, мс | После, мс | До/после | Hit до/после | Read до/после |', '|---|---:|---:|---:|---:|---:|']
    for r in rows:
        lines.append(f"| {r['query']} | {r['before_ms']:.3f} | {r['after_ms']:.3f} | {r['speedup']} | {r['before_hit']}/{r['after_hit']} | {r['before_read']}/{r['after_read']} |")
    lines.extend(['','## Наблюдаемые планы'])
    for r in rows:
        lines.extend([f"### {r['query']}",f"До: {r['before_plan']}",f"После: {r['after_plan']}",
            ('Медиана уменьшилась.' if r['after_ms']<r['before_ms'] else 'Ускорения не наблюдается; сравните реальные объёмы чтения, избирательность, стоимость записи и разброс повторов.'), ''])
    lines.extend(['write_ticket измеряет INSERT с триггерами и ROLLBACK; запись требует обслуживания дополнительных индексов. Последовательности могут продвинуться. ',
                  'Не сравнивайте эти цифры с другой машиной как абсолютную гарантию. Полные планы и времена всех повторов сохранены в JSON. Буферы root-плана не суммируются с дочерними.'])
    (out/'comparison.md').write_text('\n'.join(lines)+'\n',encoding='utf-8')
    (out/'metadata.json').write_text(json.dumps(dict(server=server,ticket_count=count,added=args.rows,runs=args.runs,params=params,before_size=before_size,after_size=after_size),default=str,indent=2),encoding='utf-8')
    print('Results written to',out,flush=True)
if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rows',type=int,default=100000); parser.add_argument('--runs',type=int,default=5)
    parser.add_argument('--database',default='park_benchmark'); parser.add_argument('--reset',action='store_true')
    parser.add_argument('--output',default='/results/benchmark')
    run(parser.parse_args())
