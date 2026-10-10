# Phase 0 evidence (spec section 8)

Run date: <fill>. Server model: <fill>. Region: gra. PG plan: <fill>.

## Decisions (read by later tasks)

| Key | Value | Evidence |
|---|---|---|
| ENTRY_POINT | qod start | Q6 |
| PG_JDBC_PARAMS | none needed: server refuses cleartext, pgjdbc default sslmode=prefer negotiates TLS | Q2 |
| PG_ADMIN_DB_EXISTS | <yes/no: database `postgres` exists; if no, CREATE DATABASE postgres as avnadmin> | Q1 |
| PGSSLMODE_REACHES_NODES | <yes/no> | Q3 |
| S3_URL_STYLE | <vhost/path> | Q4 |
| CLEANUP_REMOVES_FILES | <yes/no> | Q4 |
| PG_PLAN_MAX_CONNECTIONS | <n> | Q5 |
| CONNECTIONS_PER_TENANTDB_3NODE | <n> | Q5 |
| QUACK_ATTACH_OVER_TLS | <yes/no> | Q7 |
| NODE_PROCESS_NAME | <duckdb or other, from the ps evidence> | Q3 |
| TPCH_LOAD_PATH | <managed-bucket-staging/other> | Task 16 Step 2 |

## Q7 (from a laptop, after Task 16 deploys Caddy and the manager)

    duckdb -c "INSTALL quack; LOAD quack;
      ATTACH 'quack:qod.<domain>' AS qod (TYPE quack, TOKEN 'tenant=demo&pool=bi&user=alice&password=<pw>');
      SELECT count(*) FROM qod.tpch1.nation;"

Paste the command and output here. Redact the password before committing.

## Evidence
