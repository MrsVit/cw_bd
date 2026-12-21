"""Integration checks against a real fresh PostgreSQL DB. Use scripts.run_tests."""
import os
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone, timedelta, date
from decimal import Decimal
from threading import Barrier
import pytest

# Safety: do not run the integration suite against the regular park DB.
if not os.environ.get('DB_NAME','').startswith('park_test_'):
    pytest.skip('Use python -m scripts.run_tests to create an isolated PostgreSQL DB',allow_module_level=True)

import psycopg
from fastapi.testclient import TestClient
from app.main import app
from app import db
from scripts.admin import admin_connection

client=TestClient(app)


def unique(): return uuid.uuid4().hex[:12]
def post(path,payload,expected=201):
    r=client.post(path,json=payload)
    assert r.status_code==expected,(path,r.status_code,r.text)
    return r.json()
def get(path,params=None):
    r=client.get(path,params=params); assert r.status_code==200,r.text; return r.json()
def person(student=False,birth='1990-01-01'):
    return post('/visitors',dict(full_name='Тест '+unique(),birth_date=birth,email=unique()+'@example.test',is_student=student))
def ride_fixture(capacity=2,price='1000',min_age=5):
    z=post('/zones',dict(name='Тест-зона '+unique(),kind='CHILDREN'))
    a=post('/attractions',dict(zone_id=z['id'],name='Тест-аттракцион '+unique(),base_price=price,capacity=capacity,min_age=min_age))
    start=datetime.now(timezone.utc)+timedelta(days=10)
    s=post('/sessions',dict(attraction_id=a['id'],starts_at=start.isoformat(),ends_at=(start+timedelta(hours=1)).isoformat(),capacity=capacity))
    return z,a,s

def type_id(code='ADULT'):
    return get('/ticket-types',{'filter_by':'code','filter_value':code})[0]['id']

def purchase(s,v,typ,method='CASH',card_id=None):
    return dict(session_id=s['id'],visitor_id=v['id'],ticket_type_id=typ,payment_method=method,card_id=card_id)

def test_openapi_and_health():
    assert get('/health')['status']=='ok'
    doc=get('/openapi.json')
    for path in ['/zones','/attractions','/visitors','/employees','/outlets','/shifts','/sessions','/tickets','/cards','/reports/zone-efficiency']:
        assert path in doc['paths']
    assert 'post' in doc['paths']['/tickets'] and 'requestBody' in doc['paths']['/tickets']['post']
    assert client.get('/docs').status_code==200


def test_catalog_crud_filter_pagination_and_fk():
    token=unique(); z=post('/zones',dict(name='Зона '+token,kind='FOOD'))
    zid=z['id']; assert get(f'/zones/{zid}')['name']==z['name']
    r=client.put(f'/zones/{zid}',json=dict(name='Обновлена '+token,kind='FOOD',description='Тест'))
    assert r.status_code==200,r.text
    rows=get('/zones',dict(q=token,filter_by='kind',filter_value='FOOD',sort_by='name',limit=1,offset=0))
    assert len(rows)==1 and rows[0]['id']==zid
    assert get('/zones',dict(q=token,limit=1,offset=1))==[]
    assert client.get('/zones',params={'sort_by':'id; DROP TABLE park.zones'}).status_code==422
    assert client.get('/attractions',params={'filter_by':'zone_id','filter_value':'invalid'}).status_code==422
    outlet=post('/outlets',dict(zone_id=zid,name='Кафе '+token,kind='CAFE',description='Миграция работает'))
    assert client.delete(f'/zones/{zid}').status_code==409
    assert client.delete(f'/outlets/{outlet["id"]}').status_code==204
    assert client.delete(f'/zones/{zid}').status_code==204
    assert client.get(f'/zones/{zid}').status_code==404


def test_batch_validation_and_atomic_conflict():
    old=person(); email=unique()+'@example.test'
    batch={'visitors':[dict(full_name='Новый',birth_date='1995-01-01',email=email,is_student=False),
        dict(full_name='Дубликат',birth_date='1995-01-01',email=old['email'],is_student=False)]}
    r=client.post('/visitors/batch',json=batch)
    assert r.status_code==409,r.text
    assert get('/visitors',{'filter_by':'email','filter_value':email})==[]
    batch['visitors'][1]['email']=unique()+'@example.test'
    assert post('/visitors/batch',batch)['inserted']==2
    batch['visitors'][1]['email']=email
    assert client.post('/visitors/batch',json=batch).status_code==422


def test_card_sale_refund_atomicity_and_reports():
    z,a,s=ride_fixture(); v=person(); adult=type_id()
    c=post('/cards',dict(visitor_id=v['id'],discount_pct='10',valid_until=(date.today()+timedelta(days=365)).isoformat(),initial_amount='100'))
    cid=c['id']; assert Decimal(c['balance'])==100
    payload=purchase(s,v,adult,'CARD',cid)
    # The DB has already incremented the seat counter when the ledger trigger rejects this purchase.
    r=client.post('/tickets',json=payload)
    assert r.status_code==409 and r.json()['code']=='P0001',r.text
    assert get(f'/sessions/{s["id"]}')['booked_count']==0
    assert get('/tickets',{'filter_by':'session_id','filter_value':s['id']})==[]
    assert len(get(f'/cards/{cid}/transactions'))==1
    assert Decimal(get(f'/cards/{cid}')['balance'])==100
    assert Decimal(post(f'/cards/{cid}/top-ups',{'amount':'900'})['balance'])==1000
    t=post('/tickets',payload); tid=t['id']; assert Decimal(t['amount'])==900
    assert Decimal(get(f'/cards/{cid}')['balance'])==100
    assert get(f'/sessions/{s["id"]}')['booked_count']==1
    cancelled=post(f'/tickets/{tid}/cancel',None,200)
    assert cancelled['status']=='CANCELLED' and Decimal(get(f'/cards/{cid}')['balance'])==1000
    assert client.post(f'/tickets/{tid}/cancel').status_code==409
    assert get(f'/sessions/{s["id"]}')['booked_count']==0
    # Different visitors, two active tickets; cancellation remains a historical record.
    t_cash=post('/tickets',purchase(s,person(),adult))
    t_card=post('/tickets',payload)
    assert client.post('/tickets',json=purchase(s,person(),adult)).status_code==409
    assert Decimal(t_cash['amount'])==1000 and Decimal(t_card['amount'])==900
    # Change current catalog price, historical sale still costs 900.
    new_a={k:v for k,v in a.items() if k!='id'}; new_a['base_price']='1200'
    assert client.put(f'/attractions/{a["id"]}',json=new_a).status_code==200
    assert Decimal(get(f'/tickets/{t_card["id"]}')['amount'])==900
    load=get('/reports/session-load',{'filter_by':'session_id','filter_value':s['id']})[0]
    revenue=get('/reports/attraction-revenue',{'filter_by':'attraction_id','filter_value':a['id']})[0]
    ledger=get('/reports/card-reconciliation',{'filter_by':'card_id','filter_value':cid})[0]
    efficiency=get('/reports/zone-efficiency',{'filter_by':'attraction_id','filter_value':a['id']})[0]
    assert load['free_seats']==0 and Decimal(load['occupancy_pct'])==100
    assert revenue['sold_count']==2 and revenue['cancelled_count']==1 and Decimal(revenue['net_revenue'])==1900
    assert Decimal(ledger['difference'])==0 and Decimal(ledger['balance'])==100
    assert efficiency['offered_seats']==2 and Decimal(efficiency['zone_revenue_share_pct'])==100
    assert client.post('/reports/daily-revenue/refresh').status_code==200
    mv=get('/reports/daily-revenue',{'filter_by':'attraction_id','filter_value':a['id']})
    assert sum(Decimal(row['net_revenue']) for row in mv)==1900


def test_age_card_ownership_and_staff_overlap():
    z,a,s=ride_fixture(min_age=16); child=person(birth=(date.today().replace(year=date.today().year-8)).isoformat()); adult=person()
    assert client.post('/tickets',json=purchase(s,child,type_id('CHILD'))).status_code==422
    assert client.post('/tickets',json=purchase(s,adult,type_id('STUDENT'))).status_code==422
    c=post('/cards',dict(visitor_id=adult['id'],discount_pct='5',valid_until=(date.today()+timedelta(days=90)).isoformat(),initial_amount='2000'))
    assert client.post('/tickets',json=purchase(s,person(),type_id(),'CARD',c['id'])).status_code==422
    e=post('/employees',dict(full_name='Оператор '+unique(),email=unique()+'@example.test',job_title='Оператор'))
    sh=dict(employee_id=e['id'],attraction_id=a['id'],starts_at=s['starts_at'],ends_at=s['ends_at'])
    post('/shifts',sh)
    assert client.post('/shifts',json=sh).status_code==409
    assert client.post('/shifts',json=dict(sh,zone_id=z['id'])).status_code==422
    assert client.post('/sessions',json=dict(attraction_id=a['id'],starts_at=s['starts_at'],ends_at=s['ends_at'],capacity=1)).status_code==409
    coverage=get('/reports/staff-coverage',{'filter_by':'session_id','filter_value':s['id']})[0]
    assert coverage['staff_count']==1 and not coverage['needs_staff']


def concurrent_purchases(payloads):
    barrier=Barrier(len(payloads))
    def worker(p):
        pid=None
        try:
            with db.connection() as conn:
                pid=conn.execute('SELECT pg_backend_pid() AS pid').fetchone()['pid']
                barrier.wait(timeout=10)
                t=conn.execute('SELECT * FROM park.buy_ticket(%s,%s,%s,%s,%s)',
                    (p['session_id'],p['visitor_id'],p['ticket_type_id'],p['payment_method'],p['card_id'])).fetchone()
            return ('ok',pid,t['id'])
        except psycopg.Error as exc:
            return (exc.sqlstate,pid,None)
    with ThreadPoolExecutor(max_workers=len(payloads)) as pool: return list(pool.map(worker,payloads))


def test_two_connections_compete_for_last_seat():
    _,a,s=ride_fixture(capacity=1)
    p=[purchase(s,person(),type_id()) for _ in range(2)]
    result=concurrent_purchases(p)
    assert len({r[1] for r in result})==2,result
    assert sorted(r[0] for r in result)==['P0001','ok'],result
    assert get(f'/sessions/{s["id"]}')['booked_count']==1
    assert len(get('/tickets',{'filter_by':'session_id','filter_value':s['id']}))==1
    print('Last-seat race, independent backend PIDs:',result)


def test_two_connections_compete_for_same_card_balance():
    _,_,s1=ride_fixture(capacity=2); _,_,s2=ride_fixture(capacity=2)
    v=person(); c=post('/cards',dict(visitor_id=v['id'],discount_pct='0',valid_until=(date.today()+timedelta(days=90)).isoformat(),initial_amount='1000'))
    result=concurrent_purchases([purchase(s1,v,type_id(),'CARD',c['id']),purchase(s2,v,type_id(),'CARD',c['id'])])
    assert len({r[1] for r in result})==2 and sorted(r[0] for r in result)==['P0001','ok'],result
    assert Decimal(get(f'/cards/{c["id"]}')['balance'])==0
    assert sum(get(f'/sessions/{s["id"]}')['booked_count'] for s in (s1,s2))==1
    assert len(get(f'/cards/{c["id"]}/transactions'))==2
    print('Balance race, independent backend PIDs:',result)


def test_lock_timeout_conflict_and_rollback():
    _,_,s=ride_fixture(); v=person(); typ=type_id()
    with db.connection() as holder:
        holder.execute('SELECT id FROM park.attraction_sessions WHERE id=%s FOR UPDATE',(s['id'],))
        with pytest.raises(psycopg.Error) as err:
            with db.connection() as other:
                other.execute("SET LOCAL lock_timeout='200ms'")
                other.execute('SELECT * FROM park.buy_ticket(%s,%s,%s,\'CASH\',NULL)',(s['id'],v['id'],typ))
        assert err.value.sqlstate=='55P03'
    assert get(f'/sessions/{s["id"]}')['booked_count']==0
    assert len(get('/tickets',{'filter_by':'session_id','filter_value':s['id']}))==0
    # Retry only after the conflicting transaction was rolled back and lock released.
    assert post('/tickets',purchase(s,v,typ))['status']=='PAID'


def test_least_privilege_and_audit():
    _,a,s=ride_fixture(); v=person(); t=post('/tickets',purchase(s,v,type_id()))
    assert post(f'/tickets/{t["id"]}/cancel',None,200)['status']=='CANCELLED'
    for stmt in ('UPDATE park.membership_cards SET balance=100',
                 'UPDATE park.attraction_sessions SET booked_count=0',
                 'DELETE FROM park.tickets','INSERT INTO park.card_transactions(card_id,kind,delta) VALUES (1,\'TOPUP\',10)',
                 'SELECT * FROM park.audit_log'):
        with pytest.raises(psycopg.Error) as err:
            with db.connection() as conn: conn.execute(stmt)
        assert err.value.sqlstate=='42501',stmt
    with admin_connection(os.environ['DB_NAME']) as conn:
        assert conn.execute("SELECT count(*) FROM park.audit_log WHERE entity_name='tickets' AND entity_id=%s AND operation IN ('INSERT','UPDATE')",(t['id'],)).fetchone()[0]==2
        assert conn.execute("SELECT count(*) FROM park.audit_log WHERE entity_name='attractions' AND entity_id=%s AND operation='INSERT'",(a['id'],)).fetchone()[0]==1


def test_repeat_visitors_and_duplicate_rollback():
    _,a,s1=ride_fixture(capacity=3); _,_,s2=ride_fixture(capacity=3)
    v=person(); typ=type_id()
    payload=purchase(s1,v,typ); post('/tickets',payload)
    r=client.post('/tickets',json=payload)
    assert r.status_code==409 and r.json()['code']=='23505',r.text
    assert get(f'/sessions/{s1["id"]}')['booked_count']==1
    post('/tickets',purchase(s2,v,typ))
    rows=get('/reports/repeat-visitors',{'filter_by':'visitor_id','filter_value':v['id']})
    assert len(rows)==1 and rows[0]['ticket_count']==2 and rows[0]['sessions_count']==2
    assert Decimal(rows[0]['total_spend'])==2000


def test_redeem_once_during_session():
    _,a,_=ride_fixture(capacity=2); v=person(); typ=type_id()
    # Privileged fixture mimics a ticket bought before a session that is currently running.
    with admin_connection(os.environ['DB_NAME']) as conn:
        sid=conn.execute("INSERT INTO park.attraction_sessions(attraction_id,starts_at,ends_at,capacity) VALUES (%s,now()-interval '5 minutes',now()+interval '1 hour',2) RETURNING id",(a['id'],)).fetchone()[0]
        tid=conn.execute("INSERT INTO park.tickets(session_id,visitor_id,ticket_type_id,payment_method,purchased_at) VALUES (%s,%s,%s,'CASH',now()-interval '1 hour') RETURNING id",(sid,v['id'],typ)).fetchone()[0]
    assert post(f'/tickets/{tid}/redeem',None,200)['status']=='USED'
    assert client.post(f'/tickets/{tid}/redeem').status_code==409
    assert client.post(f'/tickets/{tid}/cancel').status_code==409
    assert get(f'/sessions/{sid}')['booked_count']==1
