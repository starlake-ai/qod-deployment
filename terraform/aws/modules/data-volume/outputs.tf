output "id" {
  description = "Volume id; cloud-init finds the disk by it (/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_<id without dash>)"
  value       = aws_ebs_volume.data.id
}
