# shellcheck shell=bash
# shellcheck source-path=SCRIPTDIR
# Cluster checks shared by the smoke tests of every stack that calls the
# qod-kubernetes module: terraform/onprem/kubernetes/tests/smoke-cluster.sh
# and each cloud stack's tests/smoke.sh. Source it; it defines functions
# only and runs nothing. The calling script owns the order of the checks,
# its apply, its teardown and its EXIT trap; the interface is described in
# the module README, section "Smoke-test library".
#
# Teardown, owned by the caller: a stack whose cluster survives (on-prem)
# destroys, then waits with smoke_wait_no_leftovers. A cloud stack, whose
# destroy also removes the cluster, runs stop_forwards, destroys
# -target=module.qod first, waits with smoke_wait_no_leftovers (and calls
# explain_stuck_lbs on the service/ entries of LEFT if it fails), so the
# load balancers and disks go while the cluster still runs, then destroys
# the rest and proves the cloud side empty with its own CLI.
#
# The caller sets, before calling any smoke_* check:
#   REPO             the repository root (smoke_copy_tree, smoke_check_tfvars)
#   WORK             a private temporary directory (logs, the qod profile)
#   TF               array: the terraform command for the copied stack, for
#                    example (terraform -chdir="$WORK/tree/terraform/aws/kubernetes")
#   VARFILES         array: the -var-file= arguments of every apply
#   READY_TIMEOUT    seconds, the bound on every wait
#   DUCKDB           the DuckDB CLI, exported
#   STACK_NAMESPACES namespaces the stack owns, space-separated
#   KUBECONFIG       a dedicated kubeconfig file (smoke_require_kubeconfig)
#   NS, TNS          optional: the QoD and telemetry namespaces (default qod
#                    and qod-telemetry, the module defaults)
# For smoke_allow_list, the caller defines either apply_allowed CIDR (re-applies
# its stack with flightsql_allowed_cidrs = [CIDR]) or write_vars CIDR (writes
# the var file that sets it; the library then runs "${TF[@]}" apply).
#
# The stack re-exports the module outputs admin_password_command and
# tls_cert_pem and, with Grafana, grafana_password_command.
#
# Error handling: the caller runs under set -euo pipefail and calls every
# check as a plain command, never inside if, while, ! or a || / && list.
# Most checks end on a bare test or pipeline and rely on errexit to stop the
# run there; inside a condition bash turns errexit off, and a failed check
# would pass. fail exits the script. smoke_allow_list turns errexit off
# around the one DuckDB call that must fail and leaves it on when it returns.
#
# Besides the variables the README lists as set by each function, the
# library sets these globals: PIDS (background port-forwards), PF (the REST
# port-forward of smoke_flightsql and smoke_sql), REST_PORT, PROM_PORT,
# LOKI_PORT and GRAFANA_PORT (local ports of the forwards). Every check
# prints a "==> " step line except smoke_read_credentials and smoke_sql.
#
# Needs kubectl, terraform, duckdb, qod (uvx qod), openssl, curl, perl.

PIDS=() # background port-forwards
NS="${NS:-qod}"
TNS="${TNS:-qod-telemetry}"
export NS TNS # the probe's inner bash reads NS

step() { printf '\n==> %s\n' "$*"; }
fail() { echo "FAIL: $*"; exit 1; }
abspath() { perl -MCwd=abs_path -e 'print abs_path($ARGV[0]) // ""' "$1"; }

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
# counts as gone). Cloud load balancers and disks go when these do. "?" and
# status 1 when STACK_NAMESPACES is unset or empty: nothing would match, and
# an empty listing must never mean gone.
stack_leftovers() {
  local ns_all svc pvc pv re
  if [[ "${STACK_NAMESPACES:-}" != *[![:space:]]* ]]; then
    echo "stack_leftovers: STACK_NAMESPACES is empty" >&2
    echo "?"
    return 1
  fi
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

# smoke_wait_no_leftovers: after a successful destroy, wait at most
# READY_TIMEOUT for stack_leftovers to be empty. Sets LEFT, the last listing;
# returns 1 if something is left. A cloud stack calls it after destroying
# module.qod alone, while its cluster still runs, then destroys the rest.
# Without STACK_NAMESPACES it sets LEFT to "?" and returns 1 at once.
smoke_wait_no_leftovers() {
  local i
  LEFT=""
  if [[ "${STACK_NAMESPACES:-}" != *[![:space:]]* ]]; then
    echo "smoke_wait_no_leftovers: STACK_NAMESPACES is empty" >&2
    LEFT="?"
    return 1
  fi
  for i in $(seq 1 $((READY_TIMEOUT / 5))); do
    LEFT="$(stack_leftovers)"
    [ -z "$LEFT" ] && return 0
    sleep 5
  done
  return 1
}

# --- inputs ---------------------------------------------------------------------

# smoke_require_kubeconfig: KUBECONFIG is one existing file, never
# ~/.kube/config; made absolute and exported. Reads nothing in it: whether it
# reaches its cluster is smoke_require_fresh_cluster's check.
smoke_require_kubeconfig() {
  [ -n "${KUBECONFIG:-}" ] || fail "set KUBECONFIG to the target cluster's kubeconfig file"
  case "$KUBECONFIG" in *:*) fail "KUBECONFIG lists several files: point it at one file" ;; esac
  [ -f "$KUBECONFIG" ] || fail "KUBECONFIG $KUBECONFIG is not a file"
  KUBECONFIG="$(abspath "$KUBECONFIG")"
  [ "$KUBECONFIG" != "$(abspath "$HOME/.kube/config")" ] || fail "KUBECONFIG is your ~/.kube/config: use a dedicated file"
  export KUBECONFIG
}

# smoke_check_tfvars FILE STACK_DIR [OWNED_KEY...]: every top-level key FILE
# sets is a variable declared in $REPO/STACK_DIR/*.tf (Terraform only warns
# about an undeclared one, so a typo would be dropped silently), and none is
# an OWNED_KEY (a variable the calling script sets itself). Top-level keys
# only: nested blocks, strings, comments and heredocs are skipped.
smoke_check_tfvars() {
  local file="$1" dir="$2" declared key owned
  shift 2
  for owned in "$@"; do
    if grep -Eq "^[[:space:]]*${owned}[[:space:]]*=" "$file"; then
      fail "$file may not set $owned (the script owns it)"
    fi
  done
  declared=" $(sed -n 's/^variable "\([^"]*\)".*/\1/p' "$REPO/$dir"/*.tf | tr '\n' ' ')"
  for key in $(perl -ne '
      if (defined $h) { undef $h if /^\s*\Q$h\E\s*$/; next }
      print "$1\n" if $d == 0 && /^\s*([A-Za-z_][A-Za-z0-9_-]*)\s*=(?!=)/;
      s/"(?:[^"\\]|\\.)*"//g; s/(?:#|\/\/).*//;
      $h = $1 if /<<-?\s*([A-Za-z_]\w*)\s*$/;
      $d += () = /[\{\[\(]/g; $d -= () = /[\}\]\)]/g;
    ' "$file"); do
    case "$declared" in *" $key "*) ;; *) fail "$file sets $key, which $dir does not declare" ;; esac
  done
}

# smoke_copy_tree PATH...: copies these repository paths (the stack, the
# module, the cloud's own modules) into $WORK/tree, without state, tfvars or
# .terraform, so the run never touches the checkout. The first PATH is the
# stack: its .terraform.lock.hcl comes along, and init -lockfile=readonly then
# installs exactly the pinned providers.
smoke_copy_tree() {
  mkdir -p "$WORK/tree"
  tar -C "$REPO" -cf - \
    --exclude .terraform --exclude 'terraform/modules/qod-kubernetes/.terraform.lock.hcl' \
    --exclude '*.tfstate*' --exclude '*.tfvars' \
    "$@" | tar -C "$WORK/tree" -xf -
  [ -f "$WORK/tree/$1/.terraform.lock.hcl" ] || fail "the stack's .terraform.lock.hcl was not copied"
}

# smoke_require_fresh_cluster: the cluster answers and holds none of
# STACK_NAMESPACES. Sets CONTEXT.
smoke_require_fresh_cluster() {
  local ns
  kubectl version >/dev/null || fail "cannot reach the cluster of $KUBECONFIG"
  CONTEXT="$(kubectl config current-context)"
  for ns in $STACK_NAMESPACES; do
    kubectl get namespace "$ns" >/dev/null 2>&1 && fail "namespace $ns already exists in $CONTEXT: this test needs a cluster without the stack"
  done
  return 0
}

# --- checks, in the order smoke-cluster.sh runs them -----------------------------

# smoke_managers_ready: every manager ready, at least 2. Sets REPLICAS.
smoke_managers_ready() {
  step "every manager ready (at least 2)"
  kubectl -n "$NS" rollout status deploy/qod-quack-on-demand --timeout="${READY_TIMEOUT}s"
  REPLICAS="$(kubectl -n "$NS" get deploy qod-quack-on-demand -o jsonpath='{.spec.replicas}')"
  [ "$REPLICAS" -ge 2 ] || fail "manager_replicas is $REPLICAS: the failover step needs 2 or more"
  [ "$(kubectl -n "$NS" get deploy qod-quack-on-demand -o jsonpath='{.status.readyReplicas}')" = "$REPLICAS" ]
}

# smoke_api_egress MODE: the managers' API egress rule (qod-manager-egress,
# rule 0). MODE:
#   endpoints  narrowed to exactly the kubernetes endpoints plus the Service
#              ClusterIP, each a /32 or /128, on the endpoints' ports and 443
#              or 6443 (on-prem, GKE, OVH MKS)
#   clusterip  narrowed to exactly the kubernetes Service ClusterIP, on 443
#              (EKS, whose VPC CNI filters before kube-proxy's DNAT)
#   skip       not narrowed: the module default (every address) is kept, as
#              on AKS; checks only that the policy has an egress rule, that
#              rule 0 lists ipBlock peers (a rule with no to opens every
#              destination), that none of them is 169.254.169.254/32, and that
#              every CIDR holding that instance metadata address lists it in
#              except
smoke_api_egress() {
  local mode="${1:-endpoints}" api_cidrs api_ports ep_ips ep_ports svc_ip c ip p
  if [ "$mode" = skip ]; then
    step "manager egress: the module default kept (not narrowed), IMDS excluded"
    kubectl -n "$NS" get networkpolicy qod-manager-egress -o json | perl -MJSON::PP -e '
      my $egress = decode_json(join "", <STDIN>)->{spec}{egress} // [];
      if (!@$egress) { print "FAIL: qod-manager-egress has no egress rule\n"; exit 1 }
      my $to = $egress->[0]{to} // [];
      if (!@$to) { print "FAIL: the API rule (rule 0) has no to: it opens every destination, 169.254.169.254 included\n"; exit 1 }
      my @blocks = map { $_->{ipBlock} // () } @$to;
      if (!@blocks) { print "FAIL: the API rule (rule 0) has no ipBlock peer\n"; exit 1 }
      my $imds = unpack("N", pack("C4", 169, 254, 169, 254));
      my (@bad, @open);
      for my $b (@blocks) {
        my ($net, $len) = split m{/}, $b->{cidr};
        next if $net =~ /:/;
        my $mask = $len == 0 ? 0 : (0xFFFFFFFF << (32 - $len)) & 0xFFFFFFFF;
        next if (unpack("N", pack("C4", split /\./, $net)) & $mask) != ($imds & $mask);
        if ($len == 32) { push @open, $b->{cidr}; next }
        push @bad, $b->{cidr} unless grep { $_ eq "169.254.169.254/32" } @{ $b->{except} // [] };
      }
      print "API cidrs: ", join(" ", map { $_->{cidr} } @blocks), "\n";
      if (@open) { print "FAIL: the API rule opens the instance metadata service: @open\n"; exit 1 }
      if (@bad) { print "FAIL: these API rule CIDRs hold 169.254.169.254 without excepting it: @bad\n"; exit 1 }
    ' || exit 1
    echo "not narrowed: every address but the instance metadata service"
    return 0
  fi
  step "manager egress narrowed to the API server addresses (not the 0.0.0.0/0 fallback)"
  api_cidrs="$(kubectl -n "$NS" get networkpolicy qod-manager-egress -o jsonpath='{.spec.egress[0].to[*].ipBlock.cidr}')"
  api_ports="$(kubectl -n "$NS" get networkpolicy qod-manager-egress -o jsonpath='{.spec.egress[0].ports[*].port}')"
  ep_ips="$(kubectl -n default get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[*].endpoints[*].addresses[*]}')"
  ep_ports="$(kubectl -n default get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[*].ports[*].port}')"
  svc_ip="$(kubectl -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')"
  echo "API cidrs: $api_cidrs  ports: $api_ports  (kubernetes endpoints: $ep_ips  ports: $ep_ports; ClusterIP: $svc_ip)"
  [ -n "$api_cidrs" ] || fail "qod-manager-egress has no API rule"
  for c in $api_cidrs; do
    case "$c" in 0.0.0.0/0 | ::/0) fail "the API rule fell back to $c" ;; esac
  done
  case "$mode" in
    endpoints)
      # The endpoints, for engines that filter after kube-proxy's DNAT, and the
      # kubernetes Service ClusterIP, for those that filter before it (Amazon VPC
      # CNI); nothing else.
      for c in $api_cidrs; do
        echo "$c" | grep -Eq '^(([0-9]{1,3}\.){3}[0-9]{1,3}/32|[0-9a-fA-F:]+/128)$' || fail "API cidr $c is not a single address"
        case " $ep_ips $svc_ip " in *" ${c%/*} "*) ;; *) fail "API cidr $c is neither a kubernetes endpoint nor its ClusterIP" ;; esac
      done
      for ip in $ep_ips $svc_ip; do
        case " $api_cidrs " in *" $ip/32 "* | *" $ip/128 "*) ;; *) fail "API address $ip is not in qod-manager-egress" ;; esac
      done
      for p in $ep_ports; do
        case " $api_ports " in *" $p "*) ;; *) fail "API endpoint port $p is not in qod-manager-egress" ;; esac
      done
      ;;
    clusterip)
      [ "$api_cidrs" = "$svc_ip/32" ] || [ "$api_cidrs" = "$svc_ip/128" ] \
        || fail "qod-manager-egress opens $api_cidrs, not the kubernetes ClusterIP $svc_ip alone"
      case " $api_ports " in *" 443 "*) ;; *) fail "443 is not in the API ports" ;; esac
      ;;
    *) fail "smoke_api_egress: unknown mode $mode (endpoints, clusterip or skip)" ;;
  esac
  case " $api_ports " in *" 443 "* | *" 6443 "*) ;; *) fail "neither 443 nor 6443 in the API ports" ;; esac
}

# smoke_read_credentials: ADMIN_PASSWORD and FPR (the managers' certificate
# fingerprint) from the stack's outputs.
smoke_read_credentials() {
  ADMIN_PASSWORD="$(eval "$("${TF[@]}" output -raw admin_password_command)")"
  FPR="$("${TF[@]}" output -raw tls_cert_pem | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2)"
}

# smoke_lb_annotations [EXPRESSION]: the annotations the stack means to put on
# the client Service are there. EXPRESSION is a terraform console expression
# that yields their JSON (default: jsonencode(var.lb_annotations)).
smoke_lb_annotations() {
  local want
  step "lb_annotations on the client Service"
  # What the var files set, as Terraform reads them: the console prints the JSON
  # as a quoted string.
  want="$(echo "${1:-jsonencode(var.lb_annotations)}" | "${TF[@]}" console "${VARFILES[@]}")"
  kubectl -n "$NS" get svc qod-client -o json | perl -MJSON::PP -e '
    my $want = decode_json(JSON::PP->new->allow_nonref->decode($ARGV[0]));
    my $got = decode_json(join "", <STDIN>)->{metadata}{annotations} // {};
    my @bad = grep { !defined $got->{$_} || $got->{$_} ne $want->{$_} } sort keys %$want;
    print "missing or different on qod-client: @bad\n" if @bad;
    print "annotations: ", (join(" ", map { "$_=$want->{$_}" } sort keys %$want) || "none set"), "\n" unless @bad;
    exit(@bad ? 1 : 0);
  ' "$want" || fail "lb_annotations do not reach the client Service"
}

# smoke_lb_address: LB is the client load balancer (LB_HOST when set), and it
# completes TLS on 9494 and 31338.
smoke_lb_address() {
  local i
  step "client load balancer address"
  if [ -n "${LB_HOST:-}" ]; then
    LB="$LB_HOST"
  else
    [ "$(kubectl -n "$NS" get svc qod-client -o jsonpath='{.spec.type}')" = LoadBalancer ] \
      || fail "qod-client is not a LoadBalancer Service: set LB_HOST"
    LB=""
    for i in $(seq 1 $((READY_TIMEOUT / 5))); do
      LB="$(kubectl -n "$NS" get svc qod-client -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
      [ -n "$LB" ] || LB="$(kubectl -n "$NS" get svc qod-client -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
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
}

# smoke_client_lb: smoke_read_credentials then smoke_lb_address. Sets
# ADMIN_PASSWORD, FPR and LB.
smoke_client_lb() {
  smoke_read_credentials
  smoke_lb_address
}

in_manager() { kubectl -n "$NS" exec -i "$POD" -- "$@"; }

# smoke_tenant_pool: tenant acme, database lake, pool bi, created from inside
# one manager (POD).
smoke_tenant_pool() {
  step "tenant, database and pool, from inside one manager"
  # One pod for every call: qod login stores its session in that pod's home.
  POD="$(kubectl -n "$NS" get pod -l app.kubernetes.io/name=quack-on-demand -o jsonpath='{.items[0].metadata.name}')"
  echo "$ADMIN_PASSWORD" | in_manager qod login --url http://127.0.0.1:20900 --password-stdin
  in_manager qod tenant create acme --display-name Acme
  in_manager qod database create --tenant acme --name lake
  in_manager qod pool create --tenant acme --db acme_lake --pool bi --size 1 --dual 1
}

# qsql SQL: one statement as superuser of acme/bi through $LB:31338, while
# the REST port-forward PF of smoke_flightsql or smoke_sql runs.
qsql() { alive "$PF"; echo "$ADMIN_PASSWORD" | HOME="$WORK" QOD_HOST="$LB" QOD_PORT=31338 qod sql --tenant acme --pool bi --superuser "$1"; }

# smoke_flightsql: once pool bi serves, a table t of 1000 rows written and
# counted through the load balancer's Flight SQL port.
smoke_flightsql() {
  local i rows
  step "Flight SQL through the load balancer: create a table, count it"
  # qod sql needs the ADBC Flight SQL driver, which the manager image leaves out:
  # it runs here. qod login goes to the REST API over a port-forward; qod sql
  # then reaches the Flight SQL edge on $LB:31338 (QOD_HOST).
  port_forward REST_PORT "$NS" svc/qod-quack-on-demand 20900
  PF="${PIDS[${#PIDS[@]}-1]}"
  alive "$PF"
  # HOME in the work dir: the qod profile never touches your own ~/.qod.
  echo "$ADMIN_PASSWORD" | HOME="$WORK" qod login --url "http://127.0.0.1:$REST_PORT" --password-stdin
  # qod sql reads the Flight SQL password from stdin when it is not a terminal.
  # pool create returns before its query pod answers (image pull, volume): wait
  # until statements are routed to it. Each manager probes the new node on its
  # own, and the load balancer spreads connections over the managers, so one
  # success proves only one manager is ready: require 6 in a row.
  local ok=0
  for i in $(seq 1 $((READY_TIMEOUT / 5))); do
    if qsql "SELECT 1" >/dev/null 2>&1; then
      ok=$((ok + 1))
      [ "$ok" -ge 6 ] && break
      continue
    fi
    ok=0
    [ "$i" = $((READY_TIMEOUT / 5)) ] && fail "pool bi never served a statement"
    sleep 5
  done
  [ "$ok" -ge 6 ] || fail "pool bi never served 6 statements in a row"
  # A manager that has not seen the node yet answers "no node with role ...":
  # retry the write for up to 2 minutes, then fail with its error.
  local out
  for i in $(seq 1 24); do
    if out="$(qsql "CREATE OR REPLACE TABLE t AS SELECT range AS id FROM range(1000)" 2>&1)"; then
      break
    fi
    case "$out" in
      *"no node with role"*) [ "$i" = 24 ] && fail "CREATE TABLE t: $out"; sleep 5 ;;
      *) fail "CREATE TABLE t: $out" ;;
    esac
  done
  # The table prints one number, the count (qod's row footer goes to stderr).
  # The count can land on a manager that has not seen the node yet: retry it
  # on that error only, like the write.
  # qod prints the table on stdout and its row footer on stderr: keep them apart.
  local count_out count_err="$WORK/count.err"
  for i in $(seq 1 24); do
    if count_out="$(qsql "SELECT count(*) AS n FROM t" 2>"$count_err")"; then
      break
    fi
    case "$(cat "$count_err")" in
      *"no node with role"*) [ "$i" = 24 ] && fail "SELECT count(*) FROM t: $(cat "$count_err")"; sleep 5 ;;
      *) fail "SELECT count(*) FROM t: $(cat "$count_err")" ;;
    esac
  done
  rows="$(printf '%s\n' "$count_out" | { grep -Eo '[0-9]+' || true; } | tr '\n' ' ')"
  [ "$rows" = "1000 " ] || fail "SELECT count(*) FROM t printed '${rows% }', not 1000"
  stop_forwards
}

# smoke_sql SQL: runs one statement in acme/bi through the load balancer's
# Flight SQL port (after smoke_flightsql) and prints its result.
smoke_sql() {
  port_forward REST_PORT "$NS" svc/qod-quack-on-demand 20900
  PF="${PIDS[${#PIDS[@]}-1]}"
  echo "$ADMIN_PASSWORD" | HOME="$WORK" qod login --url "http://127.0.0.1:$REST_PORT" --password-stdin >/dev/null
  qsql "$1"
  stop_forwards
}

duck_count() {
  "$DUCKDB" -noheader -csv -c "INSTALL quack; LOAD quack;
    ATTACH 'quack:$LB:9494' AS qod (TYPE quack,
      TOKEN 'tenant=acme&pool=bi&user=admin&password=$ADMIN_PASSWORD&superuser=true',
      SSL_FINGERPRINT '$FPR');
    SELECT count(*) FROM qod.t;"
}

# smoke_quack_tls: DuckDB counts the table over Quack, with TLS pinned to FPR.
smoke_quack_tls() {
  export -f duck_count
  export ADMIN_PASSWORD FPR LB
  step "DuckDB over Quack with TLS, through the load balancer"
  [ "$(duck_count)" = 1000 ]
}

# smoke_in_cluster_telemetry [metrics]: QoD's series reach the in-cluster
# Prometheus and, unless "metrics" is given (ovh with Logs Data Platform), the
# manager logs reach Loki. in_cluster and ovh only.
smoke_in_cluster_telemetry() {
  local metrics=0 logs=0 i pp pl=""
  if [ "${1:-}" = metrics ]; then
    step "QoD metrics in Prometheus"
    logs=1
  else
    step "QoD metrics in Prometheus, manager logs in Loki"
  fi
  port_forward PROM_PORT "$TNS" svc/qod-prometheus-server 80
  pp="${PIDS[${#PIDS[@]}-1]}"
  if [ "$logs" = 0 ]; then
    port_forward LOKI_PORT "$TNS" svc/qod-loki 3100
    pl="${PIDS[${#PIDS[@]}-1]}"
  fi
  # One scrape (15 s) and one batch: retry for at most 3 minutes.
  for i in $(seq 1 36); do
    alive "$pp"; [ -z "$pl" ] || alive "$pl"
    [ "$metrics" = 1 ] || { curl -fsS --max-time 10 "http://127.0.0.1:$PROM_PORT/api/v1/query?query=count(%7Bjob%3D%22quack-on-demand%22%7D)" | grep -q '"result":\[{' && metrics=1; } || true
    [ "$logs" = 1 ] || { curl -fsS --max-time 10 -G "http://127.0.0.1:$LOKI_PORT/loki/api/v1/query_range" \
      --data-urlencode "query={k8s_namespace_name=\"$NS\"}" --data-urlencode 'limit=1' | grep -q '"values":\[\[' && logs=1; } || true
    [ "$metrics$logs" = 11 ] && break
    sleep 5
  done
  [ "$metrics" = 1 ] || fail "no quack-on-demand series in Prometheus"
  [ "$logs" = 1 ] || fail "no $NS namespace logs in Loki"
  if [ -n "$pl" ]; then
    echo "metrics and logs found after $(( (i - 1) * 5 )) s"
  else
    echo "metrics found after $(( (i - 1) * 5 )) s"
  fi
  stop_forwards
}

# smoke_grafana_datasources [UID...]: Grafana reaches each data source
# (default: prometheus-local loki-local) through the telemetry NetworkPolicies.
# in_cluster and ovh only; ovh with Logs Data Platform passes prometheus-local.
smoke_grafana_datasources() {
  local uids="${*:-prometheus-local loki-local}" pg uid i
  step "Grafana reaches $(echo "$uids" | sed -e 's/prometheus-local/Prometheus/' -e 's/loki-local/Loki/' -e 's/ / and /') through the telemetry NetworkPolicies"
  GRAFANA_PASSWORD="$(eval "$("${TF[@]}" output -raw grafana_password_command)")"
  port_forward GRAFANA_PORT "$TNS" svc/qod-grafana 80
  pg="${PIDS[${#PIDS[@]}-1]}"
  for uid in $uids; do
    for i in $(seq 1 12); do
      alive "$pg"
      curl -fsS --max-time 10 -u "admin:$GRAFANA_PASSWORD" "http://127.0.0.1:$GRAFANA_PORT/api/datasources/uid/$uid/health" \
        >"$WORK/ds.json" 2>/dev/null && grep -q '"status":"OK"' "$WORK/ds.json" && break
      [ "$i" = 12 ] && { cat "$WORK/ds.json" 2>/dev/null; fail "Grafana data source $uid is not healthy"; }
      sleep 5
    done
    echo "Grafana data source $uid: OK"
  done
  stop_forwards
}

# smoke_telemetry_probe: a pod that is neither the collector nor Grafana
# cannot reach Prometheus. in_cluster and ovh only.
smoke_telemetry_probe() {
  local probe_exit
  step "a pod that is neither the collector nor Grafana cannot reach Prometheus"
  # A plain pod in the qod namespace: no egress policy selects it, so only the
  # telemetry namespace's ingress policies can stop it. curl exit 28 (timeout)
  # or 7 (connection refused) counts; a DNS failure (6) or anything else does not.
  kubectl -n "$NS" apply -f - >/dev/null <<POD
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
      args: [-sS, -o, /dev/null, --connect-timeout, "10", --max-time, "10", "http://qod-prometheus-server.${TNS}.svc/-/ready"]
      resources: { requests: { cpu: 10m, memory: 16Mi } }
POD
  # The image is pulled from Docker Hub: allow for a slow pull.
  # shellcheck disable=SC2016 # expanded by the inner bash
  with_timeout "$READY_TIMEOUT" bash -c 'until [ -n "$(kubectl -n "$NS" get pod telemetry-probe -o jsonpath="{.status.containerStatuses[0].state.terminated.exitCode}")" ]; do sleep 2; done' \
    || fail "the probe pod never finished"
  probe_exit="$(kubectl -n "$NS" get pod telemetry-probe -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}')"
  kubectl -n "$NS" logs telemetry-probe || true
  kubectl -n "$NS" delete pod telemetry-probe --wait=false >/dev/null
  case "$probe_exit" in
    28|7) echo "probe refused by policy (curl exit $probe_exit)" ;;
    0) fail "a pod outside the collector and Grafana reached Prometheus 9090" ;;
    *) fail "the probe failed with curl exit $probe_exit, not a timeout or refused connection" ;;
  esac
}

# smoke_in_cluster_telemetry_checks [loki|ldp]: the in-cluster telemetry
# checks, in_cluster and ovh only, in smoke-cluster.sh's order:
# smoke_in_cluster_telemetry, smoke_grafana_datasources, smoke_telemetry_probe.
# loki (default): metrics in Prometheus, logs in Loki, both Grafana data
# sources. ldp (ovh with Logs Data Platform): Prometheus and its data source
# only; the stack checks LDP with its own query.
smoke_in_cluster_telemetry_checks() {
  case "${1:-loki}" in
    loki)
      smoke_in_cluster_telemetry
      smoke_grafana_datasources prometheus-local loki-local
      ;;
    ldp)
      smoke_in_cluster_telemetry metrics
      smoke_grafana_datasources prometheus-local
      ;;
    *) fail "smoke_in_cluster_telemetry_checks: unknown mode $1 (loki or ldp)" ;;
  esac
  smoke_telemetry_probe
}

ready_endpoints() {
  kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name=qod-client \
    -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{"\n"}{end}' | grep -c '^true$' || true
}

# smoke_failover: with one manager deleted, a DuckDB query through the load
# balancer still succeeds.
smoke_failover() {
  local want i ok=0 attempt
  step "lose a manager: queries still succeed"
  # The query must run while one manager fewer serves. With 2 managers that is
  # exactly one ready endpoint; a cloud load balancer may still send a first
  # connection to the lost one while its health check converges, so a failed
  # attempt is retried, but only while that still holds.
  want=$((REPLICAS - 1))
  kubectl -n "$NS" delete pod "$POD" --wait=false
  for i in $(seq 1 60); do
    [ "$(ready_endpoints)" = "$want" ] && break
    [ "$i" = 60 ] && fail "the client Service never had exactly $want ready managers"
    sleep 1
  done
  for attempt in 1 2 3 4 5; do
    [ "$(ready_endpoints)" = "$want" ] || fail "the replacement manager came back before a query succeeded"
    echo "ready managers behind qod-client: $want (attempt $attempt)"
    if [ "$(with_timeout 150 bash -c duck_count 2>"$WORK/failover.err")" = 1000 ]; then ok=1; break; fi
    cat "$WORK/failover.err"
    sleep 5
  done
  [ "$ok" = 1 ] || fail "no query succeeded with one manager lost"
}

# smoke_pod_security: would the QoD namespace pass restricted? (report only)
smoke_pod_security() {
  step "Pod Security: would the QoD namespace pass restricted?"
  kubectl label --dry-run=server --overwrite ns "$NS" pod-security.kubernetes.io/enforce=restricted 2>&1 | tee "$WORK/psa.txt"
}

# smoke_allow_list: re-applied with flightsql_allowed_cidrs = 192.0.2.0/24
# (apply_allowed, or write_vars and an apply), the load balancer refuses this
# machine, and DuckDB fails with a refused connection.
smoke_allow_list() {
  local svclb i duck_status refused
  step "allow-list: a range that excludes us is refused"
  if declare -F apply_allowed >/dev/null; then
    apply_allowed "192.0.2.0/24"
  else
    write_vars "192.0.2.0/24"
    "${TF[@]}" apply -auto-approve -input=false "${VARFILES[@]}" >/dev/null
  fi
  svclb="$(kubectl -n kube-system get ds -o name 2>/dev/null | grep '/svclb-qod-client-' || true)"
  if [ -n "$svclb" ]; then
    # k3s ServiceLB: its DaemonSet rolls out with the new source ranges.
    for i in $(seq 1 30); do
      kubectl -n kube-system get "$svclb" -o yaml | grep -q '192\.0\.2\.0/24' && break
      [ "$i" = 30 ] && fail "ServiceLB never picked up the new source ranges"
      sleep 2
    done
    kubectl -n kube-system rollout status "$svclb" --timeout=120s
  else
    [ "$(kubectl -n "$NS" get svc qod-client -o jsonpath='{.spec.loadBalancerSourceRanges[*]}')" = "192.0.2.0/24" ] \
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
  refused='SSL connection failed|Could not establish connection|Connection refused|Connection reset|Connection timed out|Connection timeout'
  set +e
  with_timeout 150 bash -c duck_count >/dev/null 2>"$WORK/refused.err"
  duck_status=$?
  set -e
  [ "$duck_status" = 0 ] && fail "a client outside flightsql_allowed_cidrs got through"
  if grep -Eq "$refused" "$WORK/refused.err"; then
    echo "DuckDB refused: $(grep -Eo "$refused" "$WORK/refused.err" | head -1)"
  elif [ "$duck_status" = 124 ] && [ ! -s "$WORK/refused.err" ] && ! tcp_open "$LB" 9494; then
    # A load balancer that drops the packets: DuckDB waits on connect and is cut.
    echo "DuckDB refused: connect timeout (no TCP connection to $LB:9494)"
  else
    cat "$WORK/refused.err"
    fail "the client failed (status $duck_status), but not with a refused connection"
  fi
}
