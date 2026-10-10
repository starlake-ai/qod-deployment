"""ADBC Flight SQL probe. Env: URI, USER, PASSWORD, TENANT, POOL. Prints the nation count."""
import os
import adbc_driver_flightsql.dbapi as fs
from adbc_driver_flightsql import DatabaseOptions

e = os.environ
hdr = DatabaseOptions.RPC_CALL_HEADER_PREFIX.value
with fs.connect(
    e["URI"],
    db_kwargs={
        "username": e["USER"],
        "password": e["PASSWORD"],
        hdr + "tenant": e["TENANT"],
        hdr + "pool": e["POOL"],
    },
) as conn, conn.cursor() as cur:
    cur.execute("SELECT count(*) FROM tpch1.nation")
    print(cur.fetchone()[0])
