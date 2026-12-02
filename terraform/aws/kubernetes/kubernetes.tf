# EKS has no default storage class (gp2 exists, not default). gp3 through the
# EBS CSI driver, encrypted, bound where the pod lands, and expandable; the
# default, so Prometheus and Loki (in_cluster) and any PVC get it.
resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name        = "gp3"
    annotations = { "storageclass.kubernetes.io/is-default-class" = "true" }
  }

  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = {
    type      = "gp3"
    encrypted = "true"
  }

  depends_on = [aws_eks_addon.ebs_csi, aws_eks_access_policy_association.admin]
}
