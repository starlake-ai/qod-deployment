# quack-on-demand on AWS

| Stack | What it deploys |
| --- | --- |
| [`single-node/`](single-node/) | One EC2 instance running the QoD manager (local runtime), with the storage, catalog and network setup options |
| [`fleet/`](fleet/) | A fleet: `worker_count` VMs running QoD workers, `manager_count` (2 or more) active-active managers on the first of them, behind a Network Load Balancer, on RDS and S3 |
| [`kubernetes/`](kubernetes/) | An EKS cluster (system and NVMe query node groups), RDS and S3 or S3 Express One Zone, with QoD installed by the shared `qod-kubernetes` module; S3 and CloudWatch through Pod Identity |

Shared modules live in [`modules/`](modules/).
