"""Admin-only tooling; never imported by the API process."""
import os
from pathlib import Path
import psycopg
from psycopg import sql
ROOT=Path(__file__).resolve().parents[1]
BASE_FILES=['01_schema.sql','02_logic.sql','03_reports.sql','04_seed.sql','05_migration_outlet_description.sql']

def admin_connection(dbname='postgres',autocommit=True):
    return psycopg.connect(host=os.environ.get('DB_HOST','db'),port=int(os.environ.get('DB_PORT','5432')),
        dbname=dbname,user=os.environ.get('ADMIN_DB_USER','park_owner'),password=os.environ['ADMIN_DB_PASSWORD'],
        connect_timeout=5,autocommit=autocommit,options='-c timezone=Europe/Moscow')

def apply_file(conn,name):
    print('Applying',name,flush=True)
    conn.execute((ROOT/'sql'/name).read_text(encoding='utf-8'),prepare=False)

def create_database(name, reset=False):
    # Refuse destructive operations against the operational park database.
    if not name.startswith(('park_bench','park_test_')): raise ValueError('Unsafe database name')
    with admin_connection() as conn:
        exists=conn.execute('SELECT 1 FROM pg_database WHERE datname=%s',(name,)).fetchone()
        if exists:
            if not reset: raise RuntimeError(f'{name} already exists; choose --reset to remove only this benchmark DB')
            conn.execute(sql.SQL('DROP DATABASE {} WITH (FORCE)').format(sql.Identifier(name)))
        conn.execute(sql.SQL('CREATE DATABASE {}').format(sql.Identifier(name)))
        conn.execute(sql.SQL('REVOKE ALL ON DATABASE {} FROM PUBLIC').format(sql.Identifier(name)))
        conn.execute(sql.SQL('GRANT CONNECT ON DATABASE {} TO park_app').format(sql.Identifier(name)))

def initialize(name, with_indexes=True, with_grants=True):
    with admin_connection(name) as conn:
        conn.execute('REVOKE CREATE ON SCHEMA public FROM PUBLIC')
        for f in BASE_FILES: apply_file(conn,f)
        if with_indexes: apply_file(conn,'06_indexes.sql')
        if with_grants: apply_file(conn,'07_grants.sql')

def drop_test_database(name):
    if not name.startswith('park_test_'): raise ValueError('Refusing to drop non-test DB')
    with admin_connection() as conn:
        conn.execute(sql.SQL('DROP DATABASE IF EXISTS {} WITH (FORCE)').format(sql.Identifier(name)))
