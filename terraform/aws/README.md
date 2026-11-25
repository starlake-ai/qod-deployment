# quack-on-demand on AWS

| Stack | What it deploys |
| --- | --- |
| [`single-node/`](single-node/) | One EC2 instance running the QoD manager (local runtime), with the storage, catalog and network setup options |
| [`fleet/`](fleet/) | A fleet: `worker_count` VMs running QoD workers, `manager_count` (2 or more) active-active managers on the first of them, behind a Network Load Balancer, on RDS and S3 |

Shared modules live in [`modules/`](modules/).
