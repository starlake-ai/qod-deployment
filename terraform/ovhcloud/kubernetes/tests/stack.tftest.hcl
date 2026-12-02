mock_provider "ovh" {}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
mock_provider "tls" {}
mock_provider "time" {}

variables {
  service_name = "0123456789abcdef0123456789abcdef"
}

# --- Inputs and cross-variable checks ---------------------------------------------

run "service_name_is_a_project_id" {
  command = plan

  variables {
    service_name = "my-project"
  }

  expect_failures = [var.service_name]
}

run "s3_region_lower_case" {
  command = plan

  variables {
    s3_region = "GRA"
  }

  expect_failures = [var.s3_region]
}

run "flex_query_flavor_refused" {
  command = plan

  variables {
    query_pool = { flavor = "b3-64-flex" }
  }

  expect_failures = [var.query_pool]
}

run "iops_query_flavor_refused" {
  command = plan

  variables {
    query_pool = { flavor = "i1-45" }
  }

  expect_failures = [var.query_pool]
}

run "network_cidr_clear_of_mks_ranges" {
  command = plan

  variables {
    network_cidr = "10.3.0.0/24"
  }

  expect_failures = [var.network_cidr]
}

run "lb_snat_cidrs_must_be_cidrs" {
  command = plan

  variables {
    lb_snat_cidrs = ["203.0.113.9"]
  }

  expect_failures = [var.lb_snat_cidrs]
}

run "standard_plan_refused_in_a_free_region" {
  command = plan

  variables {
    plan = "standard"
  }

  expect_failures = [terraform_data.inputs]
}

run "free_plan_refused_in_a_standard_region" {
  command = plan

  variables {
    region    = "RBX-A"
    s3_region = "rbx"
  }

  expect_failures = [terraform_data.inputs]
}

run "multi_az_region_needs_a_zone" {
  command = plan

  variables {
    region    = "EU-WEST-PAR"
    plan      = "standard"
    s3_region = "eu-west-par"
  }

  expect_failures = [terraform_data.inputs]
}

run "zone_refused_in_a_1az_region" {
  command = plan

  variables {
    availability_zone = "gra9-a"
  }

  expect_failures = [terraform_data.inputs]
}

run "high_performance_refused_in_3az_regions" {
  command = plan

  variables {
    region              = "EU-WEST-PAR"
    plan                = "standard"
    availability_zone   = "eu-west-par-a"
    s3_region           = "eu-west-par"
    object_storage_tier = "high_performance"
  }

  expect_failures = [terraform_data.inputs]
}

run "ldp_needs_its_token" {
  command = plan

  variables {
    telemetry_ldp = { host = "gra1.logs.ovh.com" }
  }

  expect_failures = [terraform_data.inputs]
}

run "ldp_token_needs_its_input" {
  command = plan

  variables {
    telemetry_ldp_token = "token-for-tests"
  }

  expect_failures = [terraform_data.inputs]
}

run "ldp_only_with_ovh_telemetry" {
  command = plan

  variables {
    telemetry_destination = "none"
    telemetry_ldp         = { host = "gra1.logs.ovh.com" }
    telemetry_ldp_token   = "token-for-tests"
  }

  expect_failures = [terraform_data.inputs]
}

run "ldp_on_its_syslog_port" {
  command = plan

  variables {
    telemetry_ldp       = { host = "gra1.logs.ovh.com" }
    telemetry_ldp_token = "token-for-tests"
  }

  assert {
    condition     = var.telemetry_ldp.port == 6514
    error_message = "LDP's RFC 5424 syslog TLS port by default"
  }
}

# --- Network, cluster and node pools -----------------------------------------------

run "cluster_defaults" {
  command = plan

  assert {
    condition     = ovh_cloud_project_kube.this.region == "GRA9" && ovh_cloud_project_kube.this.plan == "free" && ovh_cloud_project_kube.this.name == "qod-mks"
    error_message = "a Free cluster in GRA9 by default"
  }

  assert {
    condition     = one(ovh_cloud_project_kube.this.private_network_configuration).private_network_routing_as_default == false && one(ovh_cloud_project_kube.this.private_network_configuration).default_vrack_gateway == ""
    error_message = "Free-plan nodes keep their public IP as default route (S3 does not go through the gateway)"
  }

  assert {
    condition     = module.network.cidr == "192.168.144.0/24"
    error_message = "the cluster, the database and the load balancers share the vRack subnet"
  }

  assert {
    condition     = ovh_cloud_project_kube_nodepool.system.flavor_name == "c3-8" && ovh_cloud_project_kube_nodepool.system.desired_nodes == 1 && length(one(one(ovh_cloud_project_kube_nodepool.system.template).spec).taints) == 0
    error_message = "one untainted c3-8 system node by default"
  }

  assert {
    condition     = ovh_cloud_project_kube_nodepool.query.flavor_name == "c3-32" && ovh_cloud_project_kube_nodepool.query.desired_nodes == 1 && ovh_cloud_project_kube_nodepool.query.autoscale == false
    error_message = "one c3-32 query node (400 GB local root disk) by default: 40 GB of RAM with the system node, within the 44 GB GRA9 quota"
  }

  assert {
    condition     = one(one(ovh_cloud_project_kube_nodepool.query.template).metadata).labels["qod.starlake.ai/pool"] == "query"
    error_message = "query nodes carry the label query_pool_placement selects"
  }

  assert {
    condition     = length(one(one(ovh_cloud_project_kube_nodepool.query.template).spec).taints) == 1 && one(one(ovh_cloud_project_kube_nodepool.query.template).spec).taints[0]["key"] == "qod.starlake.ai/query" && one(one(ovh_cloud_project_kube_nodepool.query.template).spec).taints[0]["value"] == "true" && one(one(ovh_cloud_project_kube_nodepool.query.template).spec).taints[0]["effect"] == "NoSchedule"
    error_message = "query nodes are tainted so only placed query pods run there"
  }

  assert {
    condition     = time_sleep.volume_release.destroy_duration == "90s"
    error_message = "destroy waits for the CSI driver to delete released volumes before the cluster goes"
  }
}

run "standard_plan_rbx" {
  command = plan

  variables {
    region    = "RBX-A"
    plan      = "standard"
    s3_region = "rbx"
  }

  assert {
    condition     = ovh_cloud_project_kube.this.plan == "standard" && one(ovh_cloud_project_kube_nodepool.query.attach_floating_ips).enabled == true
    error_message = "on the Standard plan, query nodes get a floating IP so S3 traffic bypasses the gateway"
  }

  assert {
    condition     = ovh_cloud_project_kube_nodepool.query.availability_zones == null && ovh_cloud_project_kube_nodepool.system.availability_zones == null
    error_message = "a 1-AZ region takes no zone"
  }
}

run "multi_az_pins_both_pools_to_the_zone" {
  command = plan

  variables {
    region            = "EU-WEST-PAR"
    plan              = "standard"
    availability_zone = "eu-west-par-a"
    s3_region         = "eu-west-par"
  }

  assert {
    condition     = join(",", ovh_cloud_project_kube_nodepool.system.availability_zones) == "eu-west-par-a" && join(",", ovh_cloud_project_kube_nodepool.query.availability_zones) == "eu-west-par-a"
    error_message = "3-AZ regions pin both pools to the zone"
  }
}

# --- Catalog and object storage -------------------------------------------------------

run "catalog_defaults" {
  command = plan

  assert {
    condition     = ovh_cloud_project_database_database.postgres.name == "postgres" && ovh_cloud_project_database_database.postgres.engine == "postgresql"
    error_message = "the stack creates QoD's maintenance database, which OVH clusters lack"
  }

  assert {
    condition     = local.postgres.user == "avnadmin" && local.postgres.database == "qod" && local.postgres.cidr == "192.168.144.0/24"
    error_message = "QoD connects as avnadmin to qod, and its PostgreSQL egress is narrowed to the subnet"
  }

  assert {
    condition     = local.db_region == "GRA"
    error_message = "the database node takes the datacenter of the cluster's region (the API lists GRA, not GRA9)"
  }
}

run "db_region_follows_the_cluster_region" {
  command = plan

  variables {
    region    = "RBX-A"
    plan      = "standard"
    s3_region = "rbx"
  }

  assert {
    condition     = local.db_region == "RBX"
    error_message = "RBX-A's database datacenter is RBX"
  }
}

run "db_region_passes_3az_regions_through" {
  command = plan

  variables {
    region            = "EU-WEST-PAR"
    plan              = "standard"
    availability_zone = "eu-west-par-a"
    s3_region         = "eu-west-par"
  }

  assert {
    condition     = local.db_region == "EU-WEST-PAR"
    error_message = "3-AZ regions are database regions as they are"
  }
}

run "db_region_override" {
  command = plan

  variables {
    db_region = "SBG"
  }

  assert {
    condition     = local.db_region == "SBG"
    error_message = "db_region replaces the default database region"
  }
}

run "storage_defaults" {
  command = plan

  assert {
    condition     = local.s3.endpoint == "https://s3.gra.io.cloud.ovh.net" && local.s3.region == "gra" && local.s3.url_style == "vhost" && local.s3.use_ssl
    error_message = "standard tier: the io endpoint, vhost style, region gra"
  }

  assert {
    condition     = module.s3.region == "gra" && module.s3.endpoint == "https://s3.gra.io.cloud.ovh.net"
    error_message = "the S3 region and endpoint stay in lower case"
  }
}

run "bucket_region_upper_case" {
  command = plan

  assert {
    condition     = module.s3.bucket_region == "GRA"
    error_message = "the storage API takes the bucket's region in upper case (it refuses gra)"
  }
}

run "high_performance_uses_the_perf_endpoint" {
  command = plan

  variables {
    object_storage_tier = "high_performance"
  }

  assert {
    condition     = local.s3.endpoint == "https://s3.gra.perf.cloud.ovh.net" && local.s3.url_style == "vhost"
    error_message = "high_performance writes through the perf endpoint, whose default class is High Performance"
  }
}

# --- The QoD module call -----------------------------------------------------------------

run "qod_inputs_defaults" {
  command = plan

  assert {
    condition     = join(",", local.lb_snat_cidrs) == "192.168.144.0/24"
    error_message = "with vRack the load balancer reaches the nodes from the subnet, which the client policies admit"
  }

  assert {
    condition     = join(",", var.kube_api.cidrs) == "10.3.0.1/32" && join(",", var.kube_api.ports) == "443,6443"
    error_message = "the managers reach the MKS API proxy at 10.3.0.1, on 443 and 6443"
  }

  assert {
    condition     = var.storage_class == "csi-cinder-high-speed" && var.telemetry_destination == "ovh" && var.telemetry_ldp == null
    error_message = "the validated storage class, and OVH telemetry without LDP (Loki in the cluster) by default"
  }

  assert {
    condition     = output.query_pool_placement == yamlencode({ nodeSelector = { "qod.starlake.ai/pool" = "query" }, tolerations = [{ key = "qod.starlake.ai/query", operator = "Equal", value = "true", effect = "NoSchedule" }] })
    error_message = "query_pool_placement echoes the query pool's label and taint"
  }

  assert {
    condition     = output.nodes_subnet_cidr == "192.168.144.0/24" && startswith(output.kubeconfig_command, "(umask 077; terraform show -json")
    error_message = "the subnet and a kubeconfig command (no secret output)"
  }

  assert {
    condition     = output.lb_address == null
    error_message = "no client load balancer while flightsql_allowed_cidrs is empty (the module's own output)"
  }

  assert {
    condition     = output.telemetry_namespace == "qod-telemetry" && output.grafana_command != null && output.grafana_password_command != null
    error_message = "telemetry_destination = ovh reaches the module: its telemetry namespace and Grafana commands are set"
  }
}

run "network_cidr_reaches_every_consumer" {
  command = plan

  variables {
    network_cidr = "172.16.20.0/24"
  }

  assert {
    condition     = module.network.cidr == "172.16.20.0/24" && output.nodes_subnet_cidr == "172.16.20.0/24"
    error_message = "the subnet is network_cidr"
  }

  assert {
    condition     = local.postgres.cidr == "172.16.20.0/24"
    error_message = "the postgres object the module call takes narrows the pods' PostgreSQL egress to network_cidr"
  }

  assert {
    condition     = join(",", local.lb_snat_cidrs) == "172.16.20.0/24"
    error_message = "lb_snat_cidrs follows network_cidr"
  }
}

run "telemetry_none_reaches_the_module" {
  command = plan

  variables {
    telemetry_destination = "none"
  }

  assert {
    condition     = output.telemetry_namespace == null && output.grafana_command == null && output.grafana_password_command == null
    error_message = "telemetry_destination reaches the module: none installs no collector and no Grafana"
  }
}

run "lb_snat_cidrs_opt_out" {
  command = plan

  variables {
    lb_snat_cidrs = []
  }

  assert {
    condition     = length(local.lb_snat_cidrs) == 0
    error_message = "[] admits no load balancer address"
  }
}

run "lb_snat_cidrs_override" {
  command = plan

  variables {
    lb_snat_cidrs = ["203.0.113.9/32"]
  }

  assert {
    condition     = join(",", local.lb_snat_cidrs) == "203.0.113.9/32"
    error_message = "an explicit list replaces the subnet"
  }
}
