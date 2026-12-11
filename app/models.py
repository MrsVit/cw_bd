"""OpenAPI contracts. DB owns cross-entity invariants and historical prices."""
from datetime import date, datetime
from decimal import Decimal
from typing import Annotated, Literal
from uuid import UUID
from pydantic import AwareDatetime, BaseModel, ConfigDict, Field, StringConstraints, field_validator, model_validator

Id = Annotated[int, Field(gt=0, le=9223372036854775807)]
Name = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=150)]
Description = Annotated[str, StringConstraints(max_length=1000)]
Email = Annotated[str, StringConstraints(strip_whitespace=True, to_lower=True, max_length=254,
                                        pattern=r'^[^\s@]+@[^\s@]+\.[^\s@]+$')]
Discount = Annotated[Decimal, Field(ge=0, le=50, max_digits=5, decimal_places=2)]
Money = Annotated[Decimal, Field(gt=0, le=1000000, max_digits=12, decimal_places=2)]

class Payload(BaseModel):
    model_config = ConfigDict(extra='forbid', str_strip_whitespace=True)

class Zone(Payload):
    name: Name
    kind: Literal['CHILDREN','ADULT','FOOD']
    description: Description = ''
class ZoneOut(Zone):
    id: Id

class Attraction(Payload):
    zone_id: Id
    name: Name
    base_price: Annotated[Decimal, Field(ge=1, le=100000, max_digits=10, decimal_places=2)]
    min_age: Annotated[int, Field(ge=0, le=100)] = 0
    capacity: Annotated[int, Field(ge=1, le=1000)]
    active: bool = True
class AttractionOut(Attraction):
    id: Id

class TicketType(Payload):
    code: Literal['CHILD','STUDENT','ADULT','VIP']
    name: Name
    price_factor: Annotated[Decimal, Field(ge=Decimal('0.10'), le=Decimal('5.00'), max_digits=5, decimal_places=2)]
    min_age: Annotated[int, Field(ge=0, le=120)] = 0
    max_age: Annotated[int, Field(ge=0, le=120)] = 120
    student_only: bool = False
    priority_access: bool = False
    @model_validator(mode='after')
    def ages(self):
        if self.min_age > self.max_age:
            raise ValueError('min_age must not exceed max_age')
        return self
class TicketTypeOut(TicketType):
    id: Id

class Visitor(Payload):
    full_name: Name
    birth_date: date
    email: Email
    is_student: bool = False
    @field_validator('birth_date')
    @classmethod
    def birth_date_range(cls, value):
        if value < date(1900,1,1) or value > date.today():
            raise ValueError('birth_date must be between 1900-01-01 and today')
        return value
class VisitorOut(Visitor):
    id: Id
    created_at: datetime

class Employee(Payload):
    full_name: Name
    email: Email
    job_title: Name
    active: bool = True
class EmployeeOut(Employee):
    id: Id

class Outlet(Payload):
    zone_id: Id
    name: Name
    kind: Literal['SHOP','RESTAURANT','CAFE','KIOSK']
    active: bool = True
    description: Description = ''
class OutletOut(Outlet):
    id: Id

class Shift(Payload):
    employee_id: Id
    zone_id: Id | None = None
    attraction_id: Id | None = None
    outlet_id: Id | None = None
    starts_at: AwareDatetime
    ends_at: AwareDatetime
    @model_validator(mode='after')
    def workplace_and_time(self):
        if sum(x is not None for x in (self.zone_id,self.attraction_id,self.outlet_id)) != 1:
            raise ValueError('exactly one workplace is required')
        if self.ends_at <= self.starts_at:
            raise ValueError('ends_at must be later than starts_at')
        return self
class ShiftOut(Shift):
    id: Id

class Session(Payload):
    attraction_id: Id
    starts_at: AwareDatetime
    ends_at: AwareDatetime
    capacity: Annotated[int, Field(ge=1, le=1000)]
    status: Literal['SCHEDULED','CLOSED','CANCELLED'] = 'SCHEDULED'
    @model_validator(mode='after')
    def time_order(self):
        if self.ends_at <= self.starts_at:
            raise ValueError('ends_at must be later than starts_at')
        return self
class SessionOut(Session):
    id: Id
    booked_count: int

class CardIssue(Payload):
    visitor_id: Id
    discount_pct: Discount = Decimal('0')
    valid_until: date
    initial_amount: Annotated[Decimal, Field(ge=0, le=1000000, max_digits=12, decimal_places=2)] = Decimal('0')
class CardSettings(Payload):
    discount_pct: Discount
    active: bool
    valid_until: date
class CardOut(CardSettings):
    id: Id
    visitor_id: Id
    card_number: UUID
    balance: Decimal
    created_at: datetime
class TopUp(Payload):
    amount: Money
class TicketPurchase(Payload):
    session_id: Id
    visitor_id: Id
    ticket_type_id: Id
    payment_method: Literal['CASH','CARD']
    card_id: Id | None = None
    @model_validator(mode='after')
    def card_method(self):
        if (self.payment_method == 'CARD') != (self.card_id is not None):
            raise ValueError('card_id is required only for CARD')
        return self
class TicketOut(TicketPurchase):
    id: Id
    base_price: Decimal
    type_factor: Decimal
    card_discount_pct: Decimal
    priority_access: bool
    amount: Decimal
    status: Literal['PAID','USED','CANCELLED']
    purchased_at: datetime
    status_changed_at: datetime
class CardTransactionOut(Payload):
    id: Id
    card_id: Id
    ticket_id: Id | None
    kind: Literal['TOPUP','PURCHASE','REFUND']
    delta: Decimal
    created_at: datetime
class VisitorBatch(Payload):
    visitors: Annotated[list[Visitor], Field(min_length=1, max_length=500)]
    @model_validator(mode='after')
    def unique_emails(self):
        if len({v.email for v in self.visitors}) != len(self.visitors):
            raise ValueError('duplicate email in batch')
        return self
class VisitorBatchOut(Payload):
    inserted: int
    ids: list[int]
class ErrorResponse(Payload):
    detail: str
    code: str | None = None
