"""Create a fresh isolated database, run SQL and pytest checks, then drop it."""
import argparse, os, subprocess, sys, uuid
from scripts.admin import create_database, initialize, admin_connection, apply_file, drop_test_database, ROOT

def main():
    p=argparse.ArgumentParser(description=__doc__); p.add_argument('--keep',action='store_true'); args=p.parse_args()
    name='park_test_'+uuid.uuid4().hex[:12]
    create_database(name)
    try:
        initialize(name)
        with admin_connection(name) as conn:
            apply_file(conn,'09_tests.sql')
        env=dict(os.environ,DB_NAME=name)
        subprocess.run([sys.executable,'-m','pytest','-q','-s','tests'],cwd=ROOT,env=env,check=True)
        print('SQL and API integration checks passed.',flush=True)
    finally:
        if args.keep: print('Test database retained:',name,flush=True)
        else: drop_test_database(name)
if __name__=='__main__': main()
