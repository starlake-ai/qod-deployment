#!/usr/bin/env bash
# End-to-end check of terraform/onprem/kubernetes on a throwaway k3d cluster.
# Needs docker, k3d, kubectl, terraform, duckdb, qod (uvx qod), openssl, curl, perl.
# Usage: terraform/onprem/kubernetes/tests/smoke-k3d.sh
#   DUCKDB=/path/to/duckdb picks the DuckDB CLI (default: duckdb on PATH).
#   KEEP=1 skips teardown; the run prints its work directory and how to clean up.
#
# The run never reads or writes Terraform files in this checkout: it copies the
# stack and the module into a temporary directory and keeps its state there, so
# a deployment applied from this checkout is never touched.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../../../.." && pwd)"
CLUSTER=qod-smoke
WORK="$(mktemp -d)"
export KUBECONFIG="$WORK/kubeconfig"
export DUCKDB="${DUCKDB:-duckdb}"
STACK="$WORK/tree/terraform/onprem/kubernetes"
TF=(terraform -chdir="$STACK")
PIDS=() # background port-forwards
step() { printf '\n==> %s\n' "$*"; }
fail() { echo "FAIL: $*"; exit 1; }

# Run "$@" for at most $1 seconds; status 124 on timeout. The command runs in
# its own process group and the whole group is killed, so a duckdb started by
# bash -c never outlives the timeout. timeout(1) is missing on macOS.
with_timeout() {
  local secs="$1"; shift
  if command -v timeout >/dev/null; then timeout "$secs" "$@"
  elif command -v gtimeout >/dev/null; then gtimeout "$secs" "$@"
  else
    perl -MPOSIX=setpgid -e '
      my $secs = shift;
      my $pid = fork() // die "fork: $!";
      if ($pid == 0) { setpgid(0, 0); exec(@ARGV) or die "exec: $!"; }
      setpgid($pid, $pid);
      $SIG{ALRM} = sub { kill("TERM", -$pid); sleep 1; kill("KILL", -$pid); exit 124 };
      alarm $secs;
      waitpid($pid, 0);
      exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
    ' "$secs" "$@"
  fi
}

# port_forward VAR NAMESPACE TARGET REMOTE_PORT: forward an ephemeral local
# port (kubectl picks a free one and binds it), store it in VAR.
port_forward() {
  local var="$1" log="$WORK/pf.${#PIDS[@]}.log" pid port="" i
  kubectl -n "$2" port-forward "$3" ":$4" >"$log" 2>&1 &
  pid=$!
  PIDS+=("$pid")
  for i in $(seq 1 30); do
    port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9][0-9]*\) .*/\1/p' "$log" | head -1)"
    [ -n "$port" ] && break
    kill -0 "$pid" 2>/dev/null || { cat "$log"; fail "port-forward to $3 exited"; }
    sleep 1
  done
  [ -n "$port" ] || fail "port-forward to $3 printed no local port"
  printf -v "$var" '%s' "$port"
}

# alive PID: the forward is still running before we query through it.
alive() { kill -0 "$1" 2>/dev/null || fail "port-forward (pid $1) died"; }
stop_forwards() {
  local p
  for p in ${PIDS[@]+"${PIDS[@]}"}; do
    kill "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true # reap quietly: no "Terminated" line
  done
  PIDS=()
}

# Namespaces of the stack still present in the cluster; "?" when the cluster
# cannot be listed (that never counts as gone).
stack_namespaces() {
  local all
  all="$(kubectl get namespaces -o name 2>/dev/null)" || { echo "?"; return; }
  printf '%s\n' "$all" | grep -E '^namespace/(qod|qod-data|qod-telemetry)$' | tr '\n' ' ' || true
}

# Destroy must succeed and remove every namespace of the stack; the cluster is
# deleted either way, and the run fails if either check did not hold.
teardown() {
  local status=$? destroy_ok=1 left="" i
  set +e
  stop_forwards
  if [ "${KEEP:-0}" = 1 ]; then
    echo "KEEP=1: cluster $CLUSTER and its state kept in $WORK"
    echo "  clean up: ${TF[*]} destroy -auto-approve -var-file=$WORK/smoke.tfvars; k3d cluster delete $CLUSTER; rm -rf $WORK"
    exit "$status"
  fi
  step "teardown"
  if [ -f "$WORK/smoke.tfvars" ]; then
    if ! "${TF[@]}" destroy -auto-approve -input=false -var-file="$WORK/smoke.tfvars" >"$WORK/destroy.log" 2>&1; then
      destroy_ok=0
      tail -40 "$WORK/destroy.log"
    fi
    # Namespace deletion finishes after destroy returns: wait at most 5 minutes.
    for i in $(seq 1 60); do
      left="$(stack_namespaces)"
      [ -z "$left" ] && break
      sleep 5
    done
  fi
  k3d cluster delete "$CLUSTER" >/dev/null 2>&1 || echo "WARN: k3d cluster delete $CLUSTER failed"
  rm -rf "$WORK"
  if [ "$destroy_ok" = 0 ]; then echo "FAIL: terraform destroy failed"; exit 1; fi
  if [ -n "$left" ]; then echo "FAIL: namespaces left after destroy: $left"; exit 1; fi
  echo "teardown: destroy succeeded, namespaces qod, qod-data and qod-telemetry gone"
  exit "$status"
}
trap teardown EXIT

step "copy the stack and the module into $WORK/tree"
mkdir -p "$WORK/tree"
# The stack's .terraform.lock.hcl comes along: init then installs the pinned
# providers (-lockfile=readonly fails rather than change them).
tar -C "$REPO" -cf - \
  --exclude .terraform --exclude 'terraform/modules/qod-kubernetes/.terraform.lock.hcl' \
  --exclude '*.tfstate*' --exclude '*.tfvars' \
  terraform/modules/qod-kubernetes terraform/onprem/kubernetes | tar -C "$WORK/tree" -xf -
[ -f "$STACK/.terraform.lock.hcl" ] || fail "the stack's .terraform.lock.hcl was not copied"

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
"${TF[@]}" init -input=false -lockfile=readonly >/dev/null
"${TF[@]}" apply -auto-approve -input=false -var-file="$WORK/smoke.tfvars"

step "both managers ready"
kubectl -n qod rollout status deploy/qod-quack-on-demand --timeout=300s
[ "$(kubectl -n qod get deploy qod-quack-on-demand -o jsonpath='{.status.readyReplicas}')" = 2 ]

step "manager egress narrowed to the API server addresses (not the 0.0.0.0/0 fallback)"
API_CIDRS="$(kubectl -n qod get networkpolicy qod-manager-egress -o jsonpath='{.spec.egress[0].to[*].ipBlock.cidr}')"
API_PORTS="$(kubectl -n qod get networkpolicy qod-manager-egress -o jsonpath='{.spec.egress[0].ports[*].port}')"
echo "API cidrs: $API_CIDRS  ports: $API_PORTS"
case " $API_CIDRS " in *" 0.0.0.0/0 "*) fail "endpoints data source fell back to 0.0.0.0/0" ;; esac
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
# it runs here. qod login goes to the REST API over a port-forward; qod sql
# then reaches the Flight SQL edge on 127.0.0.1:31338 through ServiceLB.
port_forward REST_PORT qod svc/qod-quack-on-demand 20900
PF="${PIDS[${#PIDS[@]}-1]}"
alive "$PF"
# HOME in the work dir: the qod profile never touches your own ~/.qod.
echo "$ADMIN_PASSWORD" | HOME="$WORK" qod login --url "http://127.0.0.1:$REST_PORT" --password-stdin
qsql() { alive "$PF"; echo "$ADMIN_PASSWORD" | HOME="$WORK" qod sql --tenant acme --pool bi --superuser "$1"; }
# qod sql reads the Flight SQL password from stdin when it is not a terminal.
# pool create returns before its query pod answers (first image pull): wait,
# at most 3 minutes, until a statement is routed to it.
for i in $(seq 1 36); do
  qsql "SELECT 1" >/dev/null 2>&1 && break
  [ "$i" = 36 ] && fail "pool bi never served a statement"
  sleep 5
done
qsql "CREATE TABLE t AS SELECT range AS id FROM range(1000)"
qsql "SELECT count(*) AS n FROM t" | grep -q 1000
stop_forwards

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
port_forward PROM_PORT qod-telemetry svc/qod-prometheus-server 80
PP="${PIDS[${#PIDS[@]}-1]}"
port_forward LOKI_PORT qod-telemetry svc/qod-loki 3100
PL="${PIDS[${#PIDS[@]}-1]}"
# One scrape (15 s) and one batch: retry for at most 3 minutes.
metrics=0 logs=0
for i in $(seq 1 36); do
  alive "$PP"; alive "$PL"
  [ "$metrics" = 1 ] || { curl -fsS --max-time 10 "http://127.0.0.1:$PROM_PORT/api/v1/query?query=count(%7Bjob%3D%22quack-on-demand%22%7D)" | grep -q '"result":\[{' && metrics=1; } || true
  [ "$logs" = 1 ] || { curl -fsS --max-time 10 -G "http://127.0.0.1:$LOKI_PORT/loki/api/v1/query_range" \
    --data-urlencode 'query={k8s_namespace_name="qod"}' --data-urlencode 'limit=1' | grep -q '"values":\[\[' && logs=1; } || true
  [ "$metrics$logs" = 11 ] && break
  sleep 5
done
[ "$metrics" = 1 ] || fail "no quack-on-demand series in Prometheus"
[ "$logs" = 1 ] || fail "no qod namespace logs in Loki"
echo "metrics and logs found after $(( (i - 1) * 5 )) s"
stop_forwards

step "Grafana reaches Prometheus and Loki through the telemetry NetworkPolicies"
GRAFANA_PASSWORD="$(eval "$("${TF[@]}" output -raw grafana_password_command)")"
port_forward GRAFANA_PORT qod-telemetry svc/qod-grafana 80
PG="${PIDS[${#PIDS[@]}-1]}"
for uid in prometheus-local loki-local; do
  for i in $(seq 1 12); do
    alive "$PG"
    curl -fsS --max-time 10 -u "admin:$GRAFANA_PASSWORD" "http://127.0.0.1:$GRAFANA_PORT/api/datasources/uid/$uid/health" \
      >"$WORK/ds.json" 2>/dev/null && grep -q '"status":"OK"' "$WORK/ds.json" && break
    [ "$i" = 12 ] && { cat "$WORK/ds.json" 2>/dev/null; fail "Grafana data source $uid is not healthy"; }
    sleep 5
  done
  echo "Grafana data source $uid: OK"
done
stop_forwards

step "a pod that is neither the collector nor Grafana cannot reach Prometheus"
# A plain pod in the qod namespace: no egress policy selects it, so only the
# telemetry namespace's ingress policies can stop it. curl exit 28 (timeout)
# or 7 (connection refused) counts; a DNS failure (6) or anything else does not.
kubectl -n qod apply -f - >/dev/null <<'POD'
apiVersion: v1
kind: Pod
metadata:
  name: telemetry-probe
spec:
  restartPolicy: Never
  containers:
    - name: probe
      image: curlimages/curl:8.11.1
      command: [curl]
      args: [-sS, -o, /dev/null, --connect-timeout, "10", --max-time, "10", "http://qod-prometheus-server.qod-telemetry.svc/-/ready"]
      resources: { requests: { cpu: 10m, memory: 16Mi } }
POD
with_timeout 180 bash -c 'until [ -n "$(kubectl -n qod get pod telemetry-probe -o jsonpath="{.status.containerStatuses[0].state.terminated.exitCode}")" ]; do sleep 2; done' \
  || fail "the probe pod never finished"
PROBE_EXIT="$(kubectl -n qod get pod telemetry-probe -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}')"
kubectl -n qod logs telemetry-probe || true
kubectl -n qod delete pod telemetry-probe --wait=false >/dev/null
case "$PROBE_EXIT" in
  28|7) echo "probe refused by policy (curl exit $PROBE_EXIT)" ;;
  0) fail "a pod outside the collector and Grafana reached Prometheus 9090" ;;
  *) fail "the probe failed with curl exit $PROBE_EXIT, not a timeout or refused connection" ;;
esac

ready_endpoints() {
  kubectl -n qod get endpointslices -l kubernetes.io/service-name=qod-client \
    -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{"\n"}{end}' | grep -c '^true$' || true
}

step "lose a manager: queries still succeed"
kubectl -n qod delete pod "$POD" --wait=false
# The query must run while only one manager serves: wait until the client
# Service has exactly one ready endpoint (the replacement takes longer).
for i in $(seq 1 60); do
  [ "$(ready_endpoints)" = 1 ] && break
  [ "$i" = 60 ] && fail "the client Service never had exactly one ready manager"
  sleep 1
done
echo "ready managers behind qod-client: $(ready_endpoints)"
[ "$(duck_count)" = 1000 ]

step "Pod Security: would the QoD namespace pass restricted?"
kubectl label --dry-run=server --overwrite ns qod pod-security.kubernetes.io/enforce=restricted 2>&1 | tee "$WORK/psa.txt"

step "allow-list: a range that excludes us is refused"
write_vars "192.0.2.0/24"
"${TF[@]}" apply -auto-approve -input=false -var-file="$WORK/smoke.tfvars" >/dev/null
# ServiceLB rolls its pods out with the new source ranges.
for i in $(seq 1 30); do
  SVCLB="$(kubectl -n kube-system get ds -o name | grep '/svclb-qod-client-' || true)"
  [ -n "$SVCLB" ] && kubectl -n kube-system get "$SVCLB" -o yaml | grep -q '192\.0\.2\.0/24' && break
  [ "$i" = 30 ] && fail "ServiceLB never picked up the new source ranges"
  sleep 2
done
kubectl -n kube-system rollout status "$SVCLB" --timeout=120s
# 120 s, not less: QoD 0.16.1 holds a Quack client's DETACH (also run at exit)
# for its 60 s read deadline, so even an admitted client needs over a minute
# to exit 0. A refused one fails within seconds.
if with_timeout 120 bash -c duck_count >/dev/null 2>"$WORK/refused.err"; then
  fail "a client outside flightsql_allowed_cidrs got through"
fi
# Only a refused connection or TLS handshake counts, not any failure.
if ! grep -Eq 'SSL connection failed|Could not establish connection|Connection refused|Connection reset|Connection timed out' "$WORK/refused.err"; then
  cat "$WORK/refused.err"
  fail "the client failed, but not with a refused connection"
fi
grep -Eo 'SSL connection failed|Could not establish connection|Connection refused|Connection reset|Connection timed out' "$WORK/refused.err" | head -1

step "PASS"
