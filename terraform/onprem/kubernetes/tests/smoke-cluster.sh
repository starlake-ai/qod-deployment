#!/usr/bin/env bash
# End-to-end check of terraform/onprem/kubernetes on an existing cluster (k3s,
# AKS, EKS, GKE, OVH MKS...): TLS clients through the load balancer, metrics
# and logs, the telemetry NetworkPolicies, manager failover, the allow-list
# and a clean destroy. It never deletes the cluster.
#
# Needs kubectl, terraform, duckdb, qod (uvx qod), openssl, curl, perl.
#
# Inputs (environment):
#   KUBECONFIG    required. A kubeconfig file for the target cluster; its
#                 current context is used. Refused when unset, when it lists
#                 several files, or when it is your ~/.kube/config.
#   CLIENT_CIDR   required. The range this machine's traffic comes from as the
#                 load balancer sees it: on a cloud, your public IP as /32
#                 (example 203.0.113.7/32). Becomes flightsql_allowed_cidrs.
#   TFVARS_EXTRA  optional. A tfvars file layered over the script's defaults:
#                 distribution (required by the stack unless you set it here,
#                 the default is "generic"), storage_class, lb_annotations,
#                 lb_snat_cidrs, postgres_pod_cidrs... It may not set
#                 kubeconfig_path or flightsql_allowed_cidrs, and every key
#                 must be a variable of the stack (Terraform only warns).
#   LB_HOST       optional. Address to reach the client load balancer on
#                 (ports 31338 and 9494). Default: the qod-client Service's
#                 status (IP or hostname).
#   DUCKDB        optional. DuckDB CLI (default: duckdb on PATH).
#   READY_TIMEOUT optional. Bound, in seconds, on every readiness, load
#                 balancer and teardown wait (default 900).
#   KEEP=1        skip teardown; the run prints its work directory and how to
#                 destroy the stack.
#
# The run never reads or writes Terraform files in this checkout: it copies the
# stack and the module into a temporary directory and keeps its state there.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../../../.." && pwd)"
READY_TIMEOUT="${READY_TIMEOUT:-900}"
export DUCKDB="${DUCKDB:-duckdb}"
STACK_NAMESPACES="qod qod-data qod-telemetry"
step() { printf '\n==> %s\n' "$*"; }
fail() { echo "FAIL: $*"; exit 1; }

# --- inputs ---------------------------------------------------------------------
abspath() { perl -MCwd=abs_path -e 'print abs_path($ARGV[0]) // ""' "$1"; }
[ -n "${KUBECONFIG:-}" ] || fail "set KUBECONFIG to the target cluster's kubeconfig file"
case "$KUBECONFIG" in *:*) fail "KUBECONFIG lists several files: point it at one file" ;; esac
[ -f "$KUBECONFIG" ] || fail "KUBECONFIG $KUBECONFIG is not a file"
KUBECONFIG="$(abspath "$KUBECONFIG")"
[ "$KUBECONFIG" != "$(abspath "$HOME/.kube/config")" ] || fail "KUBECONFIG is your ~/.kube/config: use a dedicated file"
export KUBECONFIG
[ -n "${CLIENT_CIDR:-}" ] || fail "set CLIENT_CIDR (your address as the load balancer sees it, for example 203.0.113.7/32)"
EXTRA=""
if [ -n "${TFVARS_EXTRA:-}" ]; then
  [ -f "$TFVARS_EXTRA" ] || fail "TFVARS_EXTRA $TFVARS_EXTRA is not a file"
  EXTRA="$(abspath "$TFVARS_EXTRA")"
  if grep -Eq '^[[:space:]]*(kubeconfig_path|flightsql_allowed_cidrs)[[:space:]]*=' "$EXTRA"; then
    fail "TFVARS_EXTRA may not set kubeconfig_path or flightsql_allowed_cidrs (the script owns them)"
  fi
  # Terraform only warns about a value for an undeclared variable, so a typo
  # (lb_annotation) would be dropped silently. Top-level keys only: nested
  # blocks, strings, comments and heredocs are skipped.
  DECLARED=" $(sed -n 's/^variable "\([^"]*\)".*/\1/p' "$REPO"/terraform/onprem/kubernetes/*.tf | tr '\n' ' ')"
  for key in $(perl -ne '
      if (defined $h) { undef $h if /^\s*\Q$h\E\s*$/; next }
      print "$1\n" if $d == 0 && /^\s*([A-Za-z_][A-Za-z0-9_-]*)\s*=(?!=)/;
      s/"(?:[^"\\]|\\.)*"//g; s/(?:#|\/\/).*//;
      $h = $1 if /<<-?\s*([A-Za-z_]\w*)\s*$/;
      $d += () = /[\{\[\(]/g; $d -= () = /[\}\]\)]/g;
    ' "$EXTRA"); do
    case "$DECLARED" in *" $key "*) ;; *) fail "TFVARS_EXTRA sets $key, which terraform/onprem/kubernetes does not declare" ;; esac
  done
fi
kubectl version >/dev/null || fail "cannot reach the cluster of $KUBECONFIG"
CONTEXT="$(kubectl config current-context)"
for ns in $STACK_NAMESPACES; do
  kubectl get namespace "$ns" >/dev/null 2>&1 && fail "namespace $ns already exists in $CONTEXT: this test needs a cluster without the stack"
done

WORK="$(mktemp -d)"
STACK="$WORK/tree/terraform/onprem/kubernetes"
TF=(terraform -chdir="$STACK")
PIDS=() # background port-forwards

# Var files, later ones win: the script's defaults, TFVARS_EXTRA, then the
# script's own kubeconfig and allow-list.
cat > "$WORK/defaults.tfvars" <<'EOF'
distribution         = "generic"
query_default_cpu    = "250m"
query_default_memory = "1Gi"
s3_volume_size       = "5Gi"
postgres_volume_size = "2Gi"
EOF
VARFILES=(-var-file="$WORK/defaults.tfvars")
[ -n "$EXTRA" ] && { cp "$EXTRA" "$WORK/extra.tfvars"; VARFILES+=(-var-file="$WORK/extra.tfvars"); }
VARFILES+=(-var-file="$WORK/smoke.tfvars")
write_vars() {
  cat > "$WORK/smoke.tfvars" <<EOF
kubeconfig_path         = "$KUBECONFIG"
flightsql_allowed_cidrs = ["$1"]
EOF
}

# --- helpers --------------------------------------------------------------------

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

# tcp_open HOST PORT: a TCP connection is accepted within 10 s. Not bash's
# /dev/tcp: macOS /bin/bash 3.2 is killed (SIGKILL) resolving some host names
# there (an EKS load balancer, github.com), so a hostname never counted as open.
# shellcheck disable=SC2016 # perl code
tcp_open() {
  with_timeout 10 perl -MIO::Socket::INET -e \
    'IO::Socket::INET->new(PeerAddr => $ARGV[0], PeerPort => $ARGV[1], Proto => "tcp", Timeout => 8) or exit 1' \
    "$1" "$2" 2>/dev/null
}
# tls_ok HOST PORT: a TLS handshake completes within 20 s (any certificate).
tls_ok() {
  with_timeout 20 openssl s_client -connect "$1:$2" </dev/null 2>/dev/null | grep -q 'BEGIN CERTIFICATE'
}

# Leftovers of the stack: namespaces, LoadBalancer Services and PVCs in them,
# and PVs claimed from them. "?" when the cluster cannot be listed (that never
# counts as gone). Cloud load balancers and disks go when these do.
stack_leftovers() {
  local ns_all svc pvc pv re
  re="^($(echo "$STACK_NAMESPACES" | tr ' ' '|'))\$"
  ns_all="$(kubectl get namespaces -o name 2>/dev/null)" || { echo "?"; return; }
  svc="$(kubectl get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null)" || { echo "?"; return; }
  pvc="$(kubectl get pvc -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null)" || { echo "?"; return; }
  pv="$(kubectl get pv -o jsonpath='{range .items[*]}{.spec.claimRef.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null)" || { echo "?"; return; }
  {
    printf '%s\n' "$ns_all" | sed 's#^namespace/##' | grep -E "$re" | sed 's#^#namespace/#' || true
    printf '%s\n' "$svc" | grep -E "^($(echo "$STACK_NAMESPACES" | tr ' ' '|'))/" | sed 's#^#service/#' || true
    printf '%s\n' "$pvc" | grep -E "^($(echo "$STACK_NAMESPACES" | tr ' ' '|'))/" | sed 's#^#pvc/#' || true
    printf '%s\n' "$pv" | grep -E "^($(echo "$STACK_NAMESPACES" | tr ' ' '|'))/" | sed 's#^[^/]*/#pv/#' || true
  } | tr '\n' ' '
}

# explain_stuck_lbs NAMESPACE/NAME...: for LoadBalancer Services that did not
# go, what identifies their cloud load balancers, and the cleanup to do by
# hand. Never strip the finalizer instead: the cloud load balancer, and its
# cost, would stay with nothing left to delete it.
explain_stuck_lbs() {
  local s
  echo "LoadBalancer Services that did not go:"
  for s in "$@"; do
    echo "  $s"
    kubectl -n "${s%%/*}" get svc "${s#*/}" -o json 2>/dev/null | perl -MJSON::PP -e '
      my $s = decode_json(join "", <STDIN>);
      my ($m, $a) = ($s->{metadata}, $s->{metadata}{annotations} // {});
      print "    uid: $m->{uid}\n";
      print "    deleting since: ", $m->{deletionTimestamp} // "not deleting", "\n";
      print "    finalizers: ", join(" ", @{ $m->{finalizers} // [] }) || "none", "\n";
      print "    address: ", $_->{ip} // $_->{hostname}, "\n" for @{ $s->{status}{loadBalancer}{ingress} // [] };
      print "    $_: $a->{$_}\n" for grep { /load-?balancer-(id|name)/i } sort keys %$a;
    ' || true
    kubectl -n "${s%%/*}" get events --field-selector "involvedObject.kind=Service,involvedObject.name=${s#*/}" \
      --sort-by=.lastTimestamp -o custom-columns='REASON:.reason,MESSAGE:.message' --no-headers 2>/dev/null \
      | tail -5 | sed 's/^/    event: /'
  done
  cat <<'EOF'
This script removes no finalizer and deletes no cloud resource. By hand:
  1. Delete each Service's cloud load balancer, and its floating IP if it
     has one, through your cloud's API or console; the address, the uid and
     the events above identify it. A load balancer stuck in PROVISIONING or
     ERROR (seen on OVH MKS) only goes that way: OVH Control Panel, Public
     Cloud > Load Balancer, or the OVH API.
  2. The cloud controller then finds it gone, releases the finalizer, and the
     Service goes: check with kubectl -n <namespace> get svc <name>.
EOF
}

# Destroy must succeed and remove every namespace, LoadBalancer Service, PVC
# and PV of the stack; the run fails if it did not. The cluster stays. Bounded:
# the provider gives up on a Service its cloud never releases, and the wait
# for leftovers stops after READY_TIMEOUT. A failed destroy keeps its state.
teardown() {
  local status=$? destroy_ok=1 left="" stuck i
  set +e
  stop_forwards
  if [ "${KEEP:-0}" = 1 ]; then
    echo "KEEP=1: the stack stays on $CONTEXT, its state in $WORK"
    echo "  clean up: ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
    exit "$status"
  fi
  step "teardown"
  if [ -f "$WORK/smoke.tfvars" ]; then
    if ! "${TF[@]}" destroy -auto-approve -input=false "${VARFILES[@]}" >"$WORK/destroy.log" 2>&1; then
      destroy_ok=0
      tail -40 "$WORK/destroy.log"
      # The state still holds what is left: one look is enough.
      left="$(stack_leftovers)"
    else
      # Namespaces, load balancers and disks go after destroy returns.
      for i in $(seq 1 $((READY_TIMEOUT / 5))); do
        left="$(stack_leftovers)"
        [ -z "$left" ] && break
        sleep 5
      done
    fi
  fi
  stuck="$(tr ' ' '\n' <<<"$left" | sed -n 's#^service/##p')"
  # shellcheck disable=SC2086 # one Service per word
  [ -n "$stuck" ] && explain_stuck_lbs $stuck
  if [ "$destroy_ok" = 0 ]; then
    # Without the state nothing could destroy the rest: keep it.
    echo "FAIL: terraform destroy failed; its state stays in $WORK"
    echo "  after the cleanup above, retry: ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
    exit 1
  fi
  rm -rf "$WORK"
  if [ -n "$left" ]; then echo "FAIL: left after destroy: $left"; exit 1; fi
  echo "teardown: destroy succeeded; no namespace, LoadBalancer Service, PVC or PV of the stack left"
  exit "$status"
}
trap teardown EXIT

# --- run --------------------------------------------------------------------------

step "copy the stack and the module into $WORK/tree (cluster: $CONTEXT)"
mkdir -p "$WORK/tree"
# The stack's .terraform.lock.hcl comes along: init then installs the pinned
# providers (-lockfile=readonly fails rather than change them).
tar -C "$REPO" -cf - \
  --exclude .terraform --exclude 'terraform/modules/qod-kubernetes/.terraform.lock.hcl' \
  --exclude '*.tfstate*' --exclude '*.tfvars' \
  terraform/modules/qod-kubernetes terraform/onprem/kubernetes | tar -C "$WORK/tree" -xf -
[ -f "$STACK/.terraform.lock.hcl" ] || fail "the stack's .terraform.lock.hcl was not copied"

step "apply (allowed: $CLIENT_CIDR)"
write_vars "$CLIENT_CIDR"
"${TF[@]}" init -input=false -lockfile=readonly >/dev/null
"${TF[@]}" apply -auto-approve -input=false "${VARFILES[@]}" 2>&1 | tee "$WORK/apply.log"
# A backstop for the key check above.
if grep -q 'undeclared variable' "$WORK/apply.log"; then
  fail "a var file sets a variable the stack does not declare (see the warning above)"
fi

step "every manager ready (at least 2)"
kubectl -n qod rollout status deploy/qod-quack-on-demand --timeout="${READY_TIMEOUT}s"
REPLICAS="$(kubectl -n qod get deploy qod-quack-on-demand -o jsonpath='{.spec.replicas}')"
[ "$REPLICAS" -ge 2 ] || fail "manager_replicas is $REPLICAS: the failover step needs 2 or more"
[ "$(kubectl -n qod get deploy qod-quack-on-demand -o jsonpath='{.status.readyReplicas}')" = "$REPLICAS" ]

step "manager egress narrowed to the API server addresses (not the 0.0.0.0/0 fallback)"
# The endpoints, for engines that filter after kube-proxy's DNAT, and the
# kubernetes Service ClusterIP, for those that filter before it (Amazon VPC
# CNI); nothing else.
API_CIDRS="$(kubectl -n qod get networkpolicy qod-manager-egress -o jsonpath='{.spec.egress[0].to[*].ipBlock.cidr}')"
API_PORTS="$(kubectl -n qod get networkpolicy qod-manager-egress -o jsonpath='{.spec.egress[0].ports[*].port}')"
EP_IPS="$(kubectl -n default get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[*].endpoints[*].addresses[*]}')"
EP_PORTS="$(kubectl -n default get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[*].ports[*].port}')"
SVC_IP="$(kubectl -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')"
echo "API cidrs: $API_CIDRS  ports: $API_PORTS  (kubernetes endpoints: $EP_IPS  ports: $EP_PORTS; ClusterIP: $SVC_IP)"
[ -n "$API_CIDRS" ] || fail "qod-manager-egress has no API rule"
for c in $API_CIDRS; do
  case "$c" in 0.0.0.0/0 | ::/0) fail "the API rule fell back to $c" ;; esac
  echo "$c" | grep -Eq '^(([0-9]{1,3}\.){3}[0-9]{1,3}/32|[0-9a-fA-F:]+/128)$' || fail "API cidr $c is not a single address"
  case " $EP_IPS $SVC_IP " in *" ${c%/*} "*) ;; *) fail "API cidr $c is neither a kubernetes endpoint nor its ClusterIP" ;; esac
done
for ip in $EP_IPS $SVC_IP; do
  case " $API_CIDRS " in *" $ip/32 "* | *" $ip/128 "*) ;; *) fail "API address $ip is not in qod-manager-egress" ;; esac
done
for p in $EP_PORTS; do
  case " $API_PORTS " in *" $p "*) ;; *) fail "API endpoint port $p is not in qod-manager-egress" ;; esac
done
case " $API_PORTS " in *" 443 "* | *" 6443 "*) ;; *) fail "neither 443 nor 6443 in the API ports" ;; esac

ADMIN_PASSWORD="$(eval "$("${TF[@]}" output -raw admin_password_command)")"
FPR="$("${TF[@]}" output -raw tls_cert_pem | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2)"

step "lb_annotations on the client Service"
# What the var files set, as Terraform reads them: the console prints the JSON
# as a quoted string.
WANT_ANN="$(echo 'jsonencode(var.lb_annotations)' | "${TF[@]}" console "${VARFILES[@]}")"
kubectl -n qod get svc qod-client -o json | perl -MJSON::PP -e '
  my $want = decode_json(JSON::PP->new->allow_nonref->decode($ARGV[0]));
  my $got = decode_json(join "", <STDIN>)->{metadata}{annotations} // {};
  my @bad = grep { !defined $got->{$_} || $got->{$_} ne $want->{$_} } sort keys %$want;
  print "missing or different on qod-client: @bad\n" if @bad;
  print "annotations: ", (join(" ", map { "$_=$want->{$_}" } sort keys %$want) || "none set"), "\n" unless @bad;
  exit(@bad ? 1 : 0);
' "$WANT_ANN" || fail "lb_annotations do not reach the client Service"

step "client load balancer address"
if [ -n "${LB_HOST:-}" ]; then
  LB="$LB_HOST"
else
  [ "$(kubectl -n qod get svc qod-client -o jsonpath='{.spec.type}')" = LoadBalancer ] \
    || fail "qod-client is not a LoadBalancer Service: set LB_HOST"
  LB=""
  for i in $(seq 1 $((READY_TIMEOUT / 5))); do
    LB="$(kubectl -n qod get svc qod-client -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
    [ -n "$LB" ] || LB="$(kubectl -n qod get svc qod-client -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
    [ -n "$LB" ] && break
    sleep 5
  done
  [ -n "$LB" ] || fail "qod-client got no load balancer address in ${READY_TIMEOUT} s"
fi
# A new cloud load balancer takes a while to resolve and to accept connections.
for i in $(seq 1 $((READY_TIMEOUT / 10))); do
  tcp_open "$LB" 9494 && tcp_open "$LB" 31338 && tls_ok "$LB" 9494 && tls_ok "$LB" 31338 && break
  [ "$i" = $((READY_TIMEOUT / 10)) ] && fail "$LB does not complete TLS on 9494 and 31338 within ${READY_TIMEOUT} s"
  sleep 10
done
echo "load balancer: $LB (TLS on 9494 and 31338)"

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
# then reaches the Flight SQL edge on $LB:31338 (QOD_HOST).
port_forward REST_PORT qod svc/qod-quack-on-demand 20900
PF="${PIDS[${#PIDS[@]}-1]}"
alive "$PF"
# HOME in the work dir: the qod profile never touches your own ~/.qod.
echo "$ADMIN_PASSWORD" | HOME="$WORK" qod login --url "http://127.0.0.1:$REST_PORT" --password-stdin
qsql() { alive "$PF"; echo "$ADMIN_PASSWORD" | HOME="$WORK" QOD_HOST="$LB" QOD_PORT=31338 qod sql --tenant acme --pool bi --superuser "$1"; }
# qod sql reads the Flight SQL password from stdin when it is not a terminal.
# pool create returns before its query pod answers (image pull, volume): wait
# until a statement is routed to it.
for i in $(seq 1 $((READY_TIMEOUT / 5))); do
  qsql "SELECT 1" >/dev/null 2>&1 && break
  [ "$i" = $((READY_TIMEOUT / 5)) ] && fail "pool bi never served a statement"
  sleep 5
done
qsql "CREATE TABLE t AS SELECT range AS id FROM range(1000)"
qsql "SELECT count(*) AS n FROM t" | grep -q 1000
stop_forwards

duck_count() {
  "$DUCKDB" -noheader -csv -c "INSTALL quack; LOAD quack;
    ATTACH 'quack:$LB:9494' AS qod (TYPE quack,
      TOKEN 'tenant=acme&pool=bi&user=admin&password=$ADMIN_PASSWORD&superuser=true',
      SSL_FINGERPRINT '$FPR');
    SELECT count(*) FROM qod.t;"
}
export -f duck_count
export ADMIN_PASSWORD FPR LB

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
# The image is pulled from Docker Hub: allow for a slow pull.
with_timeout "$READY_TIMEOUT" bash -c 'until [ -n "$(kubectl -n qod get pod telemetry-probe -o jsonpath="{.status.containerStatuses[0].state.terminated.exitCode}")" ]; do sleep 2; done' \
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
# The query must run while one manager fewer serves. With 2 managers that is
# exactly one ready endpoint; a cloud load balancer may still send a first
# connection to the lost one while its health check converges, so a failed
# attempt is retried, but only while that still holds.
WANT=$((REPLICAS - 1))
kubectl -n qod delete pod "$POD" --wait=false
for i in $(seq 1 60); do
  [ "$(ready_endpoints)" = "$WANT" ] && break
  [ "$i" = 60 ] && fail "the client Service never had exactly $WANT ready managers"
  sleep 1
done
ok=0
for attempt in 1 2 3 4 5; do
  [ "$(ready_endpoints)" = "$WANT" ] || fail "the replacement manager came back before a query succeeded"
  echo "ready managers behind qod-client: $WANT (attempt $attempt)"
  if [ "$(with_timeout 150 bash -c duck_count 2>"$WORK/failover.err")" = 1000 ]; then ok=1; break; fi
  cat "$WORK/failover.err"
  sleep 5
done
[ "$ok" = 1 ] || fail "no query succeeded with one manager lost"

step "Pod Security: would the QoD namespace pass restricted?"
kubectl label --dry-run=server --overwrite ns qod pod-security.kubernetes.io/enforce=restricted 2>&1 | tee "$WORK/psa.txt"

step "allow-list: a range that excludes us is refused"
write_vars "192.0.2.0/24"
"${TF[@]}" apply -auto-approve -input=false "${VARFILES[@]}" >/dev/null
SVCLB="$(kubectl -n kube-system get ds -o name 2>/dev/null | grep '/svclb-qod-client-' || true)"
if [ -n "$SVCLB" ]; then
  # k3s ServiceLB: its DaemonSet rolls out with the new source ranges.
  for i in $(seq 1 30); do
    kubectl -n kube-system get "$SVCLB" -o yaml | grep -q '192\.0\.2\.0/24' && break
    [ "$i" = 30 ] && fail "ServiceLB never picked up the new source ranges"
    sleep 2
  done
  kubectl -n kube-system rollout status "$SVCLB" --timeout=120s
else
  [ "$(kubectl -n qod get svc qod-client -o jsonpath='{.spec.loadBalancerSourceRanges[*]}')" = "192.0.2.0/24" ] \
    || fail "qod-client does not carry loadBalancerSourceRanges 192.0.2.0/24"
fi
# A cloud load balancer reprograms its source ranges with some delay: wait,
# bounded, until a TLS handshake through it fails, without a DuckDB client
# (an admitted one needs over a minute to exit, see below).
for i in $(seq 1 $((READY_TIMEOUT / 10))); do
  tls_ok "$LB" 9494 || break
  [ "$i" = $((READY_TIMEOUT / 10)) ] && fail "a TLS client outside flightsql_allowed_cidrs still completes a handshake after ${READY_TIMEOUT} s"
  sleep 10
done
echo "TLS handshake on $LB:9494 refused after about $(( (i - 1) * 10 )) s"
tls_ok "$LB" 31338 && fail "Flight SQL 31338 still completes a TLS handshake from outside the allowed range"
# Then DuckDB itself must fail, and for the right reason. 150 s, not less:
# QoD 0.16.1 holds a Quack client's DETACH (also run at exit) for its 60 s read
# deadline, so even an admitted client needs over a minute to exit 0.
REFUSED='SSL connection failed|Could not establish connection|Connection refused|Connection reset|Connection timed out|Connection timeout'
set +e
with_timeout 150 bash -c duck_count >/dev/null 2>"$WORK/refused.err"
DUCK_STATUS=$?
set -e
[ "$DUCK_STATUS" = 0 ] && fail "a client outside flightsql_allowed_cidrs got through"
if grep -Eq "$REFUSED" "$WORK/refused.err"; then
  echo "DuckDB refused: $(grep -Eo "$REFUSED" "$WORK/refused.err" | head -1)"
elif [ "$DUCK_STATUS" = 124 ] && [ ! -s "$WORK/refused.err" ] && ! tcp_open "$LB" 9494; then
  # A load balancer that drops the packets: DuckDB waits on connect and is cut.
  echo "DuckDB refused: connect timeout (no TCP connection to $LB:9494)"
else
  cat "$WORK/refused.err"
  fail "the client failed (status $DUCK_STATUS), but not with a refused connection"
fi

step "PASS"
