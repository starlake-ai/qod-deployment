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
| TPCH_LOAD_PATH | <managed-bucket-staging/other> | first provision-demo.sh run (README, Troubleshooting) |

## Running the spike

Prerequisites: `install.sh` has run (qod CLI, service user, `/etc/qod/qod.env`) and,
for q3, Caddy holds the certificate and it is synced to `/etc/qod/tls`
(`PROXY_TLS_*` and `QOD_QUACK_TLS_*` point there:
`sudo systemctl start qod-cert-sync.service`, then `ls /etc/qod/tls`). Stop the real
`qod-manager` first: the transient one uses the same ports.

    sudo ./phase0/spike.sh q0 q1 q2 q4 q5
    sudo ./phase0/spike.sh q3 q5 q6

q3 runs its transient manager with `QOD_PG_DBNAME=qod_phase0` (a root-only copy of
`qod.env` in `/run`, because `EnvironmentFile=` overrides `--setenv`), so the
production control plane `qod` never sees the `phase0` tenant. At the end of the run
(after q5 and q6 inspected it) the spike deletes the pool, the tenant-db `phase0_lake`
(its PG database and managed prefix, `--purge-managed-data`), the tenant, then drops
`qod_phase0`, and records each step under "Q3 teardown".

## Q7 (from a laptop, once Caddy and the manager are deployed)

    duckdb -c "INSTALL quack; LOAD quack;
      ATTACH 'quack:qod.<domain>' AS qod (TYPE quack, TOKEN 'tenant=demo&pool=bi&user=alice&password=<pw>');
      SELECT count(*) FROM qod.tpch1.nation;"

Paste the command and output here. Redact the password before committing.

## Evidence
