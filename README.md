# openshift-on-aws

CloudFormation templates and Ansible playbooks for installing OpenShift Container Platform on AWS with
user-provisioned infrastructure (UPI). One template set serves every target; the differences between
targets are parameters and variables, not separate copies of the templates.

| Target | Status |
|---|---|
| AWS secret and ISO regions (`us-iso-*` C2S, `us-isob-*` SC2S, `us-isof-*`) | Main target of the templates. Offline checks for every ISO partition; live tests run in commercial AWS (no ISO access). |
| Commercial AWS | Tested live: full installs, External publish, NLB security groups, FIPS bastion. |
| AWS GovCloud | Lints clean; not yet tested live. |
| AWS Outposts (second-generation racks, whole cluster on the Outpost) | Planned. See `variants/outposts/README.md`. |

## Layout

| Path | What |
|---|---|
| `cloudformation/` | The UPI stacks: `01_vpc.yaml` (VPC, subnets, endpoints), `02_cluster_infra.yaml` (NLBs, Route 53), `03_cluster_security.yaml`, `04_cluster_bootstrap.yaml`, `05_cluster_master_nodes.yaml`, `06_cluster_worker_node.yaml`, and `iam_roles.yaml`. Run book: `cloudformation/README.md`. |
| `playbooks/` | Ansible for the CloudFormation path: `cloudformation_preflight.yaml` (checks and stack parameters), `generate_ignition.yaml` (install-config, manifests, ignition with a fixed infra ID), `cloudformation_targets.yaml` (load balancer targets). Roles `provision_aws` and `generate_ignition`. Variables: `playbooks/group_vars/all/infra/aws.yml.example`. |
| `variants/` | Settings for each target (`commercial`, `govcloud`, `c2s`, `outposts`): what to set and why. No template copies. |
| `tests/` | Offline checks (`static.sh` runs cfn-lint for commercial, GovCloud and every ISO partition, plus yamllint, Ansible syntax checks and the offline tests), live runners (`aws-check.sh`, `stack-test.sh`, `install-test.sh`, `bastion.sh`) and the test plan, `tests/TESTING.md`. |
| `disconnected_vpc/` | A test environment, not an OpenShift template: a VPC whose private subnets reach only the AWS endpoints OpenShift needs (no Red Hat, Quay or internet), with an optional bastion and Quay mirror registry. It simulates an air-gapped region in commercial AWS. |
| `legacy/` | Older AWS templates from openshift4-disconnected (`no_api`, `govcloud`, `zero-natgateway`, `registry`, IAM roles), kept for reference only: unmaintained and not linted. See `legacy/README.md`. |

## Quick start

1. Read `cloudformation/README.md` ("Order") and pick a variant in `variants/`.
2. Copy `playbooks/group_vars/all/infra/aws.yml.example` and `playbooks/inventory.example`, and set the
   variables the variant lists.
3. Install the pinned dependencies: `ansible-galaxy collection install -r playbooks/requirements.yml`
   and `pip install -r playbooks/requirements.txt`.
4. Run the offline checks: `tests/static.sh`.
5. Install stage by stage with `tests/install-test.sh --vars <vars.yml> --inventory <hosts>` (a dry run
   prints every command; `--yes` runs them). See `tests/TESTING.md` for the live test plan and the rules
   for test accounts shared with other teams.

## Requirements and conventions

- The RHCOS AMI is always one required input (`rhcos_ami_id`); there are no AMI maps.
- No AWS Systems Manager: no parameters, `resolve:ssm`, SecureString or Session Manager. Secrets go to
  AWS Secrets Manager.
- Both `publish: Internal` and `publish: External` are supported.
- Templates are partition-neutral: `${AWS::Partition}`, `${AWS::URLSuffix}`, and the VPC endpoint
  service prefix is a parameter.

## History

This content was moved, with its git history, from
[openshift4-disconnected](https://github.com/dmc5179/openshift4-disconnected) (`cloudformation/c2s/`,
`cloudformation/disconnected_vpc/` and the AWS playbooks) in December 2026. Commit IDs mentioned in older
commit messages and documents refer to that repository.

## License

Apache License 2.0. See `LICENSE`.
