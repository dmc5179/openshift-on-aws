# Variant: AWS secret and ISO regions

The ISO partitions: `aws-iso` (`us-iso-*`, C2S), `aws-iso-b` (`us-isob-*`, SC2S) and `aws-iso-f`
(`us-isof-*`). Red Hat documents support for `us-iso-east-1` and `us-isob-east-1`; the templates are
partition-neutral and also lint for ISO-F.

- `aws_region`: the ISO region.
- `region_ca`: the PEM of the region CA (required). It becomes 04's `RegionCertificateAuthority` and
  part of `additionalTrustBundle`. Also export `AWS_CA_BUNDLE=<region CA file>` for boto3 and the
  `aws` CLI.
- `rhcos_ami_id`: a customer-built RHCOS AMI (required). See
  [openshift4-aws-rhcos-ami-import](https://github.com/dmc5179/openshift4-aws-rhcos-ami-import).
- `cf_vpc_endpoint_service_prefix`: check it in the region with
  `aws ec2 describe-vpc-endpoint-services --query ServiceNames`.
- A mirror registry and image mirroring are always needed: the cluster has no access to commercial
  endpoints, whether publish is Internal or External.
- `mtu`: the cluster network MTU (`cluster-network-03-config`). Set it from the instance network MTU
  in the region, less the OVN-Kubernetes overhead.
- Keep the AWS SDK on the helper host current: an SDK older than a partition sends calls to
  `amazonaws.com`. The preflight checks this.

Facts that can only be learned inside an ISO region come from `tests/iso-readonly-check.sh`, run by
someone with access (read-only, account IDs masked). Details: `cloudformation/README.md`, "ISO region
notes".
