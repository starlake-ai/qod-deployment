"""Generate TPC-H parquet on the host (dbgen cannot write DuckLake, and edge
statements may land on different nodes). Usage: gen_tpch.py OUT_DIR SF"""
import sys
import duckdb

out, sf = sys.argv[1], float(sys.argv[2])
con = duckdb.connect()
con.execute("INSTALL tpch; LOAD tpch;")
con.execute(f"CALL dbgen(sf = {sf})")
for (t,) in con.execute("SELECT table_name FROM information_schema.tables WHERE table_schema = 'main'").fetchall():
    con.execute(f"COPY {t} TO '{out}/{t}.parquet' (FORMAT parquet)")
    print(t)
