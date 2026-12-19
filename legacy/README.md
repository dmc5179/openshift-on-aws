# Legacy AWS templates

Older CloudFormation templates moved here, with their history, from
[openshift4-disconnected](https://github.com/dmc5179/openshift4-disconnected) (`cloudformation/<name>/`)
in December 2026. They are kept for reference. They are not maintained, not tested, not checked by
`tests/static.sh`, and not part of the shared template set in `cloudformation/`. Several are copies of
older UPI templates with hard-coded partitions or defaults; use `cloudformation/` and `variants/` for new
work.

| Path | What |
|---|---|
| `cloudformation/no_api/` | Older copy of the UPI stacks 01-06 |
| `cloudformation/govcloud/` | OpenShift 4.6 IPI into an existing GovCloud VPC |
| `cloudformation/zero-natgateway/` | VPC (new or existing) with one public subnet and NAT gateway and three private subnets |
| `cloudformation/registry/` | EC2 instance running a container registry, with its security groups and IAM role |
| `cloudformation/installer-roles/` | IAM role, policy and user with the permissions to install a cluster (see its README) |
| `cloudformation/aws-cluster-roles/` | IAM permissions for a running cluster (runtime, not install time) |
