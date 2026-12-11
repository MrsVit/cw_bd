"""Atomic CSV import using application role. All rows validated before any DB write."""
import argparse, csv, sys
from pathlib import Path
from pydantic import ValidationError
import psycopg
from app import db
from app.models import Visitor

HEADERS={'full_name','birth_date','email','is_student'}
def run(path):
    rows=[]; errors=[]; seen=set()
    with Path(path).open(encoding='utf-8-sig',newline='') as f:
        reader=csv.DictReader(f)
        if set(reader.fieldnames or [])!=HEADERS or len(reader.fieldnames or [])!=len(HEADERS):
            raise ValueError('Expected headers: full_name,birth_date,email,is_student')
        for line,row in enumerate(reader,2):
            try:
                visitor=Visitor.model_validate(row)
                if visitor.email in seen: raise ValueError('duplicate email in CSV')
                seen.add(visitor.email); rows.append((line,visitor))
            except (ValidationError,ValueError) as exc:
                errors.append(f'Line {line}: {exc}')
    if errors: raise ValueError('\n'.join(errors))
    if not rows: raise ValueError('CSV is empty')
    line=0
    try:
        with db.connection() as conn:
            for line,visitor in rows:
                conn.execute('INSERT INTO park.visitors(full_name,birth_date,email,is_student) VALUES (%s,%s,%s,%s)',
                             (visitor.full_name,visitor.birth_date,visitor.email,visitor.is_student))
    except psycopg.Error as exc:
        raise ValueError(f'Line {line}: database rejected batch, all rows rolled back; SQLSTATE={exc.sqlstate}') from exc
    print(f'Inserted {len(rows)} visitors in one transaction')
if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__); p.add_argument('csv'); args=p.parse_args()
    try: run(args.csv)
    except (ValueError,OSError) as exc:
        print(str(exc),file=sys.stderr); sys.exit(1)
