#!/usr/bin/env bash
# Renders the collector config of every telemetry destination through the real
# opentelemetry-collector chart and checks it with the real otelcol-contrib
# binary ("validate" parses every component, OTTL statements included).
# Needs terraform, helm, docker, openssl. Run it from anywhere, after
# terraform init -backend=false in the module.
# Usage: terraform/modules/qod-kubernetes/tests/validate-collector.sh [CHART_DIR]
#   CHART_DIR  an unpacked opentelemetry-collector chart; default: version
#              0.184.1 from the open-telemetry Helm repository.
#   OUT=dir    keeps each destination's rendered config (<destination>.relay.yaml).
set -euo pipefail

MOD="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
IMAGE="otel/opentelemetry-collector-contrib:$(sed -n 's/^  collector_image_tag *= *"\(.*\)"$/\1/p' "$MOD/telemetry.tf")"
CHART_VERSION="$(sed -n 's/^    otel *= *"\(.*\)"$/\1/p' "$MOD/telemetry.tf")"
if [ -n "${1:-}" ]; then
  CHART=("$1")
else
  CHART=(opentelemetry-collector --repo https://open-telemetry.github.io/opentelemetry-helm-charts --version "$CHART_VERSION")
fi

cat > "$WORK/base.tfvars" <<'EOF'
postgres          = { host = "pg.example.internal", user = "qod" }
postgres_password = "x"
data_path         = "s3://qod-test/qod"
s3                = { endpoint = "http://s3.example.internal:8333" }
EOF
cat > "$WORK/in_cluster.tfvars" <<'EOF'
telemetry_destination = "in_cluster"
EOF
cat > "$WORK/otlp.tfvars" <<'EOF'
telemetry_destination  = "otlp"
telemetry_otlp         = { endpoint = "https://otlp.example.com" }
telemetry_otlp_headers = { Authorization = "x" }
EOF
cat > "$WORK/remote_write.tfvars" <<'EOF'
telemetry_destination           = "remote_write"
telemetry_remote_write          = { url = "https://prom.example.com/api/prom/push", username = "1", loki_url = "https://logs.example.com", loki_username = "2" }
telemetry_remote_write_password = "x"
telemetry_loki_password         = "x"
EOF
cat > "$WORK/cloudwatch.tfvars" <<'EOF'
telemetry_destination = "cloudwatch"
telemetry_cloudwatch  = { region = "eu-west-3" }
EOF
cat > "$WORK/google_cloud.tfvars" <<'EOF'
telemetry_destination  = "google_cloud"
telemetry_google_cloud = { project_id = "qod-test" }
EOF
cat > "$WORK/azure_monitor.tfvars" <<'EOF'
telemetry_destination                    = "azure_monitor"
telemetry_azure_monitor                  = { metrics_ingestion_url = "https://qod-dce.westeurope-1.metrics.ingest.monitor.azure.com/dataCollectionRules/dcr-0/streams/Microsoft-PrometheusMetrics/api/v1/write?api-version=2023-04-24", client_id = "00000000-0000-0000-0000-000000000002" }
telemetry_app_insights_connection_string = "x"
EOF
cat > "$WORK/ovh.tfvars" <<'EOF'
telemetry_destination = "ovh"
EOF
cat > "$WORK/ovh_ldp.tfvars" <<'EOF'
telemetry_destination = "ovh"
telemetry_ldp         = { host = "gra1.logs.ovh.com" }
telemetry_ldp_token   = "x"
EOF

# kubelet_stats and k8s_attributes read the pod's service account when they
# are built: give validate a throwaway one.
mkdir "$WORK/sa"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WORK/sa/key.pem" -out "$WORK/sa/ca.crt" -subj /CN=validate -days 1 2>/dev/null
rm "$WORK/sa/key.pem"
echo validate > "$WORK/sa/token"
echo qod-telemetry > "$WORK/sa/namespace"

for d in in_cluster otlp remote_write cloudwatch google_cloud azure_monitor ovh ovh_ldp; do
  echo "==> $d"
  echo 'yamlencode(local.collector_values)' \
    | terraform -chdir="$MOD" console -var-file="$WORK/base.tfvars" -var-file="$WORK/$d.tfvars" \
    | sed -e '1s/^<<EOT$//' -e '$s/^EOT$//' >"$WORK/$d.values.yaml"
  helm template qod-otel "${CHART[@]}" -n qod-telemetry -f "$WORK/$d.values.yaml" >"$WORK/$d.out.yaml"
  awk '/relay: \|/{f=1;next} f&&/^[^ ]/{f=0} f' "$WORK/$d.out.yaml" | sed 's/^    //' >"$WORK/$d.relay.yaml"
  [ -z "${OUT:-}" ] || { mkdir -p "$OUT"; cp "$WORK/$d.relay.yaml" "$OUT/"; }
  sed -n '/^  pipelines:/,$p' "$WORK/$d.relay.yaml"
  [ "$(grep -c hostPort "$WORK/$d.out.yaml" || true)" = 0 ] || { echo "FAIL: $d opens a hostPort"; exit 1; }
  # The pod's environment, dummy values: the chart's, the telemetry Secret's
  # and the Azure Workload Identity webhook's.
  docker run --rm -v "$WORK/$d.relay.yaml:/relay.yaml:ro" -v "$WORK/sa:/var/run/secrets/kubernetes.io/serviceaccount:ro" \
    -e KUBERNETES_SERVICE_HOST=127.0.0.1 -e KUBERNETES_SERVICE_PORT=443 \
    -e MY_POD_IP=127.0.0.1 -e K8S_NODE_NAME=node-1 -e K8S_NODE_IP=127.0.0.1 \
    -e OTLP_HEADER_0=x -e RW_PASSWORD=x -e LOKI_PASSWORD=x \
    -e AZURE_CLIENT_ID=00000000-0000-0000-0000-000000000002 -e AZURE_TENANT_ID=00000000-0000-0000-0000-000000000004 \
    -e AZURE_FEDERATED_TOKEN_FILE=/var/run/secrets/azure/tokens/azure-identity-token \
    -e APPLICATIONINSIGHTS_CONNECTION_STRING='InstrumentationKey=00000000-0000-0000-0000-000000000003;IngestionEndpoint=https://westeurope-5.in.applicationinsights.azure.com/' \
    -e LDP_TOKEN=00000000-0000-0000-0000-000000000005 \
    "$IMAGE" validate --config=/relay.yaml
  echo "valid: $d"
done
echo "every collector config is valid"
