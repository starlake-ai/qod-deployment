output "id" {
  description = "Volume id; cloud-init finds the attached disk by it (/dev/disk/by-id/virtio-<first 20 chars>)"
  value       = openstack_blockstorage_volume_v3.data.id
}
