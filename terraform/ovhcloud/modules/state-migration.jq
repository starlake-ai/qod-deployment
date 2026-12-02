# Rewrites a Terraform state written by the OVH modules before 2026-12 (see
# "Upgrading an existing state" in terraform/ovhcloud/README.md):
# - each ovh_cloud_project_network_private_subnet_v2 takes, as network_id,
#   the regional OpenStack UUID its module's private network records
#   (regions_openstack_ids) instead of the pn-<n>_<vlan> id;
# - each ovh_cloud_project_storage takes its region in upper case (gra -> GRA),
#   in region_name and in its id.
# It stops with an error, and writes nothing, when a subnet's network or
# region has no OpenStack id in the state or a bucket's id is malformed.
# Usage: terraform state pull | jq -f state-migration.jq > migrated.tfstate
#        terraform state push migrated.tfstate
([.resources[] | select(.type == "ovh_cloud_project_network_private") | {key: (.module // ""), value: .instances[0].attributes.regions_openstack_ids}] | from_entries) as $ids
| .resources |= map(
    if .type == "ovh_cloud_project_network_private_subnet_v2" then
      (.module // "") as $m
      | .instances |= map(
          .attributes.region as $r
          | .attributes.network_id = ($ids[$m][$r]
              // error("no OpenStack id for region \($r) of the private network in \(if $m == "" then "the root module" else $m end): nothing rewritten")))
    elif .type == "ovh_cloud_project_storage" then
      .instances |= map(.attributes |= (
          (.region_name // error("a bucket in \(.id // "?") has no region_name: nothing rewritten")) as $r
          | (.id | split("/")) as $p
          | if ($p | length) != 3 then error("bucket id \(.id) is not <project>/<region>/<name>: nothing rewritten") else . end
          | .region_name = ($r | ascii_upcase)
          | .id = ([$p[0], ($p[1] | ascii_upcase), $p[2]] | join("/"))))
    else . end)
| .serial += 1
