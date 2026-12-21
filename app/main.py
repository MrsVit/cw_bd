"""REST API; Swagger UI at /docs and OpenAPI JSON at /openapi.json."""
import logging
from dataclasses import dataclass
from typing import Any, Literal
from datetime import date, datetime
from decimal import Decimal
import psycopg
from psycopg import sql
from fastapi import FastAPI, HTTPException, Query, Path, Response
from fastapi.encoders import jsonable_encoder
from fastapi.responses import JSONResponse
from app import db, models as m

log = logging.getLogger(__name__)
app = FastAPI(title='Парк аттракционов', version='1.0.0',
    description=('Учебный административный API. Валюта — RUB, календарный часовой пояс — Europe/Moscow. '
                 'Каталоги, расписание, членские карты, продажи и отчёты. '
                 'Расчёт цены, проверки вместимости и движения денег выполняет PostgreSQL. '
                 'Не публикуйте без аутентификации и TLS.'),
    responses={409:{'model':m.ErrorResponse,'description':'Конфликт данных или транзакций'},
               503:{'model':m.ErrorResponse,'description':'База временно недоступна'}})

@app.exception_handler(psycopg.Error)
def database_error(_request, exc):
    code = exc.sqlstate or 'DB_UNAVAILABLE'
    primary = getattr(exc.diag,'message_primary',None) if exc.diag else None
    mapping = {
        '23505': (409,'Запись с таким уникальным значением уже существует'),
        '23503': (409,'Связанная запись отсутствует либо объект используется другими записями'),
        '23514': (422,'Нарушено ограничение целостности'),
        '23502': (422,'Не заполнено обязательное поле'),
        '23P01': (409,'Интервалы времени пересекаются'),
        '22023': (422,primary or 'Некорректные параметры'),
        '22003': (422,'Числовое значение вне диапазона'),
        'P0001': (409,primary or 'Нарушено бизнес-правило'),
        'P0002': (404,primary or 'Запись не найдена'),
        '40001': (409,'Конфликт сериализации; повторите операцию целиком'),
        '40P01': (409,'Взаимоблокировка; повторите операцию целиком'),
        '55P03': (409,'Ресурс занят; повторите операцию'),
        '57014': (503,'Истекло время выполнения запроса'),
        '42501': (403,'Операция запрещена'),
    }
    if code in mapping:
        status, detail = mapping[code]
    elif code.startswith('08') or isinstance(exc,psycopg.OperationalError):
        status, detail = 503,'База данных недоступна'
    else:
        log.error('Unhandled database SQLSTATE %s',code)
        status, detail = 500,'Ошибка базы данных'
    return JSONResponse(status_code=status,content={'detail':detail,'code':code})

@app.get('/',tags=['Система'])
def index():
    return {'service':'amusement-park','swagger':'/docs','openapi':'/openapi.json'}
@app.get('/health',tags=['Система'])
def health():
    db.one('SELECT 1 AS ok')
    return {'status':'ok'}

@dataclass(frozen=True)
class Resource:
    path: str
    table: str
    model: type
    out: type
    tag: str
    search: str | None = None
    filters: tuple = ()
    sorts: tuple = ()

RESOURCES = (
    Resource('zones','zones',m.Zone,m.ZoneOut,'Зоны','name',('kind',),('name','kind')),
    Resource('attractions','attractions',m.Attraction,m.AttractionOut,'Аттракционы','name',('zone_id','active'),('name','base_price','min_age','capacity')),
    Resource('ticket-types','ticket_types',m.TicketType,m.TicketTypeOut,'Типы билетов','name',('code','student_only','priority_access'),('name','price_factor')),
    Resource('visitors','visitors',m.Visitor,m.VisitorOut,'Посетители','full_name',('is_student','email'),('full_name','created_at','birth_date')),
    Resource('employees','employees',m.Employee,m.EmployeeOut,'Сотрудники','full_name',('active','job_title'),('full_name','job_title')),
    Resource('outlets','outlets',m.Outlet,m.OutletOut,'Магазины и рестораны','name',('zone_id','kind','active'),('name','kind')),
    Resource('shifts','shifts',m.Shift,m.ShiftOut,'Смены',None,('employee_id','zone_id','attraction_id','outlet_id'),('starts_at','ends_at','employee_id')),
    Resource('sessions','attraction_sessions',m.Session,m.SessionOut,'Сеансы',None,('attraction_id','status'),('starts_at','ends_at','capacity','booked_count')),
)
BOOL_FIELDS={'active','is_student','student_only','priority_access','needs_staff'}
DATE_FIELDS={'month','sale_day','valid_until','birth_date'}

def convert_filter(field: str, value: str):
    try:
        if field=='id' or field.endswith('_id'):
            number=int(value)
            if not 0 < number <= 9223372036854775807: raise ValueError
            return number
        if field in BOOL_FIELDS:
            if value.lower() not in ('true','false'): raise ValueError
            return value.lower()=='true'
        if field in DATE_FIELDS: return date.fromisoformat(value)
        return value
    except ValueError:
        raise HTTPException(422,'Некорректное значение фильтра')

def list_rows(table, sort_fields, filter_fields, search_field, q, filter_by, filter_value,
              sort_by, direction, limit, offset, default_sort='id', tie_fields=('id',)):
    if sort_by is None: sort_by=default_sort
    if sort_by not in sort_fields: raise HTTPException(422,'Недопустимый столбец сортировки')
    if (filter_by is None)!=(filter_value is None): raise HTTPException(422,'Укажите оба параметра filter_by и filter_value')
    where=[]; params=[]
    if q is not None:
        if search_field is None: raise HTTPException(422,'Текстовый поиск для этой коллекции недоступен')
        # strpos lower for literal substring, no wildcard special cases.
        where.append(sql.SQL('strpos(lower({}), lower(%s)) > 0').format(sql.Identifier(search_field)))
        params.append(q)
    if filter_by is not None:
        if filter_by not in filter_fields: raise HTTPException(422,'Недопустимый столбец фильтра')
        where.append(sql.SQL('{} = %s').format(sql.Identifier(filter_by)))
        params.append(convert_filter(filter_by,filter_value))
    query=sql.SQL('SELECT * FROM {}').format(sql.Identifier('park',table))
    if where: query += sql.SQL(' WHERE ') + sql.SQL(' AND ').join(where)
    # direction is Literal; still choose a static SQL fragment, never user string SQL.
    order=sql.SQL(' DESC') if direction=='desc' else sql.SQL(' ASC')
    ordering=[sql.Identifier(sort_by)+order+sql.SQL(' NULLS LAST')]
    ordering.extend(sql.Identifier(f)+sql.SQL(' ASC NULLS LAST') for f in tie_fields if f!=sort_by)
    query += sql.SQL(' ORDER BY ')+sql.SQL(', ').join(ordering)+sql.SQL(' LIMIT %s OFFSET %s')
    params.extend([limit,offset])
    return db.all_rows(query,params)

def get_by_id(table, id):
    row=db.one(sql.SQL('SELECT * FROM {} WHERE id=%s').format(sql.Identifier('park',table)),(id,))
    if row is None: raise HTTPException(404,'Запись не найдена')
    return row

def insert_row(conn,table,values):
    keys=list(values)
    query=sql.SQL('INSERT INTO {} ({}) VALUES ({}) RETURNING *').format(
        sql.Identifier('park',table),sql.SQL(', ').join(map(sql.Identifier,keys)),
        sql.SQL(', ').join(sql.Placeholder() for _ in keys))
    return conn.execute(query,list(values.values())).fetchone()

@app.post('/visitors/batch',tags=['Посетители'],status_code=201,response_model=m.VisitorBatchOut)
def batch_create(payload: m.VisitorBatch):
    """Весь пакет проходит в одной транзакции. При конфликте БД откатываются все строки."""
    ids=[]
    with db.connection() as conn:
        for visitor in payload.visitors:
            ids.append(insert_row(conn,'visitors',visitor.model_dump())['id'])
    return {'inserted':len(ids),'ids':ids}

def register_crud(r: Resource):
    # Local runtime model annotations are intentional; no postponed annotations here.
    model=r.model
    def read_list(q: str | None=Query(None,max_length=150),
                  filter_by: str | None=Query(None,description='Допустимые поля: '+', '.join(r.filters)),
                  filter_value: str | None=Query(None,max_length=254),
                  sort_by: str=Query('id',description='Допустимые поля: id, '+', '.join(r.sorts)),
                  direction: Literal['asc','desc']='asc',limit: int=Query(50,ge=1,le=500),
                  offset: int=Query(0,ge=0,le=10000000)):
        return list_rows(r.table,('id',)+r.sorts,r.filters,r.search,q,filter_by,filter_value,sort_by,direction,limit,offset)
    def read_one(id: int=Path(...,gt=0,le=9223372036854775807)):
        return get_by_id(r.table,id)
    def create(payload: model):
        with db.connection() as conn: return insert_row(conn,r.table,payload.model_dump())
    def replace(payload: model,id: int=Path(...,gt=0,le=9223372036854775807)):
        vals=payload.model_dump()
        stmt=sql.SQL('UPDATE {} SET {} WHERE id=%s RETURNING *').format(sql.Identifier('park',r.table),
            sql.SQL(', ').join(sql.SQL('{}=%s').format(sql.Identifier(k)) for k in vals))
        row=db.one(stmt,[*vals.values(),id])
        if row is None: raise HTTPException(404,'Запись не найдена')
        return row
    def remove(id: int=Path(...,gt=0,le=9223372036854775807)):
        row=db.one(sql.SQL('DELETE FROM {} WHERE id=%s RETURNING id').format(sql.Identifier('park',r.table)),(id,))
        if row is None: raise HTTPException(404,'Запись не найдена')
        return Response(status_code=204)
    path='/'+r.path; tag=[r.tag]; key=r.table
    app.add_api_route(path,read_list,methods=['GET'],tags=tag,summary='Список: фильтр, сортировка, пагинация',operation_id=f'list_{key}',response_model=list[r.out])
    app.add_api_route(path,create,methods=['POST'],tags=tag,summary='Создать',operation_id=f'create_{key}',response_model=r.out,status_code=201)
    app.add_api_route(path+'/{id}',read_one,methods=['GET'],tags=tag,summary='Получить по ID',operation_id=f'get_{key}',response_model=r.out)
    app.add_api_route(path+'/{id}',replace,methods=['PUT'],tags=tag,summary='Заменить редактируемые поля',operation_id=f'update_{key}',response_model=r.out)
    app.add_api_route(path+'/{id}',remove,methods=['DELETE'],tags=tag,summary='Удалить, если нет связанных данных',operation_id=f'delete_{key}',status_code=204,response_class=Response)

for resource in RESOURCES: register_crud(resource)

# Financial and ticket facts have controlled lifecycle endpoints instead of unrestricted CRUD.
@app.get('/cards',tags=['Членские карты'],response_model=list[m.CardOut])
def list_cards(filter_by: Literal['visitor_id','active'] | None=None,filter_value: str|None=None,
               sort_by: Literal['id','balance','valid_until','created_at']='id',direction: Literal['asc','desc']='asc',
               limit:int=Query(50,ge=1,le=500),offset:int=Query(0,ge=0)):
    return list_rows('membership_cards',('id','balance','valid_until','created_at'),('visitor_id','active'),None,None,filter_by,filter_value,sort_by,direction,limit,offset)
@app.get('/cards/{id}',tags=['Членские карты'],response_model=m.CardOut)
def get_card(id: m.Id): return get_by_id('membership_cards',id)
@app.post('/cards',tags=['Членские карты'],response_model=m.CardOut,status_code=201)
def issue_card(payload: m.CardIssue):
    """Сценарий 1: выпуск карты и регистрация начального пополнения атомарно."""
    return db.one('SELECT * FROM park.issue_card(%s,%s,%s,%s)',(payload.visitor_id,payload.discount_pct,payload.valid_until,payload.initial_amount))
@app.put('/cards/{id}',tags=['Членские карты'],response_model=m.CardOut)
def update_card(id:m.Id,payload:m.CardSettings):
    return db.one('SELECT * FROM park.configure_card(%s,%s,%s,%s)',(id,payload.discount_pct,payload.active,payload.valid_until))
@app.post('/cards/{id}/top-ups',tags=['Членские карты'],response_model=m.CardOut,status_code=201)
def top_up(id:m.Id,payload:m.TopUp):
    return db.one('SELECT * FROM park.top_up_card(%s,%s)',(id,payload.amount))
@app.get('/cards/{id}/transactions',tags=['Членские карты'],response_model=list[m.CardTransactionOut])
def card_history(id:m.Id,limit:int=Query(50,ge=1,le=500),offset:int=Query(0,ge=0),direction:Literal['asc','desc']='desc'):
    get_by_id('membership_cards',id)
    return list_rows('card_transactions',('id','created_at'),('card_id',),None,None,'card_id',str(id),'created_at',direction,limit,offset)

@app.get('/tickets',tags=['Билеты'],response_model=list[m.TicketOut])
def list_tickets(filter_by: Literal['visitor_id','session_id','ticket_type_id','card_id','status','payment_method']|None=None,
                 filter_value:str|None=None,sort_by:Literal['id','purchased_at','amount']='id',direction:Literal['asc','desc']='desc',
                 limit:int=Query(50,ge=1,le=500),offset:int=Query(0,ge=0)):
    return list_rows('tickets',('id','purchased_at','amount'),('visitor_id','session_id','ticket_type_id','card_id','status','payment_method'),None,None,filter_by,filter_value,sort_by,direction,limit,offset)
@app.get('/tickets/{id}',tags=['Билеты'],response_model=m.TicketOut)
def get_ticket(id:m.Id): return get_by_id('tickets',id)
@app.post('/tickets',tags=['Билеты'],response_model=m.TicketOut,status_code=201)
def buy(payload:m.TicketPurchase):
    """Сценарий 2: продажа CASH или CARD, расчёт цены, проверка возраста, бронирование места и списание."""
    return db.one('SELECT * FROM park.buy_ticket(%s,%s,%s,%s,%s)',(payload.session_id,payload.visitor_id,payload.ticket_type_id,payload.payment_method,payload.card_id))
@app.post('/tickets/{id}/cancel',tags=['Билеты'],response_model=m.TicketOut)
def cancel(id:m.Id):
    """Сценарий 3: отмена до начала сеанса, освобождение места и возврат на карту; наличный возврат выполняет кассир."""
    return db.one('SELECT * FROM park.cancel_ticket(%s)',(id,))
@app.post('/tickets/{id}/redeem',tags=['Билеты'],response_model=m.TicketOut)
def redeem(id:m.Id):
    """Погашение допускается только во время сеанса; повторный вход запрещён."""
    return db.one('SELECT * FROM park.redeem_ticket(%s)',(id,))
@app.get('/sessions/{id}/manifest',tags=['Сеансы'])
def manifest(id:m.Id,limit:int=Query(100,ge=1,le=500),offset:int=Query(0,ge=0)):
    get_by_id('attraction_sessions',id)
    rows=db.all_rows('SELECT id,visitor_name,ticket_type,priority_access,purchased_at FROM park.v_ticket_details WHERE session_id=%s AND status=\'PAID\' ORDER BY priority_access DESC,purchased_at,id LIMIT %s OFFSET %s',(id,limit,offset))
    return rows

# Report allowlist: only known views and known column identifiers can be queried.
@dataclass(frozen=True)
class Report:
    table:str; description:str; sort:tuple; filters:tuple; ties:tuple
REPORTS={
 'session-load':Report('v_session_load','Загрузка сеансов и свободные места',('starts_at','session_id','occupancy_pct','free_seats'),('attraction_id','zone_id','session_id','status'),('session_id',)),
 'attraction-revenue':Report('r_attraction_revenue','Выручка, продажи, возвраты по аттракционам',('net_revenue','attraction_id','sold_count'),('attraction_id','zone_id'),('attraction_id',)),
 'repeat-visitors':Report('r_repeat_visitors','Посетители с двумя и более покупками',('total_spend','visitor_id','ticket_count'),('visitor_id',),('visitor_id',)),
 'visitors-without-tickets':Report('r_visitors_without_tickets','Посетители без оплаченных билетов',('visitor_id','created_at'),('visitor_id',),('visitor_id',)),
 'card-reconciliation':Report('r_card_reconciliation','Сверка баланса карты с журналом',('card_id','difference','balance'),('card_id','visitor_id','active'),('card_id',)),
 'staff-coverage':Report('r_staff_coverage','Обеспеченность сеанса персоналом',('starts_at','staff_count','session_id'),('session_id','attraction_id','needs_staff','status'),('session_id',)),
 'monthly-ranking':Report('r_monthly_ranking','Месячный рейтинг, тренд и накопительная выручка',('month','revenue_rank','revenue','attraction_id'),('month','attraction_id','zone_id'),('month','attraction_id')),
 'zone-efficiency':Report('r_zone_efficiency','Загрузка, доля выручки и рейтинг внутри зоны',('zone_id','zone_rank','revenue','occupancy_pct','attraction_id'),('zone_id','attraction_id'),('attraction_id',)),
 'active-card-users':Report('r_active_card_users','Владельцы действующих карт с покупками',('card_id','balance','visitor_id'),('card_id','visitor_id'),('card_id',)),
 'outlet-shifts':Report('r_outlet_shifts','Смены магазинов и ресторанов',('outlet_id','starts_at','shift_id'),('outlet_id','employee_id','kind'),('outlet_id','shift_id')),
 'daily-revenue':Report('mv_daily_revenue','Материализованный отчёт по чистой выручке на дату продажи',('sale_day','attraction_id','net_revenue'),('sale_day','attraction_id','zone_id'),('sale_day','attraction_id')),
}
@app.get('/reports',tags=['Отчёты'])
def report_catalog():
    return [{'name':key,'description':r.description,'filter_fields':list(r.filters),'sort_fields':list(r.sort)} for key,r in REPORTS.items()]
@app.post('/reports/daily-revenue/refresh',tags=['Отчёты'])
def refresh_daily():
    db.one('SELECT park.refresh_daily_revenue()')
    return {'status':'refreshed'}

def register_report(key,r):
    def report(filter_by:str|None=Query(None,description='Поля: '+', '.join(r.filters)),filter_value:str|None=Query(None,max_length=254),
               sort_by:str=Query(r.sort[0],description='Поля: '+', '.join(r.sort)),direction:Literal['asc','desc']='asc',
               limit:int=Query(100,ge=1,le=500),offset:int=Query(0,ge=0)):
        # Encode Decimal as exact strings for financial reports, not binary float.
        rows=list_rows(r.table,r.sort,r.filters,None,None,filter_by,filter_value,sort_by,direction,limit,offset,r.sort[0],r.ties)
        return JSONResponse(content=jsonable_encoder(rows,custom_encoder={Decimal:str}))
    app.add_api_route('/reports/'+key,report,methods=['GET'],tags=['Отчёты'],summary=r.description,
                      operation_id='report_'+key.replace('-','_'),response_model=list[dict[str,Any]])
for key,report in REPORTS.items(): register_report(key,report)
