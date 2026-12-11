"""Pure Python API schema checks; no database required."""
from datetime import datetime, timezone, timedelta
from decimal import Decimal
import pytest
from pydantic import ValidationError
from app import models as m


def test_card_payment_contract():
    with pytest.raises(ValidationError):
        m.TicketPurchase(session_id=1,visitor_id=2,ticket_type_id=3,payment_method='CARD')
    with pytest.raises(ValidationError):
        m.TicketPurchase(session_id=1,visitor_id=2,ticket_type_id=3,payment_method='CASH',card_id=4)
    t=m.TicketPurchase(session_id=1,visitor_id=2,ticket_type_id=3,payment_method='CARD',card_id=4)
    assert t.card_id==4


def test_money_and_age_ranges():
    assert m.TopUp(amount='150.25').amount==Decimal('150.25')
    for value in ('0','-1','1.001','1000001'):
        with pytest.raises(ValidationError): m.TopUp(amount=value)
    with pytest.raises(ValidationError):
        m.TicketType(code='CHILD',name='Детский',price_factor='0.65',min_age=15,max_age=13)


def test_shift_exactly_one_location_and_time():
    start=datetime.now(timezone.utc); end=start+timedelta(hours=1)
    with pytest.raises(ValidationError): m.Shift(employee_id=1,starts_at=start,ends_at=end)
    with pytest.raises(ValidationError): m.Shift(employee_id=1,zone_id=1,attraction_id=2,starts_at=start,ends_at=end)
    with pytest.raises(ValidationError): m.Shift(employee_id=1,zone_id=1,starts_at=end,ends_at=start)
    with pytest.raises(ValidationError): m.Shift(employee_id=1,zone_id=1,starts_at='2030-01-01T10:00:00',ends_at='2030-01-01T11:00:00')
    assert m.Shift(employee_id=1,zone_id=1,starts_at=start,ends_at=end).zone_id==1


def test_batch_deduplicates_normalized_email():
    v=dict(full_name='Анна',birth_date='1995-01-01',email='  Anna@Example.test ',is_student=False)
    assert m.Visitor(**v).email=='anna@example.test'
    with pytest.raises(ValidationError): m.VisitorBatch(visitors=[v,dict(v,email='anna@example.test')])
    with pytest.raises(ValidationError): m.Visitor(**dict(v,birth_date='2999-01-01'))
    with pytest.raises(ValidationError): m.Visitor(**dict(v,email='not-an-email'))


def test_backend_cannot_supply_computed_price():
    with pytest.raises(ValidationError):
        m.TicketPurchase(session_id=1,visitor_id=1,ticket_type_id=3,payment_method='CASH',amount=1)
