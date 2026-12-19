# Variants

Each directory says what to set for one target. The templates in `cloudformation/` and the roles in
`playbooks/` are shared by every target: a difference between targets is a parameter or an Ansible
variable, never a copy of a template. Add a separate template only when a target needs a resource
shape the others don't have, and keep it usable by any target.

| Variant | Partition | Status |
|---|---|---|
| [commercial](commercial/README.md) | `aws` | Tested live (us-east-2) |
| [govcloud](govcloud/README.md) | `aws-us-gov` | Lints clean, not tested live |
| [c2s](c2s/README.md) | `aws-iso`, `aws-iso-b`, `aws-iso-f` | Offline checks; ISO-side facts come from `tests/iso-readonly-check.sh` |
| [outposts](outposts/README.md) | `aws` (or GovCloud), on Outposts racks | Planned |

Each variant has a `vars.yml.example`: only the variables that differ from the role defaults
(`playbooks/roles/provision_aws/defaults/main.yml`, `playbooks/roles/generate_ignition/defaults/main.yml`).
Merge it into your copy of `playbooks/group_vars/all/infra/aws.yml.example`, or pass it to
`tests/install-test.sh --vars`.
