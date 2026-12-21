# Variant: AWS Outposts racks

This variant is a user-provisioned OpenShift 4.22 cluster that runs the control plane, compute and
cluster load balancing on an AWS Outposts rack. It uses `platform: none`; the installer does not own
AWS infrastructure, and the templates do not add `kubernetes.io/cluster/<infra>` ownership tags.

## Support position

Red Hat documents extending an existing regional AWS VPC cluster with compute machines on an
Outpost. A whole cluster on an Outpost is not a documented topology. Obtain a Red Hat support
exception before relying on this design in production.

## Design

Two RHEL 9 EC2 instances run HAProxy for the API (6443), machine config service (22623), and ingress
(80 and 443). Both load-balancer addresses are published in the corresponding DNS A records; there
is no virtual IP, keepalived, NLB, or EC2 API failover. Port 22623 on the HAProxy hosts accepts only
the cluster's master and worker security groups.
For `Publish: external`, see "External publish on a rack" below.

### External publish on a rack

The local gateway is assumed to use direct VPC routing (DVR): on-premises networks reach the
instances' private addresses, and the Outpost subnet prefixes are advertised over BGP. Customer-owned
IP (CoIP) pools are not used. External publish (`api` and `*.apps` only, never `api-int` or 22623)
then has two options; choose per deployment:

| | `lb_external_address_mode: eip` | `lb_external_address_mode: none` |
|---|---|---|
| Address clients use | One regional Elastic IP per HAProxy host | The HAProxy private IPs, reached over DVR, optionally behind the customer's own NAT or firewall |
| Path | Service link to the region's internet gateway | Local gateway and the customer network; stays local |
| Service-link outage | External access stops | External access keeps working if the customer network does |
| LB subnets | Routed to the internet gateway | Outpost private subnets |
| Public DNS | Written by `install-test.sh` when the public zone exists | Printed; create it in the DNS the clients use |

The commercial simulation can test only the `eip` path from the internet.

The IngressController uses `HostNetwork` on workers instead of a `LoadBalancerService`. The image
registry is configured with `managementState: Removed`; provide supported persistent registry
storage before enabling it. Use gp3 EBS volumes on second-generation racks and gp2 on first-generation
racks. Instance types must be present in the rack's capacity pool.

The stack order for this mode is:

1. `01_vpc.yaml`
2. `lb-haproxy.yaml`
3. `03_cluster_security.yaml`
4. `04_cluster_bootstrap.yaml`, `05_cluster_master_nodes.yaml`, and `06_cluster_worker_node.yaml`

`02_cluster_infra.yaml` is not created. Its NLB path remains the default for `platform: aws`.

## Load balancer AMI

`lb_ami_id` is one required AMI input, not an AMI list or region map. Use a RHEL 9 AMI with HAProxy
preinstalled, for example one built with RHEL image builder. An AMI without HAProxy is usable only
when it can reach RHUI or another package repository during first boot. On a disconnected rack,
preinstall HAProxy. For a FIPS cluster, use a FIPS-enabled RHEL 9 AMI.

The template writes a non-listening placeholder configuration, enables the service without starting
that placeholder, and leaves the hosts reachable by SSH. The provisioning playbook then installs the
real HAProxy configuration and starts the service.

## Configure HAProxy

Run the HAProxy playbook after the bootstrap, control-plane, and worker stacks exist. It uses
`lb_private_ips`, `bootstrap_private_ip`, `master_private_ips`, and `worker_private_ips` when those
fixed addresses are set. An empty variable makes the playbook read the corresponding outputs from
`cf_stack_lb`, `cf_stack_bootstrap`, `cf_stack_masters`, or each
`<infrastructure_id>-worker-N` stack. Set `lb_ssh_private_key_file` to the private key for
`lb_key_name`; `lb_ssh_user` defaults to `ec2-user`, and `lb_ssh_common_args` can carry SSH proxy
arguments for a bastion. The play appends `StrictHostKeyChecking=accept-new` and stores host keys in
`lb_known_hosts_file`, which defaults to `{{ ignition_configs }}/lb_known_hosts`; removing the
cluster ignition directory therefore also clears trust for fixed addresses before a reinstall.
Every resolved frontend and backend address must be a plain IPv4 address.

HAProxy's global connection limit is `haproxy_maxconn` (default `20000`). API and machine-config
listeners retain one-hour client, server, and tunnel timeouts for watches. Ingress client and server
timeouts use `haproxy_ingress_timeout` (default `10m`) to release idle connections sooner, while its
one-hour tunnel timeout continues to support WebSockets.

Configure bootstrap as an API and machine-config backend while the cluster bootstraps:

```console
cd playbooks
ansible-playbook haproxy_config.yaml -e haproxy_bootstrap=present
```

After `wait-for bootstrap-complete` succeeds, remove bootstrap from both backend pools before
deleting its stack:

```console
ansible-playbook haproxy_config.yaml -e haproxy_bootstrap=absent
```

The playbook makes no changes when `cf_load_balancer_mode: nlb`. It does not write a kubeconfig or
use Systems Manager.

## Variables

Start with [`vars.yml.example`](vars.yml.example). The Outposts and local-gateway inputs are
`aws_outpost_arn`, `aws_availability_zone`, `aws_local_gateway_id`,
`aws_local_gateway_route_table_id`, and up to three entries in `aws_onprem_cidrs`. The load-balancer
inputs are `lb_ami_id`, `lb_instance_type`, `lb_key_name`, two `lb_subnet_ids`, two
`lb_private_ips`, `lb_external_address_mode`, `external_ingress_allowed_cidr`,
`internal_client_cidr`, `ssh_allowed_cidr`, `lb_create_placement_group`, and `lb_placement_spread_level`
(`host` when `aws_outpost_arn` is set, else `rack`: EC2 accepts host-level spread only on Outposts). `ssh_allowed_cidr`
defaults to `vpc_cidr`; set it to the narrower Ansible helper or admin network when possible. The
template and preflight reject `0.0.0.0/0` for the VPC, SSH, and internal-client CIDRs.

Set `external_api_allowed_cidr` and `external_ingress_allowed_cidr` when using external publish.
`lb_external_address_mode: eip` also requires external publish. When changing an existing stack,
change publish and both external CIDRs in the same update; CloudFormation evaluates the Rules before
updating resources. HAProxy instances require IMDSv2 by default and use an IMDS hop limit of 1.

Fixed node addressing uses `bootstrap_private_ip`, three `master_private_ips`, and one
`worker_private_ips` entry per worker. `cf_placement_group_name` places masters and workers in an
existing spread placement group. `aws_root_volume_type` controls the node root volumes.

For a VPC created by this flow, `lb_subnet_ids: []` is resolved after stack 01 exists. EIP mode
selects 01's public subnets; other modes select its private subnets. A one-AZ VPC repeats its one
selected subnet for both HAProxy hosts, which is valid with the two-instance spread placement group.
`lb_private_ips` remains explicit: choose two usable, non-reserved addresses in those selected
subnets. The preflight checks their subnet membership after stack 01 exists. With the T13 example's
`10.0.0.0/16` VPC and 01's default `SubnetBits=12`, public subnet 1 is `10.0.0.0/20` (12 host bits), so the example
uses `10.0.0.10` and `10.0.0.11`. Recalculate the addresses if the VPC or subnet sizing changes.

EIP mode also verifies that each selected subnet's effective route table has an active
`0.0.0.0/0` route to an Internet Gateway. HAProxy configuration connects to the stack's public EIPs
in this mode, while private DNS and HAProxy backend traffic continue to use private addresses.

RHEL 9 FIPS hosts accept RSA SSH authentication, not ED25519. The live preflight reads
`lb_key_name` and fails unless the EC2 key pair exists with `key_type=rsa`; set
`lb_ssh_private_key_file` to its matching private key.

The ready-to-fill commercial one-AZ example is
[`t13-external-eip.vars.yml.example`](t13-external-eip.vars.yml.example). It deliberately leaves
bootstrap, master, and worker fixed-IP variables empty: 04-06 let EC2 select addresses, and
`haproxy_config.yaml` reads them from stack outputs. It also defines `ignition_configs` explicitly,
uses gp3 for RHCOS, enables FIPS, and leaves the platform-none image registry at its installer
default `Removed` state. Run its full no-call transcript before approval:

```console
tests/install-test.sh --vars variants/outposts/t13-external-eip.vars.yml.example \
  --inventory <inventory> --stop-after teardown
```

The mode variables are `ocp_platform: none`, `cf_load_balancer_mode: none`, and `cf_stack_lb` (which
defaults to `<infrastructure_id>-lb`). `cf_load_balancer_mode: nlb` remains paired with
`ocp_platform: aws`.

## Install-test run order

Run `tests/install-test.sh` with the Outposts vars file and inventory. Its platform-none stages use
this order:

1. `vpc` creates `01_vpc.yaml` (or validates `cf_existing_vpc`).
2. `infra-security` creates `cf_stack_lb` from `lb-haproxy.yaml`, reruns the preflight after the LB
   security-group output exists, and then creates `03_cluster_security.yaml`. It does not create 02.
3. `dns` writes TTL-60 `api-int` and `api` A records with both LB private IPs. External `eip` mode
   also writes public `api` with both EIPs; if no public zone or EIP pair is available, the script
   prints the manual record required.
4. `ignition` generates the platform-none manifests. `nodes` creates 04, 05, and each 06 stack,
   then runs `haproxy_config.yaml` with `haproxy_bootstrap=present`.
5. `bootstrap` waits for bootstrap completion, reruns the HAProxy playbook with
   `haproxy_bootstrap=absent`, and deletes 04.
6. `install` waits for completion and writes `*.apps` TTL-60 A records with both private LB IPs,
   plus both EIPs in the public zone for External `eip` mode.
7. `teardown` deletes any remaining 04-06 stacks and then 03. It removes tracked DNS records before
   deleting `cf_stack_lb`, so a failed public-record deletion keeps the stack and its EIPs allocated.
   A script-created private zone is purged and removed; caller-owned private and public zones lose
   only A records listed in the cluster ignition directory's `.install-test-dns` state file. It then
   deletes 01 and removes the ignition directory and state file.

Without `--yes`, the command prints this complete sequence without calling AWS, Ansible, `oc`, or
the installer. A resumed `--from` run and `--teardown-only` use `cf_stack_lb` and rediscover hosted
zones the same way as a full run.

## Checking a real rack

Before installing, ask an operator with access to the rack to run the read-only inventory and send
back its output:

```console
tests/outposts-readonly-check.sh --region <parent-region> \
  --outpost <outpost-arn-or-id> --vpc <vpc-id> --out outposts-check.txt
```

The default instance-type request is `m6i.large,m5.xlarge,m5.2xlarge`; override it with
`--instance-types` to match the intended control-plane, worker, and HAProxy sizes. `--only r3,r7`
runs selected checks, and `--help` prints the complete invocation.

The script makes only STS `get-caller-identity`, Outposts `get-*`, and EC2 `describe-*` calls. It
filters responses locally with `jq`, masks every 12-digit account ID, omits names and tags, and
prints only customer-network prefix lengths rather than VIF addresses. A failed API call is masked,
the remaining checks still run, and the final status is nonzero if any check failed. Review subnet
CIDRs, Outpost/local-gateway/VPC IDs, and instance types before sharing if those identifiers are
sensitive in the receiving environment.

R4 reports gp2/gp3 types observed on existing rack volumes because AWS has no read-only API for
unallocated EBS type capability. `describe-volumes` also has no `outpost-arn` request filter, so the
script limits the response to gp2/gp3 in the parent AZ and matches each returned `OutpostArn`
locally. An empty result is therefore inconclusive. R11 reports the Outpost
lifecycle returned by `get-outpost`, but AWS exposes no direct service-link health field through
these Outposts/EC2 read APIs; `ACTIVE` must not be treated as proof that the service link is healthy.
R12 only describes existing host-level spread placement groups and never creates one.

## What can be simulated

A commercial-region VPC can exercise the platform-none manifests, fixed private addresses, HAProxy
hosts, EIPs, security rules, DNS records, and the complete stack/playbook flow. It cannot reproduce
Outpost placement, local-gateway route-table association, rack capacity and failure domains, service
link loss, or the storage and instance offerings of a specific rack. Those checks require an actual
first- or second-generation rack.
