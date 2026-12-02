#!/usr/bin/env bash
# End-to-end check of terraform/onprem/kubernetes on a throwaway k3d cluster.
# Needs docker, k3d, kubectl, terraform, duckdb, qod (uvx qod), openssl, curl.
# Usage: terraform/onprem/kubernetes/tests/smoke-k3d.sh   (KEEP=1 skips teardown)
# DUCKDB=/path/to/duckdb picks the DuckDB CLI (default: duckdb on PATH).
set -euo pipefail

STACK_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLUSTER=qod-smoke
WORK="$(mktemp -d)"
export KUBECONFIG="$WORK/kubeconfig"
export DUCKDB="${DUCKDB:-duckdb}"
TF=(terraform -chdir="$STACK_DIR")
step() { printf '\n==> %s\n' "$*"; }

# timeout(1) is missing on macOS: fall back to gtimeout, then to perl's alarm.
with_timeout() {
  local secs="$1"; shift
  if command -v timeout >/dev/null; then timeout "$secs" "$@"
  elif command -v gtimeout >/dev/null; then gtimeout "$secs" "$@"
  else perl -e 'alarm shift; exec @ARGV or die "exec: $!"' "$secs" "$@"
  fi
}

teardown() {
  [ "${KEEP:-0}" = 1 ] && { echo "KEEP=1: cluster $CLUSTER and state left in place (KUBECONFIG=$KUBECONFIG)"; return; }
  step "teardown"
  "${TF[@]}" destroy -auto-approve -var-file="$WORK/smoke.tfvars" >/dev/null || true
  k3d cluster delete "$CLUSTER" >/dev/null || true
  rm -rf "$WORK" "$STACK_DIR/terraform.tfstate" "$STACK_DIR/terraform.tfstate.backup"
}
trap teardown EXIT

step "k3d cluster with ports 31338 and 9494 on the host"
k3d cluster create "$CLUSTER" --agents 1 --wait \
  -p "31338:31338@loadbalancer" -p "9494:9494@loadbalancer" >/dev/null
k3d kubeconfig get "$CLUSTER" > "$KUBECONFIG"

# Host traffic reaches ServiceLB from the k3d network: allow that subnet.
SUBNET="$(docker network inspect "k3d-$CLUSTER" -f '{{(index .IPAM.Config 0).Subnet}}')"

write_vars() {
  cat > "$WORK/smoke.tfvars" <<EOF
kubeconfig_path         = "$KUBECONFIG"
distribution            = "k3s"
flightsql_allowed_cidrs = ["$1"]
query_default_cpu       = "250m"
query_default_memory    = "1Gi"
s3_volume_size          = "5Gi"
postgres_volume_size    = "2Gi"
EOF
}

step "apply (allowed: $SUBNET)"
write_vars "$SUBNET"
"${TF[@]}" init -input=false >/dev/null
"${TF[@]}" apply -auto-approve -input=false -var-file="$WORK/smoke.tfvars"

step "both managers ready"
kubectl -n qod rollout status deploy/qod-quack-on-demand --timeout=300s
[ "$(kubectl -n qod get deploy qod-quack-on-demand -o jsonpath='{.status.readyReplicas}')" = 2 ]

step "manager egress narrowed to the API server addresses (not the 0.0.0.0/0 fallback)"
API_CIDRS="$(kubectl -n qod get networkpolicy qod-manager-egress -o jsonpath='{.spec.egress[0].to[*].ipBlock.cidr}')"
API_PORTS="$(kubectl -n qod get networkpolicy qod-manager-egress -o jsonpath='{.spec.egress[0].ports[*].port}')"
echo "API cidrs: $API_CIDRS  ports: $API_PORTS"
case " $API_CIDRS " in *" 0.0.0.0/0 "*) echo "FAIL: endpoints data source fell back to 0.0.0.0/0"; exit 1 ;; esac
echo "$API_CIDRS" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}/32( |$)'
echo " $API_PORTS " | grep -q ' 6443 '

ADMIN_PASSWORD="$(eval "$("${TF[@]}" output -raw admin_password_command)")"
FPR="$("${TF[@]}" output -raw tls_cert_pem | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2)"

step "tenant, database and pool, from inside one manager"
# One pod for every call: qod login stores its session in that pod's home.
POD="$(kubectl -n qod get pod -l app.kubernetes.io/name=quack-on-demand -o jsonpath='{.items[0].metadata.name}')"
in_manager() { kubectl -n qod exec -i "$POD" -- "$@"; }
echo "$ADMIN_PASSWORD" | in_manager qod login --url http://127.0.0.1:20900 --password-stdin
in_manager qod tenant create acme --display-name Acme
in_manager qod database create --tenant acme --name lake
in_manager qod pool create --tenant acme --db acme_lake --pool bi --size 1 --dual 1

step "Flight SQL through the load balancer: create a table, count it"
# qod sql needs the ADBC Flight SQL driver, which the manager image leaves out:
# it runs here, and reaches the edge on 127.0.0.1:31338 through ServiceLB.
kubectl -n qod port-forward svc/qod-quack-on-demand 20900:20900 >/dev/null 2>&1 &
PF=$!
sleep 3
# HOME in the work dir: the qod profile never touches your own ~/.qod.
echo "$ADMIN_PASSWORD" | HOME="$WORK" qod login --url http://127.0.0.1:20900 --password-stdin
# qod sql reads the Flight SQL password from stdin when it is not a terminal.
# pool create returns before its query pod answers (first image pull): wait,
# at most 3 minutes, until a statement is routed to it.
for i in $(seq 1 36); do
  echo "$ADMIN_PASSWORD" | HOME="$WORK" qod sql --tenant acme --pool bi --superuser "SELECT 1" >/dev/null 2>&1 && break
  [ "$i" = 36 ] && { echo "FAIL: pool bi never served a statement"; exit 1; }
  sleep 5
done
echo "$ADMIN_PASSWORD" | HOME="$WORK" qod sql --tenant acme --pool bi --superuser "CREATE TABLE t AS SELECT range AS id FROM range(1000)"
echo "$ADMIN_PASSWORD" | HOME="$WORK" qod sql --tenant acme --pool bi --superuser "SELECT count(*) AS n FROM t" | grep -q 1000
kill "$PF"

duck_count() {
  "$DUCKDB" -noheader -csv -c "INSTALL quack; LOAD quack;
    ATTACH 'quack:127.0.0.1:9494' AS qod (TYPE quack,
      TOKEN 'tenant=acme&pool=bi&user=admin&password=$ADMIN_PASSWORD&superuser=true',
      SSL_FINGERPRINT '$FPR');
    SELECT count(*) FROM qod.t;"
}
export -f duck_count
export ADMIN_PASSWORD FPR

step "DuckDB over Quack with TLS, through the load balancer"
[ "$(duck_count)" = 1000 ]

step "QoD metrics in Prometheus, manager logs in Loki"
kubectl -n qod-telemetry port-forward svc/qod-prometheus-server 9090:80 >/dev/null 2>&1 &
PP=$!
kubectl -n qod-telemetry port-forward svc/qod-loki 3100:3100 >/dev/null 2>&1 &
PL=$!
sleep 60 # one scrape and one batch
curl -fsS 'http://127.0.0.1:9090/api/v1/query?query=count(%7Bjob%3D%22quack-on-demand%22%7D)' | grep -q '"result":\[{'
curl -fsS -G 'http://127.0.0.1:3100/loki/api/v1/query_range' \
  --data-urlencode 'query={k8s_namespace_name="qod"}' --data-urlencode 'limit=1' | grep -q '"values":\[\['
kill "$PP" "$PL"

step "lose a manager: queries still succeed"
kubectl -n qod delete pod "$POD" --wait=false
sleep 5
[ "$(duck_count)" = 1000 ]

step "Pod Security: would the QoD namespace pass restricted?"
kubectl label --dry-run=server --overwrite ns qod pod-security.kubernetes.io/enforce=restricted 2>&1 | tee "$WORK/psa.txt"

step "allow-list: a range that excludes us is refused"
write_vars "192.0.2.0/24"
"${TF[@]}" apply -auto-approve -input=false -var-file="$WORK/smoke.tfvars" >/dev/null
sleep 20 # ServiceLB pods restart with the new source ranges
# 120 s, not less: QoD 0.16.1 holds a Quack client's DETACH (also run at exit)
# for its 60 s read deadline, so even an admitted client needs over a minute
# to exit 0. A refused one fails within seconds.
if with_timeout 120 bash -c duck_count >/dev/null 2>&1; then
  echo "FAIL: a client outside flightsql_allowed_cidrs got through"; exit 1
fi

step "PASS"
