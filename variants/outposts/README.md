# Variant: AWS Outposts racks (planned)

Goal: a user-provisioned OpenShift cluster that runs entirely on second-generation AWS Outposts racks:
control plane, compute and the cluster's load balancing on the Outpost.

## Support position (OpenShift 4.22 documentation)

- IPI with compute on Outposts was a Technology Preview in 4.14 and was removed in 4.15.
- The documented method since 4.15 is to install a cluster into an existing VPC in the region and then
  add compute machines on the Outpost with a compute machine set ("Extending an AWS VPC cluster into an
  AWS Outpost").
- A whole cluster on an Outpost is not documented. Confirm the support position with Red Hat before
  relying on it.

## Documented Outposts limits that shape this design

- AWS Outposts has no Network Load Balancer or Classic Load Balancer; only Application Load Balancers
  (through the AWS Load Balancer Operator). The API (6443) and machine config server (22623) need TCP
  pass-through, so they need a load balancer that runs on the rack (for example HAProxy and keepalived
  on EC2 instances), and the default ingress cannot publish a `LoadBalancer` service.
- No EBS gp3 on Outposts: node volumes and the default storage class must use gp2.
- An Outpost is tied to one availability zone and uses a dedicated subnet, so there is no multi-AZ
  spread; failure domains are racks.
- The cluster network MTU may need to be lowered for Outpost subnets.

## Expected changes (not implemented yet)

| Area | Change |
|---|---|
| `01_vpc.yaml` | Optional `OutpostArn` on the subnets; local gateway route table association for on-premises access |
| `02_cluster_infra.yaml` | A load balancer mode that skips the NLBs; Route 53 records point at the on-rack load balancer |
| New `lb-haproxy.yaml` | On-rack API, machine config and ingress load balancer (usable by any target without NLBs) |
| `04`–`06` | `aws_root_volume_type: gp2` (the variable already exists); instance types limited to what the rack has |
| `generate_ignition` | Ingress `endpointPublishingStrategy` other than `LoadBalancerService`; MTU; `gp2-csi` default storage class |
| Operations | Behaviour when the service link to the region is down: AWS APIs (EC2, Route 53, S3, IAM, STS) become unreachable while workloads keep running |

Second-generation rack specifics (instance families, local gateway routing modes, capacity) are AWS
documentation and still need to be checked.
