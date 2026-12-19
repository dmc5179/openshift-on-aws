# Variant: AWS GovCloud

The `aws-us-gov` partition (`us-gov-west-1`, `us-gov-east-1`). `tests/static.sh` lints every template
for GovCloud, but no live test has run there yet.

- `aws_region`: `us-gov-west-1` or `us-gov-east-1`.
- `region_ca`: leave empty. GovCloud endpoints use public CAs.
- `rhcos_ami_id`: a RHCOS AMI imported into the GovCloud account (required).
- ARNs and service principals come from `${AWS::Partition}` and `${AWS::URLSuffix}`, so nothing in
  the templates changes.
- The global services are served from `us-gov-west-1` (for example `tagging.us-gov-west-1`); the
  disconnected test VPC adds those names to its allow-list automatically.

Live checks still to run: `tests/aws-check.sh` (read level, then the stack level), and the `iam_roles.yaml`
scenario in `tests/stack-test.sh`, whose ARNs should show `aws-us-gov`.
