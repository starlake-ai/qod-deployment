#!/usr/bin/env bash
# validate_env: checks the CURRENT environment against section 5 rules.
# Prints one "ERROR: ..." line per problem, returns the problem count.

QOD_REQUIRED_VARS=(
  QOD_PG_HOST QOD_PG_PORT QOD_PG_USER QOD_PG_PASSWORD QOD_PG_DBNAME PGSSLMODE
  QOD_DUCKLAKE_DATA_PATH QOD_S3_ENDPOINT QOD_S3_REGION QOD_S3_URL_STYLE QOD_S3_USE_SSL
  QOD_S3_ACCESS_KEY_ID QOD_S3_SECRET_ACCESS_KEY
  QOD_MANAGED_STORE_ENABLED QOD_MANAGED_STORE_ENDPOINT QOD_MANAGED_STORE_REGION
  QOD_MANAGED_STORE_BUCKET QOD_MANAGED_STORE_ACCESS_KEY_ID QOD_MANAGED_STORE_SECRET_ACCESS_KEY
  QOD_MANAGED_STORE_URL_STYLE
  QOD_ACL_ENABLED QOD_ADMIN_USERNAME QOD_ADMIN_PASSWORD QOD_API_KEY QOD_SESSION_JWT_SECRET
  QOD_REQUIRE_ENCRYPTION QOD_PUBLIC_BASE_URL QOD_MGMT_PUBLIC_BASE_URL QOD_SESSION_COOKIE_SECURE
  PROXY_TLS_ENABLED PROXY_TLS_CERT_CHAIN PROXY_TLS_PRIVATE_KEY
  QOD_QUACK_TLS_ENABLED QOD_QUACK_TLS_CERT_CHAIN QOD_QUACK_TLS_PRIVATE_KEY
  QOD_ON_DEMAND_HOST JAVA_OPTS
  QOD_DEPLOY_DOMAIN QOD_DEPLOY_ACME_EMAIL QOD_DEPLOY_ADMIN_CIDRS QOD_DEPLOY_CLIENT_CIDRS
  QOD_DEPLOY_VRACK_IFACE QOD_DEPLOY_VRACK_VLAN QOD_DEPLOY_VRACK_ADDRESS
  QOD_DEMO_ANALYST_PASSWORD QOD_DEMO_ENGINEER_PASSWORD QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD
)
# Optional keys of qod.env.example: same value-format rules when set.
QOD_OPTIONAL_VARS=(QOD_PG_ADMIN_DB PG_ADMIN_DB QOD_NATIVE_CLIENT QOD_PG_EMBEDDED)

validate_env() {
  local n=0 v val
  err() { printf 'ERROR: %s\n' "$*"; n=$((n + 1)); }
  for v in "${QOD_REQUIRED_VARS[@]}"; do
    val="${!v:-}"
    if [ -z "$val" ]; then err "$v is not set"; continue; fi
    case "$val" in *change-me*|*'<env>'*|*'<domain>'*) err "$v still holds the placeholder value" ;; esac
    case "$val" in *' #'*|*$'\t#'*) err "$v contains an inline comment (systemd keeps it in the value)" ;; esac
  done
  # systemd's EnvironmentFile= parser unescapes backslashes, strips outer whitespace and
  # interprets quotes, while load_env_file does not: refuse values where the two differ.
  for v in "${QOD_REQUIRED_VARS[@]}" "${QOD_OPTIONAL_VARS[@]}"; do
    val="${!v:-}"
    [ -n "$val" ] || continue
    case "$val" in *\\*) err "$v contains a backslash" ;; esac
    case "$val" in [[:space:]]*|*[[:space:]]) err "$v has leading or trailing whitespace" ;; esac
    case "$val" in *\"*|*\'*) err "$v contains a quote character" ;; esac
  done
  if [ -n "${QOD_PG_PORT:-}" ]; then
    if ! [[ "$QOD_PG_PORT" =~ ^[0-9]+$ ]]; then err "QOD_PG_PORT must be numeric"
    elif [ "$QOD_PG_PORT" = 5432 ]; then err "QOD_PG_PORT is 5432: use the port the OVHcloud console shows"; fi
  fi
  [ "${QOD_ACL_ENABLED:-}" = true ] || err "QOD_ACL_ENABLED must be true"
  [ "${QOD_REQUIRE_ENCRYPTION:-}" = true ] || err "QOD_REQUIRE_ENCRYPTION must be true"
  [ "${QOD_ON_DEMAND_HOST:-}" = 127.0.0.1 ] || err "QOD_ON_DEMAND_HOST must be 127.0.0.1 (REST only behind Caddy)"
  [ "${QOD_PG_EMBEDDED:-false}" != true ] || err "QOD_PG_EMBEDDED must not be true"
  [ "${QOD_NATIVE_CLIENT:-true}" = true ] || err "QOD_NATIVE_CLIENT must stay true"
  local jwt="${QOD_SESSION_JWT_SECRET:-}" adm="${QOD_ADMIN_PASSWORD:-}" key="${QOD_API_KEY:-}"
  [ "${#jwt}" -ge 32 ] || err "QOD_SESSION_JWT_SECRET must be at least 32 characters"
  [ "${#adm}" -ge 12 ] || err "QOD_ADMIN_PASSWORD must be at least 12 characters"
  [ "${#key}" -ge 20 ] || err "QOD_API_KEY must be at least 20 characters"
  local sv
  for sv in QOD_DEMO_ANALYST_PASSWORD QOD_DEMO_ENGINEER_PASSWORD QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD; do
    val="${!sv:-}"
    [ "${#val}" -ge 12 ] || err "$sv must be at least 12 characters (the smoke secret scan skips shorter values)"
  done
  # The JVM honours the LAST -Xmx: check that one.
  local opt xmx="" opts=()
  read -r -a opts <<<"${JAVA_OPTS:-}"
  for opt in ${opts[@]+"${opts[@]}"}; do case "$opt" in -Xmx*) xmx="$opt" ;; esac; done
  if [[ "$xmx" =~ ^-Xmx([0-9]+)([gGmM])$ ]]; then
    local num="${BASH_REMATCH[1]}" unit="${BASH_REMATCH[2]}"
    case "$unit" in g|G) [ "$num" -le 2 ] ;; *) [ "$num" -le 2048 ] ;; esac || err "JAVA_OPTS must set -Xmx2g or less"
  else
    err "JAVA_OPTS must set -Xmx2g or less"
  fi
  local data_bucket
  local data_path="${QOD_DUCKLAKE_DATA_PATH:-}"; data_bucket="${data_path#s3://}"; data_bucket="${data_bucket%%/*}"
  [ "${QOD_MANAGED_STORE_BUCKET:-}" != "$data_bucket" ] || err "QOD_MANAGED_STORE_BUCKET must differ from the data bucket"
  local cv c kind
  command -v python3 >/dev/null 2>&1 || err "python3 is needed to validate the CIDR lists"
  for cv in QOD_DEPLOY_ADMIN_CIDRS QOD_DEPLOY_CLIENT_CIDRS; do
    # One line per notable entry: "INVALID <cidr>" or "WORLD <cidr>" (prefix length 0 in any
    # spelling: 0.0.0.0/0, 0.0.0.0/00, ::/0, ::0/0, 10.0.0.0/0).
    while read -r kind c; do
      case "$kind" in
        INVALID) err "$cv has an invalid CIDR: $c" ;;
        WORLD) [ "$cv" != QOD_DEPLOY_ADMIN_CIDRS ] || err "$cv must not contain $c (a /0 is open to the world)" ;;
      esac
    done < <(
      # shellcheck disable=SC2086 # word-splitting the space-separated CIDR list is intended
      python3 -c '
import ipaddress, sys
for c in sys.argv[1:]:
    try:
        n = ipaddress.ip_network(c, strict=False)
    except ValueError:
        print("INVALID", c)
        continue
    if n.prefixlen == 0:
        print("WORLD", c)
' ${!cv:-})
  done
  local vlan="${QOD_DEPLOY_VRACK_VLAN:-}"
  if [ -n "$vlan" ]; then
    if ! [[ "$vlan" =~ ^(0|[1-9][0-9]{0,3})$ ]] || [ "$vlan" -gt 4094 ]; then
      err "QOD_DEPLOY_VRACK_VLAN must be an integer 0..4094"
    fi
  fi
  unset -f err
  return "$n"
}
