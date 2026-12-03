#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# End-to-end check of terraform/aws/kubernetes in a real AWS account: applies
# the whole stack (VPC, EKS, RDS, bucket, QoD), runs the shared cluster checks
# of terraform/modules/qod-kubernetes/tests/smoke-lib.sh through the NLB, then
# the EKS checks (query nodes on an NVMe RAID0, Pod Identity without keys,
# DuckLake files in the bucket, CloudWatch metrics and logs), destroys
# everything and proves nothing of the run is left in the account.
#
# It CREATES BILLED RESOURCES (about 1 USD per hour of run in eu-west-3; a run takes about 1 hour) and
# needs credentials that can create them. Run it only when you mean to.
#
# Needs aws (CLI v2.15 or later), kubectl, terraform, duckdb, qod (uvx qod),
# openssl, curl, perl.
#
# Inputs (environment):
#   CLIENT_CIDR   required. Your public address as /32 (example
#                 203.0.113.7/32): operator_cidr (EKS API, kubectl) and
#                 flightsql_allowed_cidrs.
#   TIER          optional. object_storage_tier: standard (default) or
#                 high_performance (S3 Express One Zone).
#   AWS_PROFILE   optional. AWS CLI profile; also passed to the stack.
#   AWS_REGION    optional. Default eu-west-3.
#   SMOKE_NAME    optional. name_prefix of the run, at most 16 characters.
#                 Default qodsmoke-<4 random characters>.
#   TFVARS_EXTRA  optional. A tfvars file layered over the script's defaults
#                 (instance types, express_subnet_index...). It may not set
#                 operator_cidr, flightsql_allowed_cidrs, name_prefix or
#                 extra_tags.
#   DUCKDB        optional. DuckDB CLI (default: duckdb on PATH).
#   READY_TIMEOUT optional. Bound, in seconds, on every wait (default 1500).
#   KEEP=1        skip teardown; the run prints its work directory and how to
#                 destroy the stack.
#
# The run never reads or writes Terraform files in this checkout, nor your
# ~/.kube/config: it copies the tree into a temporary directory and keeps its
# state and its kubeconfig there.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../../../.." && pwd)"
READY_TIMEOUT="${READY_TIMEOUT:-1500}"
REGION="${AWS_REGION:-eu-west-3}"
TIER="${TIER:-standard}"
export DUCKDB="${DUCKDB:-duckdb}"
# Not tr on /dev/urandom piped to head: tr dies of SIGPIPE once head exits,
# and pipefail then kills the script before it prints a line.
NAME="${SMOKE_NAME:-qodsmoke-$(openssl rand -hex 2)}"
NS=qod
TNS=qod-telemetry
# shellcheck disable=SC2034 # read by smoke-lib.sh
STACK_NAMESPACES="$NS $TNS"
AWSP=(--region "$REGION")
[ -n "${AWS_PROFILE:-}" ] && AWSP+=(--profile "$AWS_PROFILE")

# Shared helpers and cluster checks (step, fail, with_timeout, stop_forwards,
# smoke_check_tfvars, smoke_copy_tree, smoke_require_kubeconfig, the smoke_*
# checks, smoke_wait_no_leftovers, explain_stuck_lbs).
# shellcheck source=../../../modules/qod-kubernetes/tests/smoke-lib.sh
. "$REPO/terraform/modules/qod-kubernetes/tests/smoke-lib.sh"

# --- inputs ---------------------------------------------------------------------
[ -n "${CLIENT_CIDR:-}" ] || fail "set CLIENT_CIDR (your public address, for example 203.0.113.7/32)"
case "$TIER" in standard | high_performance) ;; *) fail "TIER must be standard or high_performance" ;; esac
echo "$NAME" | grep -Eq '^[a-z][a-z0-9-]{1,15}$' || fail "SMOKE_NAME $NAME: 2 to 16 lowercase letters, digits or dashes"
EXTRA=""
if [ -n "${TFVARS_EXTRA:-}" ]; then
  [ -f "$TFVARS_EXTRA" ] || fail "TFVARS_EXTRA $TFVARS_EXTRA is not a file"
  # Every key a variable of the stack; none of the keys the script owns.
  smoke_check_tfvars "$TFVARS_EXTRA" terraform/aws/kubernetes operator_cidr flightsql_allowed_cidrs name_prefix extra_tags
  EXTRA="$TFVARS_EXTRA"
fi
aws --version 2>&1 | grep -Eq '^aws-cli/2\.' || fail "the aws CLI v2 is required"
ACCOUNT="$(aws "${AWSP[@]}" sts get-caller-identity --query Account --output text)" || fail "no AWS credentials"
aws "${AWSP[@]}" eks describe-cluster --name "$NAME" >/dev/null 2>&1 && fail "an EKS cluster named $NAME already exists in $ACCOUNT/$REGION"

WORK="$(mktemp -d)"
STACK="$WORK/tree/terraform/aws/kubernetes"
TF=(terraform -chdir="$STACK")
export KUBECONFIG="$WORK/kubeconfig"

cat > "$WORK/defaults.tfvars" <<EOF
region                       = "$REGION"
aws_profile                  = "${AWS_PROFILE:-}"
name_prefix                  = "$NAME"
operator_cidr                = "$CLIENT_CIDR"
object_storage_tier          = "$TIER"
bucket_force_destroy         = true
extra_tags                   = { purpose = "qod-smoke", owner = "qod-deployment-ci", smoke_run = "$NAME" }
query_instance_type          = "m5d.xlarge"
query_node_count             = 1
db_instance_class            = "db.t4g.small"
query_default_cpu            = "250m"
query_default_memory         = "1Gi"
cloudwatch_metrics_namespace = "QoDSmoke/$NAME"
cloudwatch_retention_days    = 1
EOF
VARFILES=(-var-file="$WORK/defaults.tfvars")
[ -n "$EXTRA" ] && { cp "$EXTRA" "$WORK/extra.tfvars"; VARFILES+=(-var-file="$WORK/extra.tfvars"); }
VARFILES+=(-var-file="$WORK/smoke.tfvars")
# The hook smoke_allow_list calls to change the allow-list: writes the var
# file and re-applies the stack.
write_vars() {
  printf 'flightsql_allowed_cidrs = ["%s"]\n' "$1" > "$WORK/smoke.tfvars"
}
apply_allowed() {
  write_vars "$1"
  "${TF[@]}" apply -auto-approve -input=false "${VARFILES[@]}" >"$WORK/reapply.log" 2>&1 || { tail -40 "$WORK/reapply.log"; fail "re-apply failed"; }
}

# --- teardown ---------------------------------------------------------------------
# Leftovers of this run in the account, by name and by the smoke_run tag. A
# deleted VPC proves no load balancer, ENI or NAT gateway of the run remains
# in it. Empty output: nothing left.
aws_leftovers() {
  local out="" vpcs v
  aws "${AWSP[@]}" eks describe-cluster --name "$NAME" >/dev/null 2>&1 && out+=" eks-cluster/$NAME"
  # By the smoke_run tag (default_tags), so a VPC is found even when the apply
  # failed before VPC_ID was read.
  vpcs="$(aws "${AWSP[@]}" ec2 describe-vpcs --filters "Name=tag:smoke_run,Values=$NAME" --query 'Vpcs[].VpcId' --output text)"
  if [ -n "${VPC_ID:-}" ] && aws "${AWSP[@]}" ec2 describe-vpcs --vpc-ids "$VPC_ID" >/dev/null 2>&1; then vpcs+=" $VPC_ID"; fi
  for v in $(tr -s '[:space:]' '\n' <<<"$vpcs" | sort -u); do out+=" vpc/$v"; done
  aws "${AWSP[@]}" rds describe-db-instances --db-instance-identifier "$NAME-pg" >/dev/null 2>&1 && out+=" rds/$NAME-pg"
  if [ -n "${BUCKET:-}" ] && aws "${AWSP[@]}" s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then out+=" bucket/$BUCKET"; fi
  out+="$(aws "${AWSP[@]}" logs describe-log-groups --log-group-name-prefix "/qod/$NAME" --query 'logGroups[].logGroupName' --output text | sed 's#^\(.\)# log-group/\1#;s#\t# log-group/#g')"
  out+="$(aws "${AWSP[@]}" iam list-roles --query "Roles[?starts_with(RoleName, '$NAME-')].RoleName" --output text | sed 's#^\(.\)# iam-role/\1#;s#\t# iam-role/#g')"
  out+="$(aws "${AWSP[@]}" ec2 describe-launch-templates --filters "Name=launch-template-name,Values=$NAME-*" --query 'LaunchTemplates[].LaunchTemplateName' --output text | sed 's#^\(.\)# launch-template/\1#;s#\t# launch-template/#g')"
  # EBS CSI volumes carry ebs.csi.aws.com/cluster=true and CSIVolumeName (the
  # PV name), not the cluster's name: look them up by the PVs the run saw.
  if [ -n "${PV_NAMES// /}" ]; then
    out+="$(aws "${AWSP[@]}" ec2 describe-volumes --filters "Name=tag-key,Values=ebs.csi.aws.com/cluster" "Name=tag:CSIVolumeName,Values=$(tr -s ' ' '\n' <<<"$PV_NAMES" | sed '/^$/d' | sort -u | paste -sd, -)" \
      --query 'Volumes[].VolumeId' --output text | sed 's#^\(.\)# volume/\1#;s#\t# volume/#g')"
  fi
  out+="$(aws "${AWSP[@]}" ec2 describe-addresses --filters "Name=tag:smoke_run,Values=$NAME" --query 'Addresses[].AllocationId' --output text | sed 's#^\(.\)# eip/\1#;s#\t# eip/#g')"
  echo "$out"
}

teardown() {
  local status=$? left="" i stuck qod_state
  set +e
  stop_forwards
  kubectl delete pod -n default qod-smoke-raid qod-smoke-ebs --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl delete pvc -n default qod-smoke-ebs --ignore-not-found --wait=false >/dev/null 2>&1
  # Every PV of this cluster is the run's: remember them for the volume proof.
  PV_NAMES+=" $(kubectl get pv -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)"
  if [ "${KEEP:-0}" = 1 ]; then
    [ "$status" = 0 ] && [ "$PASSED" = 1 ] && echo "checks passed; KEEP=1, so no teardown and no proof"
    echo "KEEP=1: the stack $NAME stays in $ACCOUNT/$REGION, its state in $WORK"
    echo "  clean up: ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
    [ "$PASSED" = 1 ] || exit $((status ? status : 1))
    exit "$status"
  fi
  if [ -f "$WORK/smoke.tfvars" ]; then
    # 1. QoD alone, while the cluster still runs: its LoadBalancer Services
    #    take the NLBs (and their security group rules) with them.
    step "teardown: destroy module.qod, then wait for its load balancers and volumes"
    # Captured first: grep -q closing the pipe early would fail it under pipefail.
    qod_state="$("${TF[@]}" state list 2>/dev/null)"
    if grep -q '^module\.qod\.' <<<"$qod_state"; then
      if ! "${TF[@]}" destroy -auto-approve -input=false -target=module.qod "${VARFILES[@]}" >"$WORK/destroy-qod.log" 2>&1; then
        tail -40 "$WORK/destroy-qod.log"
        echo "FAIL: destroying module.qod failed; its state stays in $WORK"
        echo "  retry: ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
        exit 1
      fi
      if [ -s "$KUBECONFIG" ] && ! smoke_wait_no_leftovers; then
        stuck="$(tr ' ' '\n' <<<"$LEFT" | sed -n 's#^service/##p')"
        # shellcheck disable=SC2086 # one Service per word
        [ -n "$stuck" ] && explain_stuck_lbs $stuck
        echo "FAIL: left in the cluster after module.qod went: $LEFT; the state stays in $WORK"
        exit 1
      fi
    fi
    # 2. Everything else.
    step "teardown: terraform destroy"
    if ! "${TF[@]}" destroy -auto-approve -input=false "${VARFILES[@]}" >"$WORK/destroy.log" 2>&1; then
      tail -40 "$WORK/destroy.log"
      echo "FAIL: terraform destroy failed; its state stays in $WORK"
      echo "  retry: ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
      exit 1
    fi
  fi
  # 3. The proof, from AWS.
  step "teardown: nothing of $NAME left in $ACCOUNT/$REGION"
  for i in $(seq 1 30); do
    left="$(aws_leftovers)"
    [ -z "$left" ] && break
    sleep 20
  done
  if [ -n "$left" ]; then echo "FAIL: left after destroy:$left"; exit 1; fi
  rm -rf "$WORK"
  echo "teardown: destroy succeeded; no cluster, VPC, RDS, bucket, log group, IAM role, launch template, volume or EIP of $NAME left"
  # PASS only once every check passed and the teardown is proven.
  [ "$status" = 0 ] && [ "$PASSED" = 1 ] && step "PASS"
  # Only a run that reached PASS succeeds: a bash error (a syntax error while
  # the script is edited mid-run) can leave $? at 0 in this trap.
  [ "$PASSED" = 1 ] || exit $((status ? status : 1))
  exit "$status"
}
PASSED=0
PV_NAMES=""
trap teardown EXIT

# --- apply ------------------------------------------------------------------------
step "copy the stack, the AWS modules and qod-kubernetes into $WORK/tree"
smoke_copy_tree terraform/aws/kubernetes terraform/aws/modules terraform/modules/qod-kubernetes
# A kubeconfig left in the checkout by kubeconfig_command stays out of the copy.
find "$WORK/tree" -name '*.kubeconfig' -delete
[ -f "$STACK/.terraform.lock.hcl" ] || fail "the stack's .terraform.lock.hcl was not copied"

step "apply $NAME in $ACCOUNT/$REGION, tier $TIER (allowed: $CLIENT_CIDR)"
write_vars "$CLIENT_CIDR"
"${TF[@]}" init -input=false -lockfile=readonly >/dev/null
"${TF[@]}" apply -auto-approve -input=false "${VARFILES[@]}" 2>&1 | tee "$WORK/apply.log"
grep -q 'undeclared variable' "$WORK/apply.log" && fail "a var file sets a variable the stack does not declare"
VPC_ID="$("${TF[@]}" output -raw vpc_id)"
BUCKET="$("${TF[@]}" output -raw bucket)"
echo "run $NAME: VPC $VPC_ID, bucket $BUCKET"
# A second plan right after the apply must be empty: a perpetual diff (the
# subnet tags, for one) would also hit the allow-list re-apply mid-run.
step "a second plan shows no changes"
rc=0
"${TF[@]}" plan -detailed-exitcode -input=false "${VARFILES[@]}" >"$WORK/plan2.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { grep -E '^  # |Plan:|Error' "$WORK/plan2.log" | head -40; fail "the plan after apply is not empty (exit $rc)"; }
eval "$("${TF[@]}" output -raw kubeconfig_command | sed "s#--kubeconfig ./[^ ]*#--kubeconfig $KUBECONFIG#")" >/dev/null
[ -f "$KUBECONFIG" ] || fail "no kubeconfig written to $KUBECONFIG"
smoke_require_kubeconfig      # a dedicated file, never ~/.kube/config

# --- shared cluster checks (smoke-lib.sh) ----------------------------------------
smoke_managers_ready          # sets REPLICAS
# EKS: the managers' API rule is the kubernetes ClusterIP alone (the VPC CNI
# agent filters before DNAT), not the endpoint addresses.
smoke_api_egress clusterip
smoke_read_credentials        # sets ADMIN_PASSWORD and FPR from the stack outputs
smoke_lb_annotations
smoke_lb_address              # sets LB (an NLB hostname)
# smoke_tenant_pool's tenant, database and pool, except that pool bi is
# created with the stack's query_pool_placement (a cohort placement, through
# the REST API: qod pool create sets none), so its query pod, the Pod Identity
# checks and the DuckLake writes below run on the query node group.
step "tenant, database, and pool bi placed on the query nodes"
POD="$(kubectl -n "$NS" get pod -l app.kubernetes.io/name=quack-on-demand -o jsonpath='{.items[0].metadata.name}')"
echo "$ADMIN_PASSWORD" | in_manager qod login --url http://127.0.0.1:20900 --password-stdin
in_manager qod tenant create acme --display-name Acme
in_manager qod database create --tenant acme --name lake
PLACEMENT="$(echo 'jsonencode(local.query_placement)' | "${TF[@]}" console "${VARFILES[@]}")"
port_forward REST_PORT "$NS" svc/qod-quack-on-demand 20900
alive "${PIDS[${#PIDS[@]}-1]}"
TOKEN="$(printf '{"username":"admin","password":"%s"}' "$ADMIN_PASSWORD" \
  | curl -fsS -X POST -H 'Content-Type: application/json' --data-binary @- "http://127.0.0.1:$REST_PORT/api/auth/login" \
  | perl -MJSON::PP -e 'print decode_json(join "", <STDIN>)->{token}')"
[ -n "$TOKEN" ] || fail "admin login through the REST API failed"
# The body qod pool create --size 1 --dual 1 sends, plus one cohort.
perl -MJSON::PP -e '
  my $placement = decode_json(JSON::PP->new->allow_nonref->decode($ARGV[0]));
  print encode_json({
    tenant => "acme", tenantDb => "acme_lake", pool => "bi", size => 1,
    roleDistribution => { writeonly => 0, readonly => 0, dual => 1 },
    idleTimeoutSec => -1, maxConcurrentPerNode => 0, disabled => JSON::PP::false,
    cpu => "", memory => "", podTemplateYaml => "", startSuspended => JSON::PP::false,
    cohorts => [{ placement => $placement, distribution => { writeonly => 0, readonly => 0, dual => 1 } }],
  });
' "$PLACEMENT" | curl -fsS -X POST -H 'Content-Type: application/json' -H "X-API-Key: $TOKEN" \
  --data-binary @- "http://127.0.0.1:$REST_PORT/api/pool/create" >/dev/null || fail "creating pool bi with the query placement failed"
stop_forwards
smoke_flightsql               # CREATE TABLE t through the NLB, count 1000
smoke_quack_tls               # DuckDB over Quack with TLS through the NLB

# --- EKS checks -------------------------------------------------------------------
step "query node group: label, taint, NVMe RAID0 under the kubelet"
QNODES="$(kubectl get nodes -l qod.starlake.ai/pool=query -o jsonpath='{.items[*].metadata.name}')"
[ -n "$QNODES" ] || fail "no node labelled qod.starlake.ai/pool=query"
QNODE="${QNODES%% *}"
[ "$(kubectl get node "$QNODE" -o jsonpath='{.spec.taints[?(@.key=="qod.starlake.ai/query")].effect}')" = NoSchedule ] \
  || fail "query node $QNODE is not tainted qod.starlake.ai/query:NoSchedule"
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: qod-smoke-raid
  namespace: default
spec:
  nodeName: $QNODE
  restartPolicy: Never
  hostPID: true
  tolerations: [{ operator: Exists }]
  containers:
    - name: probe
      image: public.ecr.aws/docker/library/busybox:1.37
      command: [chroot, /host, sh, -c, "findmnt -n -o SOURCE /var/lib/kubelet; grep -c '^md' /proc/mdstat"]
      securityContext: { privileged: true }
      volumeMounts: [{ name: host, mountPath: /host }]
  volumes: [{ name: host, hostPath: { path: / } }]
EOF
# shellcheck disable=SC2016 # expanded by the inner shell
with_timeout 300 bash -c 'until [ -n "$(kubectl -n default get pod qod-smoke-raid -o jsonpath="{.status.containerStatuses[0].state.terminated.exitCode}")" ]; do sleep 2; done' \
  || fail "the RAID probe pod never finished"
RAID="$(kubectl -n default logs qod-smoke-raid)"
kubectl -n default delete pod qod-smoke-raid --wait=false >/dev/null
echo "$RAID"
case "$(head -1 <<<"$RAID")" in /dev/md*) ;; *) fail "/var/lib/kubelet on $QNODE is not on the md RAID: $RAID" ;; esac

step "EBS CSI: a gp3 volume binds and takes a write (IMDS hop limit 1)"
kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: qod-smoke-ebs
  namespace: default
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: gp3
  resources: { requests: { storage: 1Gi } }
---
apiVersion: v1
kind: Pod
metadata:
  name: qod-smoke-ebs
  namespace: default
spec:
  restartPolicy: Never
  containers:
    - name: probe
      image: public.ecr.aws/docker/library/busybox:1.37
      command: [sh, -c, "echo qod-smoke > /data/probe && sync && cat /data/probe"]
      volumeMounts: [{ name: data, mountPath: /data }]
  volumes: [{ name: data, persistentVolumeClaim: { claimName: qod-smoke-ebs } }]
EOF
# shellcheck disable=SC2016 # expanded by the inner shell
with_timeout 300 bash -c 'until [ -n "$(kubectl -n default get pod qod-smoke-ebs -o jsonpath="{.status.containerStatuses[0].state.terminated.exitCode}")" ]; do sleep 2; done' \
  || { kubectl -n default describe pvc qod-smoke-ebs | tail -15; fail "the gp3 probe pod never finished"; }
EBS_PV="$(kubectl -n default get pvc qod-smoke-ebs -o jsonpath='{.spec.volumeName}')"
PV_NAMES+=" $EBS_PV"
[ "$(kubectl -n default logs qod-smoke-ebs)" = qod-smoke ] || fail "the gp3 volume $EBS_PV did not take the write"
kubectl -n default delete pod qod-smoke-ebs --wait=true >/dev/null
kubectl -n default delete pvc qod-smoke-ebs --wait=true >/dev/null
# Reclaim policy Delete: the driver deletes the EBS volume while the cluster runs.
# shellcheck disable=SC2016 # expanded by the inner shell
with_timeout 300 bash -c 'until ! kubectl get pv "$0" >/dev/null 2>&1; do sleep 2; done' "$EBS_PV" \
  || fail "PV $EBS_PV (and its EBS volume) was not deleted"
echo "gp3 volume $EBS_PV bound, written and deleted"

if [ "$TIER" = high_performance ]; then
  step "query nodes in the directory bucket's AZ"
  AZ_ID="$(echo "$BUCKET" | sed -n 's/.*--\([a-z0-9-]*\)--x-s3$/\1/p')"
  for n in $QNODES; do
    [ "$(kubectl get node "$n" -o jsonpath='{.metadata.labels.topology\.k8s\.aws/zone-id}')" = "$AZ_ID" ] \
      || fail "query node $n is not in $AZ_ID"
  done
  echo "query nodes in $AZ_ID"
fi

step "query pods on the query nodes, signing with Pod Identity, no S3 keys anywhere"
kubectl -n "$NS" get secret qod-s3 >/dev/null 2>&1 && fail "a qod-s3 key Secret exists: the stack must be keyless"
QPODS="$(kubectl -n "$NS" get pod -l managed-by=quack-on-demand --field-selector status.phase=Running -o jsonpath='{.items[*].metadata.name}')"
[ -n "$QPODS" ] || fail "no query pod running"
for p in $QPODS; do
  node="$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.spec.nodeName}')"
  case " $QNODES " in *" $node "*) ;; *) fail "query pod $p runs on $node, not on a query node ($QNODES)" ;; esac
  [ "$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.spec.serviceAccountName}')" = qod-quack-on-demand ] || fail "$p does not run as qod-quack-on-demand"
  [ "$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.spec.containers[0].env[?(@.name=="AWS_CONTAINER_CREDENTIALS_FULL_URI")].value}')" = "http://169.254.170.23/v1/credentials" ] \
    || fail "$p has no Pod Identity credentials endpoint"
done
echo "query pods: $QPODS"

step "a DuckLake write lands in the bucket (keyless S3, through Pod Identity)"
# Two million rows: far over any inlining limit, so DuckLake writes parquet.
smoke_sql "CREATE TABLE big AS SELECT range AS id FROM range(2000000)"
# Captured first: grep -q closing the pipe early would fail it under pipefail.
BIG="$(smoke_sql "SELECT count(*) AS n FROM big")"
grep -q 2000000 <<<"$BIG" || fail "big does not hold 2000000 rows: $BIG"
# QoD 0.16.1 places a new database beside data_path, not under it: with
# s3://<bucket>/qod/ the files land under <tenant>_<database>/ at the bucket
# root. Look for the
# database's parquet files anywhere in the bucket (no --prefix: a directory
# bucket takes only "/"-ended ones). The bucket is this run's and starts
# empty, so they can only come from the keyless write above.
KEYS="$(aws "${AWSP[@]}" s3api list-objects-v2 --bucket "$BUCKET" --query 'Contents[].Key' --output text | tr '\t' '\n')"
PARQUET="$(grep -E '(^|/)acme_lake/.*\.parquet$' <<<"$KEYS" || true)"
[ -n "$PARQUET" ] || fail "no parquet file of acme_lake in s3://$BUCKET; keys: $(head -20 <<<"$KEYS" | paste -sd' ' -)"
echo "parquet files of acme_lake in s3://$BUCKET: $(wc -l <<<"$PARQUET" | tr -d ' '), for example $(head -1 <<<"$PARQUET")"

step "CloudWatch: QoD logs and metrics"
LOG_GROUP="/qod/$NAME"
MNS="QoDSmoke/$NAME"
logs=0 metrics=0
for i in $(seq 1 60); do
  [ "$logs" = 1 ] || { [ "$(aws "${AWSP[@]}" logs filter-log-events --log-group-name "$LOG_GROUP" --limit 5 --query 'length(events)' --output text 2>/dev/null)" -ge 1 ] 2>/dev/null && logs=1; } || true
  [ "$metrics" = 1 ] || { [ "$(aws "${AWSP[@]}" cloudwatch list-metrics --namespace "$MNS" --query 'length(Metrics)' --output text 2>/dev/null)" -ge 1 ] 2>/dev/null && metrics=1; } || true
  [ "$logs$metrics" = 11 ] && break
  sleep 10
done
[ "$logs" = 1 ] || fail "no log event in $LOG_GROUP"
[ "$metrics" = 1 ] || fail "no metric in the CloudWatch namespace $MNS"
echo "CloudWatch logs and metrics found after $(( (i - 1) * 10 )) s"

# --- shared checks that disturb the stack (last) ---------------------------------
smoke_failover                # lose a manager: queries still succeed
smoke_pod_security            # would the namespace pass restricted? (report only)
smoke_allow_list              # apply_allowed 192.0.2.0/24: the NLB refuses us

PASSED=1                      # PASS is printed by the teardown, after its proof
