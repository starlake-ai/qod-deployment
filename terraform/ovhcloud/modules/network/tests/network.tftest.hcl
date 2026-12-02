mock_provider "ovh" {
  mock_resource "ovh_cloud_project_network_private" {
    defaults = {
      regions_openstack_ids = { GRA9 = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" }
    }
  }
  mock_resource "ovh_cloud_project_gateway" {
    defaults = {
      external_information = [{
        network_id = "ffffffff-0000-1111-2222-333333333333"
        ips        = [{ ip = "203.0.113.9", subnet_id = "44444444-5555-6666-7777-888888888888" }]
      }]
    }
  }
}

variables {
  service_name = "0123456789abcdef0123456789abcdef"
  region       = "GRA9"
  name         = "test"
  cidr         = "192.168.144.0/24"
}

run "no_gateway_no_egress_ip" {
  assert {
    condition     = output.gateway_external_ip == null && length(output.gateway_ids) == 0
    error_message = "without a gateway there is no egress IP"
  }
}

run "gateway_egress_ip" {
  variables {
    enable_gateway = true
  }

  assert {
    condition     = output.gateway_external_ip == "203.0.113.9"
    error_message = "the gateway's external IP is an output"
  }
}

run "subnet_on_the_regional_openstack_network" {
  assert {
    condition     = ovh_cloud_project_network_private_subnet_v2.subnet.network_id == "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    error_message = "the subnet takes the network's regional OpenStack UUID, not its pn- id (the API refuses it)"
  }
}
