"""Connection and short transaction boundary. No credentials in source."""
import os
from contextlib import contextmanager
import psycopg
from psycopg.rows import dict_row

@contextmanager
def connection():
    # Missing required password is a startup/configuration error, not a silent fallback.
    kwargs = dict(host=os.environ.get('DB_HOST','db'), port=int(os.environ.get('DB_PORT','5432')),
                  dbname=os.environ.get('DB_NAME','park'), user=os.environ.get('DB_USER','park_app'),
                  password=os.environ['DB_PASSWORD'], connect_timeout=5,
                  options='-c search_path=park,pg_catalog -c statement_timeout=15000 -c lock_timeout=5000',
                  row_factory=dict_row)
    with psycopg.connect(**kwargs) as conn:
        yield conn  # commits on success, rolls back on any exception, closes connection

def one(query, params=()):
    with connection() as conn:
        return conn.execute(query, params).fetchone()

def all_rows(query, params=()):
    with connection() as conn:
        return conn.execute(query, params).fetchall()
