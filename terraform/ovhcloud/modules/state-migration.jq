# Rewrites a Terraform state written by the OVH modules before 2026-12 (see
# "Upgrading an existing state" in terraform/ovhcloud/README.md):
# - each ovh_cloud_project_network_private_subnet_v2 takes, as network_id,
#   the regional OpenStack UUID its module's private network records
#   (regions_openstack_ids) instead of the pn-<n>_<vlan> id;
# - each ovh_cloud_project_storage takes its region in upper case (gra -> GRA),
#   in region_name and in its id.
# Usage: terraform state pull | jq -f state-migration.jq > migrated.tfstate
#        terraform state push migrated.tfstate
([.resources[] | select(.type == "ovh_cloud_project_network_private") | {key: (.module // ""), value: .instances[0].attributes.regions_openstack_ids}] | from_entries) as $ids
| .resources |= map(
    if .type == "ovh_cloud_project_network_private_subnet_v2" then
      (.module // "") as $m
      | .instances |= map(.attributes.network_id = ($ids[$m][.attributes.region] // .attributes.network_id))
    elif .type == "ovh_cloud_project_storage" then
      .instances |= map(.attributes |= (.region_name |= ascii_upcase | .id |= (split("/") | .[1] |= ascii_upcase | join("/"))))
    else . end)
| .serial += 1
