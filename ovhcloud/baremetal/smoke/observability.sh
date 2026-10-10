#!/usr/bin/env bash
# Section 9, "Observability". Needs state.sh (host_script) and lib.sh (host, wait_until, sql_admin).
# v0.9.11: Prometheus job `quack-on-demand` scrapes the unauthenticated /metrics (prometheus.yml in
# this directory); `statements_total` is registered on the first statement
# (observability/README.md:187, StatementInstruments.scala:56); the dashboard JSON carries
# title "QoD - Single Node" and uid "qod-single" (observability/grafana-dashboard-single.json:1907-1908);
# the datasource uid is `prometheus-local` (grafana-datasource.yaml).

# prom_query URLENCODED_EXPR: instant query against the loopback Prometheus, run on the host.
prom_query() { host "curl -fsS --max-time 10 'http://127.0.0.1:9090/api/v1/query?query=$1'"; }

prom_has_statements() { prom_query 'statements_total' | jq -e '(.data.result | length) > 0' >/dev/null; }

# grafana_get PATH: GET on the loopback Grafana as admin. The password is read on the host from the
# mode-600 /etc/grafana/grafana-qod.env and reaches curl as a config on stdin (-K -), so it is on no
# command line, workstation or host. Backslash and quote are escaped for curl's config syntax.
grafana_get() {
  [[ "$1" =~ ^/api/[A-Za-z0-9/_.-]+$ ]] || { echo "unsafe grafana path '$1'" >&2; return 1; }
  host_script "'$1'" <<'EOF2'
set -euo pipefail
pw="$(sed -n 's/^GF_SECURITY_ADMIN_PASSWORD=//p' /etc/grafana/grafana-qod.env | head -1)"
[ -n "$pw" ] || { echo "no Grafana admin password in /etc/grafana/grafana-qod.env" >&2; exit 3; }
pw="${pw//\\/\\\\}"
pw="${pw//\"/\\\"}"
printf 'user = "admin:%s"\n' "$pw" | curl -fsS --max-time 10 -K - "http://127.0.0.1:3000$1"
EOF2
}

o1_prometheus_grafana() {
  local out
  out="$(prom_query 'up%7Bjob%3D%22quack-on-demand%22%7D')" || { echo "Prometheus on 127.0.0.1:9090 not reachable"; return 1; }
  jq -e '(.data.result | length) == 1 and .data.result[0].value[1] == "1"' <<<"$out" >/dev/null \
    || { echo "Prometheus target quack-on-demand is not up: $out"; return 1; }
  # statements_total only exists after a statement ran: send one, then wait for a scrape (15s interval).
  sql_admin "SELECT 1" >/dev/null || { echo "could not run a statement to feed the metrics"; return 1; }
  wait_until 90 prom_has_statements || { echo "no statements_total series in Prometheus 90s after a statement"; return 1; }
  out="$(grafana_get /api/dashboards/uid/qod-single)" || { echo "Grafana dashboard query failed (is the admin password in grafana-qod.env still current?)"; return 1; }
  jq -e '.dashboard.uid == "qod-single" and .dashboard.title == "QoD - Single Node"' <<<"$out" >/dev/null \
    || { echo "dashboard qod-single / 'QoD - Single Node' not provisioned"; return 1; }
  out="$(grafana_get /api/datasources/uid/prometheus-local)" || { echo "Grafana datasource prometheus-local missing"; return 1; }
  jq -e '.uid == "prometheus-local" and .type == "prometheus"' <<<"$out" >/dev/null \
    || { echo "datasource prometheus-local is not a prometheus datasource"; return 1; }
  out="$(grafana_get /api/datasources/uid/prometheus-local/health)" || { echo "Grafana datasource health call failed"; return 1; }
  jq -e '.status == "OK"' <<<"$out" >/dev/null || { echo "datasource prometheus-local is not healthy: $out"; return 1; }
}

group_observability() {
  if selected O1; then check O1 "Prometheus scrapes /metrics on loopback, Grafana dashboard and datasource live" o1_prometheus_grafana; fi
}
