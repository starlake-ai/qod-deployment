#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# End-to-end check of terraform/gcp/kubernetes in a Google Cloud project of
# yours: creates the whole stack (VPC, GKE, Cloud SQL, GCS and, with
# TIER=high_performance, an Anywhere Cache), runs the shared cluster checks of
# terraform/modules/qod-kubernetes/tests/smoke-lib.sh and the Google Cloud
# checks below, then destroys everything and lists what is left (the run fails
# unless nothing is). It bills while it runs: about 25 minutes, about 85 minutes
# with TIER=high_performance (75 of them the destroy's wait for the cache).
#
# Needs gcloud (gcloud auth login and gcloud auth application-default login
# done, gke-gcloud-auth-plugin installed), kubectl, terraform, duckdb (2.0.1,
# what QoD 0.16.1 runs), qod (uvx qod), openssl, curl and perl.
#
# Inputs (environment):
#   PROJECT          required. Google Cloud project id.
#   CLIENT_CIDR      required. This machine's public address as a /32 (for
#                    example 203.0.113.7/32). Becomes operator_cidr (the
#                    Kubernetes API's authorized network) and
#                    flightsql_allowed_cidrs.
#   REGION           optional. Default europe-west1.
#   ZONE             optional. Default <REGION>-b.
#   TIER             optional. "standard" (default) or "high_performance".
#   NAME             optional. name_prefix of the run. Default qod-smk-<4 hex>.
#   WARM_CACHE_CHECK optional. 1 (default): time warm reads with and without
#                    DuckDB's external file cache. 0: skip.
#   DUCKDB           optional. DuckDB CLI (default: duckdb on PATH).
#   READY_TIMEOUT    optional. Bound, in seconds, on every wait (default 1500).
#   KEEP=1           skip teardown; the run prints how to destroy.
#
# KUBECONFIG is a file in the run's work directory, set before any gcloud call
# that writes credentials: ~/.kube/config is never touched. The run works on a
# copy of the Terraform tree and keeps its state there.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../../../.." && pwd)"
# shellcheck source=../../../modules/qod-kubernetes/tests/smoke-lib.sh
. "$REPO/terraform/modules/qod-kubernetes/tests/smoke-lib.sh"

READY_TIMEOUT="${READY_TIMEOUT:-1500}"
export DUCKDB="${DUCKDB:-duckdb}"
REGION="${REGION:-europe-west1}"
ZONE="${ZONE:-${REGION}-b}"
TIER="${TIER:-standard}"
NAME="${NAME:-qod-smk-$(openssl rand -hex 2)}"
WARM_CACHE_CHECK="${WARM_CACHE_CHECK:-1}"
# shellcheck disable=SC2034 # read by smoke-lib.sh
STACK_NAMESPACES="qod qod-telemetry"
CLUSTER="" BUCKET="" LB=""

# --- inputs ---------------------------------------------------------------------
[ -n "${PROJECT:-}" ] || fail "set PROJECT to the Google Cloud project id"
[ -n "${CLIENT_CIDR:-}" ] || fail "set CLIENT_CIDR (your public address, for example 203.0.113.7/32)"
case "$TIER" in standard | high_performance) ;; *) fail "TIER must be standard or high_performance" ;; esac
for t in gcloud gke-gcloud-auth-plugin kubectl terraform "$DUCKDB" qod openssl curl perl; do
  command -v "$t" >/dev/null || fail "$t is not on PATH"
done
gcloud auth print-access-token >/dev/null 2>&1 || fail "gcloud has no credentials: gcloud auth login"
gcloud auth application-default print-access-token >/dev/null 2>&1 \
  || fail "Terraform needs Application Default Credentials: gcloud auth application-default login"
[ -z "$(gcloud container clusters list --project "$PROJECT" --filter="name=$NAME" --format='value(name)')" ] \
  || fail "a cluster named $NAME already exists in $PROJECT"

WORK="$(mktemp -d)"
# Before any gcloud call that writes credentials.
export KUBECONFIG="$WORK/kubeconfig"
STACK="$WORK/tree/terraform/gcp/kubernetes"
TF=(terraform -chdir="$STACK")
VARFILES=(-var-file="$WORK/smoke.tfvars")
# shellcheck disable=SC2034 # read by smoke-lib.sh
CONTEXT=""

# The run's variables; $1 is flightsql_allowed_cidrs (the allow-list check
# rewrites it). operator_cidr stays CLIENT_CIDR so the API stays reachable.
write_vars() {
  cat >"$WORK/smoke.tfvars" <<EOF
project                 = "$PROJECT"
region                  = "$REGION"
zone                    = "$ZONE"
name_prefix             = "$NAME"
operator_cidr           = "$CLIENT_CIDR"
flightsql_allowed_cidrs = ["$1"]
object_storage_tier     = "$TIER"
deletion_protection     = false
db_tier                 = "db-custom-1-3840"
db_max_connections      = 200
query_default_cpu       = "500m"
query_default_memory    = "2Gi"
labels                  = { purpose = "qod-smoke", owner = "qod-deployment-ci" }
EOF
}

# --- teardown -------------------------------------------------------------------

# listing LABEL COMMAND...: "LABEL:a,b " when the command lists something,
# "LABEL:? " when it fails (that never counts as gone), nothing when empty.
listing() {
  local label="$1" out
  shift
  out="$("$@" 2>/dev/null)" || { printf '%s:? ' "$label"; return; }
  # shellcheck disable=SC2086 # collapse the lines into one word list
  [ -z "$out" ] || printf '%s:%s ' "$label" "$(echo $out | tr ' ' ',')"
}

# What of the run is still in the project, from Google's side.
gke_leftovers() {
  listing cluster gcloud container clusters list --project "$PROJECT" --filter="name=$NAME" --format='value(name)'
  listing cloudsql gcloud sql instances list --project "$PROJECT" --filter="name~^$NAME-pg-" --format='value(name)'
  listing bucket gcloud storage buckets list --project "$PROJECT" --filter="name~^$NAME-ducklake-" --format='value(name)'
  listing network gcloud compute networks list --project "$PROJECT" --filter="name=$NAME-vpc" --format='value(name)'
  listing subnet gcloud compute networks subnets list --project "$PROJECT" --filter="name=$NAME-subnet" --format='value(name)'
  listing router gcloud compute routers list --project "$PROJECT" --filter="name=$NAME-router" --format='value(name)'
  listing psa gcloud compute addresses list --global --project "$PROJECT" --filter="name=$NAME-psa" --format='value(name)'
  listing firewall gcloud compute firewall-rules list --project "$PROJECT" --filter="network~/$NAME-vpc\$" --format='value(name)'
  listing disk gcloud compute disks list --project "$PROJECT" --filter="name~^gke-$NAME- OR labels.goog-k8s-cluster-name=$NAME" --format='value(name)'
  listing serviceaccount gcloud iam service-accounts list --project "$PROJECT" --filter="email~^$NAME-" --format='value(email)'
  listing iam gcloud projects get-iam-policy "$PROJECT" --flatten='bindings[].members' \
    --filter="bindings.members~$PROJECT.svc.id.goog/subject/ns/qod-telemetry/" --format='value(bindings.role)'
  # GKE names a LoadBalancer Service's forwarding rule a<hash> and writes the
  # Service in its description (kubernetes.io/service-name, or
  # networking.gke.io/service-name on newer versions): list them even when LB
  # was never read.
  listing forwardingrule gcloud compute forwarding-rules list --project "$PROJECT" \
    --filter="description~'service-name\":\"qod/'" --format='value(name)'
  if [ -n "$LB" ]; then
    listing forwardingrule-ip gcloud compute forwarding-rules list --project "$PROJECT" --filter="IPAddress=$LB" --format='value(name)'
  fi
}

gke_teardown() {
  local status=$? left="" stuck
  set +e
  # It holds the HMAC secret: gone on every path, KEEP=1 included.
  rm -f "$WORK/maint-attach.sql"
  stop_forwards
  if [ "${KEEP:-0}" = 1 ]; then
    echo "KEEP=1: the stack stays in $PROJECT (name_prefix $NAME), its state in $WORK"
    echo "  clean up: gcloud storage rm -r 'gs://${BUCKET:-<bucket>}/**'; ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
    [ "$PASSED" = 1 ] || exit $((status ? status : 1))
    exit "$status"
  fi
  step "teardown"
  if [ -f "$STACK/terraform.tfstate" ]; then
    # 1. The release alone, while the cluster still answers: its LoadBalancer
    #    Services take GKE's forwarding rules and k8s-fw-* rules with them.
    if "${TF[@]}" state list 2>/dev/null | grep -q '^module\.qod\.'; then
      if ! "${TF[@]}" destroy -auto-approve -input=false -target=module.qod "${VARFILES[@]}" >"$WORK/destroy-qod.log" 2>&1; then
        tail -40 "$WORK/destroy-qod.log"
        echo "FAIL: destroying the QoD release failed; the state stays in $WORK"
        exit 1
      fi
      if [ -s "$KUBECONFIG" ] && ! smoke_wait_no_leftovers; then
        stuck="$(tr ' ' '\n' <<<"$LEFT" | sed -n 's#^service/##p')"
        # shellcheck disable=SC2086 # one Service per word
        [ -n "$stuck" ] && explain_stuck_lbs $stuck
        echo "FAIL: left in the cluster after the release went: $LEFT; the state stays in $WORK"
        exit 1
      fi
    fi
    # 2. The bucket is not force_destroy.
    [ -n "$BUCKET" ] || BUCKET="$("${TF[@]}" output -raw ducklake_bucket 2>/dev/null)"
    [ -n "$BUCKET" ] && gcloud storage rm -r "gs://$BUCKET/**" --project "$PROJECT" >/dev/null 2>&1
    # 3. Everything else. With high_performance, 75 minutes between the cache
    #    and the bucket.
    if ! "${TF[@]}" destroy -auto-approve -input=false "${VARFILES[@]}" >"$WORK/destroy.log" 2>&1; then
      tail -40 "$WORK/destroy.log"
      echo "FAIL: terraform destroy failed; its state stays in $WORK"
      echo "  retry: ${TF[*]} destroy -auto-approve ${VARFILES[*]}"
      exit 1
    fi
  fi
  # 4. The proof.
  left="$(gke_leftovers)"
  if [ -n "$left" ]; then
    echo "FAIL: left in $PROJECT after destroy: $left"
    echo "  the state stays in $WORK"
    exit 1
  fi
  rm -rf "$WORK"
  echo "teardown: destroy succeeded; no cluster, Cloud SQL instance, bucket, network, firewall rule, forwarding rule, disk, service account or IAM binding of $NAME left"
  # Only a run that reached PASS succeeds: a bash error (a syntax error while
  # the script is edited mid-run) can leave $? at 0 in this trap.
  [ "$PASSED" = 1 ] || exit $((status ? status : 1))
  exit "$status"
}
PASSED=0
trap gke_teardown EXIT

# --- apply ----------------------------------------------------------------------

step "copy the stack and the modules into $WORK/tree"
smoke_copy_tree terraform/gcp/kubernetes terraform/gcp/modules terraform/modules/qod-kubernetes

step "apply (project $PROJECT, zone $ZONE, tier $TIER, name_prefix $NAME)"
T0="$(perl -MPOSIX=strftime -e 'print strftime("%Y-%m-%dT%H:%M:%SZ", gmtime)')"
write_vars "$CLIENT_CIDR"
# Terraform only warns about a value for an undeclared variable.
smoke_check_tfvars "$WORK/smoke.tfvars" terraform/gcp/kubernetes
"${TF[@]}" init -input=false -lockfile=readonly >/dev/null
"${TF[@]}" apply -auto-approve -input=false "${VARFILES[@]}" 2>&1 | tee "$WORK/apply.log"
CLUSTER="$("${TF[@]}" output -raw cluster_name)"
BUCKET="$("${TF[@]}" output -raw ducklake_bucket)"

step "credentials for $CLUSTER in $KUBECONFIG"
gcloud container clusters get-credentials "$CLUSTER" --zone "$ZONE" --project "$PROJECT"
smoke_require_kubeconfig
kubectl version >/dev/null || fail "cannot reach the cluster's API from here"
# shellcheck disable=SC2034 # read by smoke-lib.sh
CONTEXT="$(kubectl config current-context)"

# --- GKE ------------------------------------------------------------------------

cluster_value() { gcloud container clusters describe "$CLUSTER" --zone "$ZONE" --project "$PROJECT" --format="value($1)"; }

step "GKE: Dataplane V2, Workload Identity, private nodes, no workload logs from GKE's agent"
[ "$(cluster_value networkConfig.datapathProvider)" = ADVANCED_DATAPATH ] || fail "the cluster does not run Dataplane V2"
[ "$(cluster_value workloadIdentityConfig.workloadPool)" = "$PROJECT.svc.id.goog" ] || fail "Workload Identity is off"
[ "$(cluster_value privateClusterConfig.enablePrivateNodes)" = True ] || fail "the nodes are not private"
EXT="$(kubectl get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="ExternalIP")].address}')"
[ -z "$EXT" ] || fail "nodes have external IPs: $EXT"
COMPONENTS="$(cluster_value loggingConfig.componentConfig.enableComponents)"
case "$COMPONENTS" in *WORKLOADS*) fail "GKE ships workload logs too ($COMPONENTS): they would be doubled" ;; esac
PRIV="$(cluster_value privateClusterConfig.privateEndpoint)"
EP="$(kubectl -n default get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[*].endpoints[*].addresses[*]}')"
echo "private endpoint: $PRIV; kubernetes endpoints: $EP; logging: $COMPONENTS"
[ -n "$PRIV" ] && [ "$PRIV" = "$EP" ] || fail "the kubernetes endpoint ($EP) is not the private endpoint ($PRIV) that kube_api allows"

step "query nodes: labelled, tainted, ephemeral storage on local SSD; GKE metadata server everywhere"
QNODES="$(kubectl get nodes -l qod.starlake.ai/pool=query -o jsonpath='{.items[*].metadata.name}')"
[ -n "$QNODES" ] || fail "no node carries qod.starlake.ai/pool=query"
for n in $QNODES; do
  [ "$(kubectl get node "$n" -o jsonpath='{.metadata.labels.cloud\.google\.com/gke-ephemeral-storage-local-ssd}')" = true ] \
    || fail "$n has no local-SSD ephemeral storage"
  kubectl get node "$n" -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect}{"\n"}{end}' | grep -qx 'qod.starlake.ai/query=true:NoSchedule' \
    || fail "$n is not tainted qod.starlake.ai/query=true:NoSchedule"
  echo "$n: allocatable ephemeral-storage $(kubectl get node "$n" -o jsonpath='{.status.allocatable.ephemeral-storage}')"
done
for n in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
  [ "$(kubectl get node "$n" -o jsonpath='{.metadata.labels.iam\.gke\.io/gke-metadata-server-enabled}')" = true ] \
    || fail "$n does not run the GKE metadata server"
done

# --- shared checks (terraform/modules/qod-kubernetes/tests/smoke-lib.sh) ---------
smoke_managers_ready
smoke_api_egress endpoints
smoke_client_lb
smoke_tenant_pool
smoke_flightsql
smoke_quack_tls

# --- Google Cloud ---------------------------------------------------------------

step "Google identities: the collector's roles; nothing on QoD's service account"
case "$(kubectl -n qod get sa qod-quack-on-demand -o jsonpath='{.metadata.annotations}')" in
  *iam.gke.io*) fail "QoD's service account carries a Google identity annotation" ;;
esac
PRINCIPAL="$("${TF[@]}" output -raw collector_principal)"
gcloud projects get-iam-policy "$PROJECT" --format=json >"$WORK/iam.json"
perl -MJSON::PP -e '
  my ($file, $principal) = @ARGV;
  my $p = decode_json(do { local $/; open my $f, "<", $file or die "$file: $!"; <$f> });
  my (%roles, @bad);
  for my $b (@{ $p->{bindings} // [] }) {
    for my $m (@{ $b->{members} // [] }) {
      $roles{ $b->{role} } = 1 if $m eq $principal;
      push @bad, "$b->{role} $m" if $m =~ m{/subject/ns/[^/]+/sa/qod-quack-on-demand$};
    }
  }
  my @missing = grep { !$roles{$_} } qw(roles/monitoring.metricWriter roles/logging.logWriter);
  print "the collector principal lacks: @missing\n" if @missing;
  print "bound to QoD service account: $_\n" for @bad;
  exit(@missing || @bad ? 1 : 0);
' "$WORK/iam.json" "$PRINCIPAL" || fail "project IAM is not as expected"
echo "collector: $PRINCIPAL"

step "QoD metrics in Cloud Monitoring, QoD logs in Cloud Logging"
# Role bindings and the first export take a few minutes: poll for 10.
metrics=0 logs=0
# The stack's own metrics_query output: Managed Service for Prometheus refuses
# a selector without an exact metric name ({job=...} alone is bad_data).
METRICS_QUERY="$("${TF[@]}" output -raw metrics_query)"
echo "PromQL: count($METRICS_QUERY)"
for i in $(seq 1 40); do
  if [ "$metrics" = 0 ]; then
    curl -sS --max-time 20 -G -H "Authorization: Bearer $(gcloud auth print-access-token)" \
      "https://monitoring.googleapis.com/v1/projects/$PROJECT/location/global/prometheus/api/v1/query" \
      --data-urlencode "query=count($METRICS_QUERY)" >"$WORK/metrics.json" 2>&1 || true
    perl -MJSON::PP -e 'my $j = eval { decode_json(join "", <STDIN>) } // {}; exit(@{ $j->{data}{result} // [] } ? 0 : 1)' \
      <"$WORK/metrics.json" && metrics=1 || true
  fi
  if [ "$logs" = 0 ]; then
    # The collector's log only: GKE's SYSTEM_COMPONENTS logging also ships
    # the namespace's Kubernetes events (logs/events, k8s_pod).
    [ -n "$(gcloud logging read "logName=\"projects/$PROJECT/logs/qod\" AND resource.type=\"k8s_container\" AND resource.labels.cluster_name=\"$CLUSTER\" AND resource.labels.namespace_name=\"qod\" AND timestamp>=\"$T0\"" \
      --project "$PROJECT" --limit 1 --format='value(insertId)' 2>/dev/null)" ] && logs=1 || true
  fi
  [ "$metrics$logs" = 11 ] && break
  sleep 15
done
[ "$metrics" = 1 ] || { head -c 500 "$WORK/metrics.json"; echo; fail "no quack-on-demand series of $CLUSTER in Managed Service for Prometheus"; }
[ "$logs" = 1 ] || fail "no log of the collector (logs/qod, k8s_container) for $CLUSTER/qod in Cloud Logging"
echo "metrics and logs found after about $(( (i - 1) * 15 )) s"

step "a pool on the query nodes, with the external file cache on (query_pool_placement)"
PLACEMENT="$(echo 'jsonencode(local.query_placement)' | "${TF[@]}" console "${VARFILES[@]}")"
port_forward REST_PORT qod svc/qod-quack-on-demand 20900
PF="${PIDS[${#PIDS[@]}-1]}"
alive "$PF"
TOKEN="$(printf '{"username":"admin","password":"%s"}' "$ADMIN_PASSWORD" \
  | curl -fsS -X POST -H 'Content-Type: application/json' --data-binary @- "http://127.0.0.1:$REST_PORT/api/auth/login" \
  | perl -MJSON::PP -e 'print decode_json(join "", <STDIN>)->{token}')"
[ -n "$TOKEN" ] || fail "admin login through the REST API failed"
perl -MJSON::PP -e '
  my $placement = decode_json(JSON::PP->new->allow_nonref->decode($ARGV[0]));
  print encode_json({
    tenant => "acme", tenantDb => "acme_lake", pool => "gke", size => 1,
    roleDistribution => { writeonly => 0, readonly => 0, dual => 1 },
    idleTimeoutSec => -1, maxConcurrentPerNode => 0, disabled => JSON::PP::false,
    cpu => "", memory => "", podTemplateYaml => "", startSuspended => JSON::PP::false,
    initSql => "SET enable_external_file_cache = true;",
    cohorts => [{ placement => $placement, distribution => { writeonly => 0, readonly => 0, dual => 1 } }],
  });
' "$PLACEMENT" | curl -fsS -X POST -H 'Content-Type: application/json' -H "X-API-Key: $TOKEN" \
  --data-binary @- "http://127.0.0.1:$REST_PORT/api/pool/create" >"$WORK/pool-gke.json" \
  || fail "creating pool gke with the query placement failed"
echo "$ADMIN_PASSWORD" | HOME="$WORK" qod login --url "http://127.0.0.1:$REST_PORT" --password-stdin
gqsql() { alive "$PF"; echo "$ADMIN_PASSWORD" | HOME="$WORK" QOD_HOST="$LB" QOD_PORT=31338 qod sql --tenant acme --pool "$1" --superuser "$2"; }
for i in $(seq 1 $((READY_TIMEOUT / 10))); do
  gqsql gke "SELECT 'rows=' || count(*) AS n FROM t" 2>"$WORK/gke.err" | grep -o 'rows=[0-9]*' | grep -qx 'rows=1000' && break
  [ "$i" = $((READY_TIMEOUT / 10)) ] && { cat "$WORK/gke.err"; fail "pool gke never read t"; }
  sleep 10
done
QPOD="$(kubectl -n qod get pods -o name | sed -n 's#^pod/\(quack--acme--.*--gke--.*\)#\1#p' | head -1)"
[ -n "$QPOD" ] || fail "no query pod of pool gke"
QNODE="$(kubectl -n qod get pod "$QPOD" -o jsonpath='{.spec.nodeName}')"
[ "$(kubectl get node "$QNODE" -o jsonpath='{.metadata.labels.qod\.starlake\.ai/pool}')" = query ] \
  || fail "pool gke's pod $QPOD runs on $QNODE, not on a query node"
echo "pool gke: $QPOD on query node $QNODE, reads t from GCS"

ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
# cache_entries POOL: rows of DuckDB's external file cache on that pool's node.
# The column header holds "entries=" too: only a match with digits counts.
cache_entries() { gqsql "$1" "SELECT 'entries=' || count(*) AS e FROM duckdb_external_file_cache()" | grep -o 'entries=[0-9][0-9]*' | cut -d= -f2 | tail -1; }
if [ "$WARM_CACHE_CHECK" = 1 ] || [ "$TIER" = high_performance ]; then
  gqsql gke "CREATE TABLE w AS SELECT range AS id, md5(range::VARCHAR) AS s FROM range(3000000)" >/dev/null
fi

if [ "$WARM_CACHE_CHECK" = 1 ]; then
  step "warm reads: pool bi (QoD default, cache off) against pool gke (initSql turns it on)"
  for pool in bi gke; do
    for run in 1 2 3; do
      t0="$(ms)"
      gqsql "$pool" "SELECT sum(length(s)) FROM w" >/dev/null
      echo "pool $pool, read $run: $(( $(ms) - t0 )) ms"
    done
  done
  BI_ENTRIES="$(cache_entries bi)"
  GKE_ENTRIES="$(cache_entries gke)"
  echo "external file cache entries: pool bi ${BI_ENTRIES:-none}, pool gke ${GKE_ENTRIES:-none}"
  [ "${GKE_ENTRIES:-0}" -gt 0 ] \
    || fail "pool gke cached nothing: SET enable_external_file_cache = true in a superuser's initSql does not keep GCS reads (README, Warm queries on GCS)"
fi

if [ "$TIER" = high_performance ]; then
  step "Anywhere Cache in $ZONE serves the query pods' XML API reads"
  # gcloud prints the state in lower case (creating, running, disabled).
  STATE="$(gcloud storage buckets anywhere-caches describe "$BUCKET/$ZONE" --format='value(state)' | tr '[:lower:]' '[:upper:]')"
  [ "$STATE" = RUNNING ] || fail "the Anywhere Cache is $STATE, not RUNNING"
  # Pool bi keeps DuckDB's own cache off: every read goes to GCS, so the 2nd
  # and 3rd can only be served by the Anywhere Cache.
  for run in 1 2 3; do gqsql bi "SELECT sum(length(s)) FROM w" >/dev/null; done
  START="$(perl -MPOSIX=strftime -e 'print strftime("%Y-%m-%dT%H:%M:%SZ", gmtime(time - 3600))')"
  hits=0
  # Points show up to 210 s late: poll for 8 minutes.
  for i in $(seq 1 24); do
    END="$(perl -MPOSIX=strftime -e 'print strftime("%Y-%m-%dT%H:%M:%SZ", gmtime)')"
    curl -fsS --max-time 20 -G -H "Authorization: Bearer $(gcloud auth print-access-token)" \
      "https://monitoring.googleapis.com/v3/projects/$PROJECT/timeSeries" \
      --data-urlencode "filter=metric.type=\"storage.googleapis.com/anywhere_cache/request_count\" AND resource.labels.bucket_name=\"$BUCKET\"" \
      --data-urlencode "interval.startTime=$START" --data-urlencode "interval.endTime=$END" >"$WORK/cache-ts.json" 2>/dev/null || true
    hits="$(perl -MJSON::PP -e '
      my $j = eval { decode_json(do { local $/; <STDIN> }) } // {};
      my ($hit, $miss, %by) = (0, 0);
      for my $ts (@{ $j->{timeSeries} // [] }) {
        my $l = $ts->{metric}{labels} // {};
        my $n = 0; $n += ($_->{value}{int64Value} // 0) for @{ $ts->{points} // [] };
        if (($l->{anywhere_cache_hit} // "") eq "true") { $hit += $n; $by{ $l->{method} // "?" } += $n } else { $miss += $n }
      }
      print STDERR "cache hits by method: ", (join(", ", map { "$_=$by{$_}" } sort keys %by) || "none"), "; misses: $miss\n";
      print "$hit\n";
    ' <"$WORK/cache-ts.json")"
    [ "${hits:-0}" -gt 0 ] && break
    sleep 20
  done
  [ "${hits:-0}" -gt 0 ] || fail "no Anywhere Cache hit recorded for the bucket $BUCKET after QoD's XML API reads with the HMAC key"
  echo "Anywhere Cache hits: $hits"
fi
stop_forwards

step "DuckLake maintenance deletes on GCS (S3 batch delete, POST /?delete)"
echo "DuckDB: $("$DUCKDB" --version)"
KEY_ID="$(kubectl -n qod get secret qod-s3 -o jsonpath='{.data.accessKey}' | base64 -d)"
KEY_SECRET="$(kubectl -n qod get secret qod-s3 -o jsonpath='{.data.secretKey}' | base64 -d)"
PREFIX="smoke-maintenance"
(
  umask 077
  cat >"$WORK/maint-attach.sql" <<EOF
INSTALL httpfs; LOAD httpfs; INSTALL ducklake; LOAD ducklake;
CREATE SECRET gcs (TYPE s3, KEY_ID '$KEY_ID', SECRET '$KEY_SECRET', REGION 'auto', ENDPOINT 'storage.googleapis.com', URL_STYLE 'path', SCOPE 's3://$BUCKET/$PREFIX/');
ATTACH 'ducklake:$WORK/maint.ducklake' AS m (DATA_PATH 's3://$BUCKET/$PREFIX/');
EOF
)
objects() { gcloud storage ls "gs://$BUCKET/$PREFIX/**" --project "$PROJECT" 2>/dev/null | grep -c '\.parquet$' || true; }
{ cat "$WORK/maint-attach.sql"; echo "CREATE TABLE m.t AS SELECT range AS id FROM range(100000); INSERT INTO m.t SELECT range FROM range(100000); INSERT INTO m.t SELECT range FROM range(100000);"; } \
  | "$DUCKDB" -noheader -csv >/dev/null 2>"$WORK/maint-write.err" || { cat "$WORK/maint-write.err"; fail "DuckDB could not write DuckLake files to GCS"; }
BEFORE="$(objects)"
[ "$BEFORE" -ge 3 ] || fail "expected 3 data files under gs://$BUCKET/$PREFIX/, found $BEFORE"
CLEANED="$({ cat "$WORK/maint-attach.sql"; echo "DROP TABLE m.t; CALL ducklake_expire_snapshots('m', older_than => now()); SELECT 'cleaned=' || count(*) FROM ducklake_cleanup_old_files('m', cleanup_all => true);"; } \
  | "$DUCKDB" -noheader -csv 2>"$WORK/maint.err" | grep -o 'cleaned=[0-9]*' | cut -d= -f2 || true)"
AFTER="$(objects)"
rm -f "$WORK/maint-attach.sql"
echo "data files before: $BEFORE; cleanup reported: ${CLEANED:-nothing}; left: $AFTER"
if [ "${CLEANED:-}" != "$BEFORE" ] || [ "$AFTER" != 0 ]; then
  cat "$WORK/maint.err"
  fail "ducklake_cleanup_old_files did not delete the files on GCS: QoD's maintenance cleanup does not work there"
fi

# --- shared checks, the disruptive ones last --------------------------------------
smoke_failover
smoke_pod_security
smoke_allow_list

step "PASS"
PASSED=1
