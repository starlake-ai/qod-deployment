locals {
  # The Amazon VPC CNI agent filters egress in eBPF on the pod's interface,
  # before kube-proxy's DNAT: it sees what the managers dial, the kubernetes
  # Service ClusterIP on 443, never the API server endpoints (which EKS moves,
  # observed within two hours). The ClusterIP alone is therefore enough, and
  # it is known before the cluster exists: no Kubernetes read at plan time.
  kube_api = {
    cidrs = ["${local.api_cluster_ip}/32"]
    ports = [443]
  }

  # Pod Identity: the AWS SDK in the query pods fetches credentials from the
  # EKS Pod Identity agent on their node, http://169.254.170.23/v1/credentials.
  extra_egress = [{
    port  = 80
    cidrs = ["169.254.170.23/32"]
  }]

  # postgres.cidr narrows the managers' and query pods' 5432 egress to the VPC.
  postgres = {
    host     = module.rds.host
    port     = module.rds.port
    user     = module.rds.username
    database = "qod"
    cidr     = var.vpc_cidr
  }

  telemetry_cloudwatch = local.cloudwatch ? {
    region            = var.region
    log_group         = local.log_group
    metrics_namespace = var.cloudwatch_metrics_namespace
  } : null
}

module "qod" {
  source = "../../modules/qod-kubernetes"

  namespace        = var.namespace
  qod_version      = var.qod_version
  manager_replicas = var.manager_replicas
  admin_password   = var.admin_password

  postgres          = local.postgres
  postgres_password = module.rds.password

  # No keys: the query pods sign with the Pod Identity role above
  # (aws_eks_pod_identity_association.qod).
  data_path             = local.data_path
  s3                    = local.s3
  s3_static_credentials = false

  # The EKS webhook injects Pod Identity credentials only into pods created
  # after the association exists. The associations are built from the
  # module's service account outputs, so they cannot sit in depends_on (a
  # cycle); naming them in each service account's annotations makes the QoD
  # and collector releases wait for them instead, and records which
  # association gives each account its AWS identity.
  service_account_annotations = {
    "qod.starlake.ai/pod-identity-association" = aws_eks_pod_identity_association.qod.association_arn
  }
  telemetry_service_account_annotations = local.cloudwatch ? {
    "qod.starlake.ai/pod-identity-association" = aws_eks_pod_identity_association.collector[0].association_arn
  } : {}

  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  rest_ui_public          = var.rest_ui_public
  operator_cidr           = var.operator_cidr
  lb_service_type         = "LoadBalancer"
  lb_annotations          = var.lb_annotations

  tls_mode     = var.tls_mode
  tls_cert_pem = var.tls_cert_pem
  tls_key_pem  = var.tls_key_pem

  query_default_cpu    = var.query_default_cpu
  query_default_memory = var.query_default_memory

  kube_api     = local.kube_api
  extra_egress = local.extra_egress

  telemetry_destination           = var.telemetry_destination
  telemetry_cloudwatch            = local.telemetry_cloudwatch
  telemetry_otlp                  = var.telemetry_otlp
  telemetry_otlp_headers          = var.telemetry_otlp_headers
  telemetry_remote_write          = var.telemetry_remote_write
  telemetry_remote_write_password = var.telemetry_remote_write_password
  telemetry_loki_password         = var.telemetry_loki_password
  storage_class                   = kubernetes_storage_class_v1.gp3.metadata[0].name

  # Destroy order: the module's LoadBalancer Services (and with them the NLBs
  # and their node security group rules) and the Helm releases go first, while
  # the nodes, add-ons, admin access, IAM policies and endpoints still exist,
  # and before the network: an NLB still in the VPC would block the internet
  # gateway's detach and the NAT gateway's public subnet.
  depends_on = [
    module.network,
    aws_eks_node_group.system,
    aws_eks_node_group.query,
    aws_eks_addon.vpc_cni,
    aws_eks_addon.kube_proxy,
    aws_eks_addon.pod_identity_agent,
    aws_eks_addon.coredns,
    aws_eks_addon.ebs_csi,
    aws_eks_access_policy_association.admin,
    aws_iam_role_policy.qod,
    aws_iam_role_policy.collector,
    aws_cloudwatch_log_group.qod,
    aws_vpc_endpoint.s3express,
    aws_ec2_tag.subnet,
  ]
}
