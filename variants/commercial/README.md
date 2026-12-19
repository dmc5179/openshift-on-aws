# Variant: commercial AWS

The `aws` partition. This is where the templates are tested live (us-east-2): full installs that
create their own VPC or use an existing one, Internal and External publish, and NLB security groups.

- `aws_region`: a commercial region.
- `region_ca`: leave empty. Commercial endpoints use public CAs.
- `rhcos_ami_id`: the RHCOS AMI for the region (required; there are no AMI maps).
- `cf_vpc_endpoint_service_prefix`: `com.amazonaws` (the default).
- `ocp_cluster_publish`: `Internal` or `External`. External needs `external_api_allowed_cidr` and a
  public Route 53 zone for the base domain.

See `tests/TESTING.md` for the live test plan, and its "Live runs in a shared account" section before
testing in an account that other people use.
