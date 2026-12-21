#!/usr/bin/env bash
# Simulate an Outposts service-link outage on a running T13 platform-none cluster by replacing
# only the public/private cluster-subnet NACL associations. Dry run is the default; --yes is
# required for every AWS/oc/curl call and for state/report writes.
set -euo pipefail

usage() {
  cat <<'EOF'
usage: outage-sim.sh --infra-id <id> --region <r> --onprem-cidr <helper/32>
                     [--state-dir <dir>] {plan|cut|observe|restore} [--yes]

plan is read-only. cut permits only VPC-local and on-premises traffic on the cluster subnets;
observe writes a Markdown checklist report; restore reinstates the exact recorded NACLs.
Every mode is a dry run unless --yes is present.
EOF
}

infra_id=""
region=""
onprem_cidr=""
state_dir=""
mode=""
yes=false

while [ $# -gt 0 ]; do
  case $1 in
    --infra-id) infra_id=${2:-}; shift 2 ;;
    --region) region=${2:-}; shift 2 ;;
    --onprem-cidr) onprem_cidr=${2:-}; shift 2 ;;
    --state-dir) state_dir=${2:-}; shift 2 ;;
    --yes) yes=true; shift ;;
    plan|cut|observe|restore)
      [ -z "$mode" ] || { echo "only one mode may be selected" >&2; exit 2; }
      mode=$1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -n "$infra_id" ] && [ -n "$region" ] && [ -n "$onprem_cidr" ] && [ -n "$mode" ] || {
  usage >&2
  exit 2
}
[[ $infra_id =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] || {
  echo "refusing --infra-id '$infra_id': letters, digits, . _ - only" >&2
  exit 2
}

valid_host_cidr() {
  local addr=${1%/32} octet
  [ "$addr/32" = "$1" ] || return 1
  IFS=. read -r -a octets <<<"$addr"
  [ "${#octets[@]}" -eq 4 ] || return 1
  for octet in "${octets[@]}"; do
    [[ $octet =~ ^[0-9]{1,3}$ ]] && ((10#$octet <= 255)) || return 1
  done
}
valid_host_cidr "$onprem_cidr" || {
  echo "refusing --onprem-cidr '$onprem_cidr': the helper must be one IPv4 /32" >&2
  exit 2
}

state_dir=${state_dir:-./outage-sim-$infra_id}
state_file=$state_dir/state.json
created_file=$state_dir/created.txt
vpc_stack=$infra_id-vpc
lb_stack=$infra_id-lb

export AWS_REGION=$region AWS_DEFAULT_REGION=$region AWS_PAGER=""

redact_stream() {
  sed -E \
    -e ':account' \
    -e 's/(^|[^[:digit:]])[[:digit:]]{12}([^[:digit:]]|$)/\1<acct>\2/' \
    -e 't account' \
    -e 's/(A[K]IA|A[S]IA|A[S]UC|A[B]CA)[0-9A-Z]{12,}/<REDACTED-AWS-KEY>/g' \
    -e 's/(aws_secret_access_key|aws_access_key_id|AWS_SECRET_ACCESS_KEY|AWS_ACCESS_KEY_ID|AWS_SESSION_TOKEN|session_token)([[:space:]]*[:=][[:space:]]*).*/\1\2<REDACTED>/'
}

dry() { printf 'DRY RUN:'; printf ' %q' "$@"; echo; }

run() { # Every mutating AWS call (and observe command) passes through here.
  if ! $yes; then dry "$@"; return 0; fi
  "$@" 2>&1 | redact_stream
}

run_get() { # run_get <dry-placeholder> <command...>; DRY RUN goes to stderr, data to stdout.
  local placeholder=$1 output rc=0
  shift
  if ! $yes; then
    dry "$@" >&2
    printf '%s\n' "$placeholder"
    return 0
  fi
  output=$("$@" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$output" | redact_stream >&2
    return "$rc"
  fi
  printf '%s\n' "$output" | redact_stream
}

require_live_tools() {
  local tool
  $yes || return 0
  for tool in aws jq; do
    command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
  done
}

stack_output() { # stack_output <stack-json> <key>
  jq -r --arg key "$2" '.Stacks[0].Outputs[]? | select(.OutputKey == $key) | .OutputValue' <<<"$1"
}

# Set discovery_json, vpc_id and vpc_cidr. This is the exact-ID ownership check used by plan/cut:
# IDs come only from <infra>-vpc outputs, and every subnet and current NACL must report that VPC.
discover() {
  local stack_json public_csv private_csv subnet_json sid kind nacl_json count assoc_count
  local assoc_id nacl_id nacl_vpc subnet_vpc
  local -a public_subnets private_subnets subnet_ids

  stack_json=$(run_get '{"Stacks":[{"StackName":"<infra>-vpc","Outputs":[]}]}' \
    aws cloudformation describe-stacks --stack-name "$vpc_stack" --output json) || {
      echo "FAIL: cannot read stack '$vpc_stack'" >&2; return 1;
    }
  if $yes; then
    [ "$(jq -r '.Stacks | length' <<<"$stack_json")" -eq 1 ] &&
      [ "$(jq -r '.Stacks[0].StackName' <<<"$stack_json")" = "$vpc_stack" ] || {
        echo "FAIL: CloudFormation did not return the exact stack '$vpc_stack'" >&2; return 1;
      }
  fi

  vpc_id=$(stack_output "$stack_json" VpcId)
  vpc_cidr=$(stack_output "$stack_json" VpcCidr)
  public_csv=$(stack_output "$stack_json" PublicSubnetIds)
  private_csv=$(stack_output "$stack_json" PrivateSubnetIds)
  if ! $yes; then
    vpc_id="<$vpc_stack.VpcId>"
    vpc_cidr="<$vpc_stack.VpcCidr>"
    public_csv="<$vpc_stack.PublicSubnetIds>"
    private_csv="<$vpc_stack.PrivateSubnetIds>"
  fi
  [ -n "$vpc_id" ] && [ "$vpc_id" != null ] && [ -n "$vpc_cidr" ] && [ "$vpc_cidr" != null ] || {
    echo "FAIL: '$vpc_stack' lacks VpcId or VpcCidr; refusing a VPC not owned by that stack" >&2
    return 1
  }
  [ -n "$public_csv" ] && [ "$public_csv" != null ] &&
    [ -n "$private_csv" ] && [ "$private_csv" != null ] || {
      echo "FAIL: '$vpc_stack' must output both PublicSubnetIds and PrivateSubnetIds" >&2
      return 1
    }

  IFS=, read -r -a public_subnets <<<"$public_csv"
  IFS=, read -r -a private_subnets <<<"$private_csv"
  subnet_ids=("${public_subnets[@]}" "${private_subnets[@]}")
  if ! $yes; then
    discovery_json=$(jq -n --arg v "$vpc_id" --arg c "$vpc_cidr" \
      '{vpc_id:$v,vpc_cidr:$c,subnets:[]}')
    return 0
  fi

  subnet_json=$(run_get '{}' aws ec2 describe-subnets --subnet-ids "${subnet_ids[@]}" --output json) || return 1
  count=$(jq '.Subnets | length' <<<"$subnet_json")
  [ "$count" -eq "${#subnet_ids[@]}" ] || {
    echo "FAIL: expected ${#subnet_ids[@]} exact stack subnets, AWS returned $count" >&2; return 1;
  }

  discovery_json=$(jq -n --arg v "$vpc_id" --arg c "$vpc_cidr" \
    '{vpc_id:$v,vpc_cidr:$c,subnets:[]}')
  for sid in "${subnet_ids[@]}"; do
    subnet_vpc=$(jq -r --arg sid "$sid" '.Subnets[] | select(.SubnetId == $sid) | .VpcId' <<<"$subnet_json")
    [ "$subnet_vpc" = "$vpc_id" ] || {
      echo "FAIL: exact-ID safety: stack subnet $sid reports VPC '$subnet_vpc', not '$vpc_id'" >&2
      return 1
    }
    case ",${public_csv}," in *,"$sid",*) kind=public ;; *) kind=private ;; esac
    nacl_json=$(run_get '{}' aws ec2 describe-network-acls \
      --filters "Name=association.subnet-id,Values=$sid" --output json) || return 1
    count=$(jq '.NetworkAcls | length' <<<"$nacl_json")
    assoc_count=$(jq --arg sid "$sid" '[.NetworkAcls[].Associations[]? | select(.SubnetId == $sid)] | length' <<<"$nacl_json")
    [ "$count" -eq 1 ] && [ "$assoc_count" -eq 1 ] || {
      echo "FAIL: exact-ID safety: expected one current NACL association for $sid" >&2; return 1;
    }
    nacl_vpc=$(jq -r '.NetworkAcls[0].VpcId' <<<"$nacl_json")
    [ "$nacl_vpc" = "$vpc_id" ] || {
      echo "FAIL: exact-ID safety: NACL for $sid belongs to '$nacl_vpc', not '$vpc_id'" >&2; return 1;
    }
    assoc_id=$(jq -r --arg sid "$sid" '.NetworkAcls[0].Associations[] | select(.SubnetId == $sid) | .NetworkAclAssociationId' <<<"$nacl_json")
    nacl_id=$(jq -r '.NetworkAcls[0].NetworkAclId' <<<"$nacl_json")
    discovery_json=$(jq --arg sid "$sid" --arg kind "$kind" --arg aid "$assoc_id" --arg nid "$nacl_id" \
      '.subnets += [{subnet_id:$sid,kind:$kind,original_association_id:$aid,original_network_acl_id:$nid,outage_association_id:null}]' \
      <<<"$discovery_json")
  done
}

print_plan() {
  echo "VPC stack: $vpc_stack"
  echo "VPC: $vpc_id ($vpc_cidr)"
  if $yes; then
    jq -r '.subnets[] | "  \(.kind) \(.subnet_id): association \(.original_association_id) -> original NACL \(.original_network_acl_id)"' <<<"$discovery_json"
  else
    echo "  public/private subnet IDs and exact current associations: read from $vpc_stack on --yes"
  fi
  echo "Cut would create one NACL named $infra_id-outage-sim in $vpc_id."
  echo "  ALLOW ingress+egress all protocols: $vpc_cidr and $onprem_cidr"
  echo "  DENY everything else (the NACL's implicit deny); no routes, security groups, or instances change."
  echo "  Replace only the listed public/private subnet associations; record exact originals in $state_file."
}

load_state() {
  [ -f "$state_file" ] || { echo "FAIL: no state file: $state_file" >&2; return 1; }
  [ -f "$created_file" ] || { echo "FAIL: no created-ID file: $created_file" >&2; return 1; }
  jq -e . "$state_file" >/dev/null || { echo "FAIL: invalid JSON: $state_file" >&2; return 1; }
  state_vpc=$(jq -r '.vpc_id' "$state_file")
  outage_nacl_id=$(jq -r '.outage_network_acl_id' "$state_file")
  created_nacl_id=$(awk '$1 == "network-acl" {print $2}' "$created_file")
  [ "$(awk '$1 == "network-acl" {n++} END {print n+0}' "$created_file")" -eq 1 ] &&
    [ "$created_nacl_id" = "$outage_nacl_id" ] || {
      echo "FAIL: exact-ID safety: state NACL does not exactly match the one created.txt entry" >&2; return 1;
    }
  [ "$(jq -r '.infra_id' "$state_file")" = "$infra_id" ] &&
    [ "$(jq -r '.region' "$state_file")" = "$region" ] || {
      echo "FAIL: state belongs to another infra ID or region" >&2; return 1;
    }
}

verify_state_scope() { # Re-establish stack ownership before resuming a cut or restoring.
  local stack_json stack_vpc subnet_json count sid subnet_vpc
  local -a state_subnets
  stack_json=$(run_get '{}' aws cloudformation describe-stacks --stack-name "$vpc_stack" --output json) || return 1
  stack_vpc=$(stack_output "$stack_json" VpcId)
  [ "$stack_vpc" = "$state_vpc" ] || {
    echo "FAIL: exact-ID safety: $vpc_stack now outputs '$stack_vpc', state records '$state_vpc'" >&2
    return 1
  }
  mapfile -t state_subnets < <(jq -r '.subnets[].subnet_id' "$state_file")
  subnet_json=$(run_get '{}' aws ec2 describe-subnets --subnet-ids "${state_subnets[@]}" --output json) || return 1
  count=$(jq '.Subnets | length' <<<"$subnet_json")
  [ "$count" -eq "${#state_subnets[@]}" ] || {
    echo "FAIL: exact-ID safety: not every state-listed subnet still exists" >&2; return 1;
  }
  for sid in "${state_subnets[@]}"; do
    subnet_vpc=$(jq -r --arg sid "$sid" '.Subnets[] | select(.SubnetId == $sid) | .VpcId' <<<"$subnet_json")
    [ "$subnet_vpc" = "$state_vpc" ] || {
      echo "FAIL: exact-ID safety: state subnet $sid reports VPC '$subnet_vpc', not '$state_vpc'" >&2
      return 1
    }
  done
}

write_state() { # write_state <json>
  local tmp=$state_file.tmp
  printf '%s\n' "$1" >"$tmp"
  mv -f -- "$tmp" "$state_file"
}

do_cut() {
  local create_json sid original_assoc original_nacl current_json current_nacl current_assoc replace_json new_assoc
  local state
  if ! $yes; then
    discover
    print_plan
    dry aws ec2 create-network-acl --vpc-id "$vpc_id" --output json
    dry aws ec2 create-tags --resources "<created-network-acl-id>" --tags "Key=Name,Value=$infra_id-outage-sim"
    for direction in ingress egress; do
      for cidr in "$vpc_cidr" "$onprem_cidr"; do
        dry aws ec2 create-network-acl-entry --network-acl-id "<created-network-acl-id>" \
          --rule-number "<100-or-110>" --protocol -1 --rule-action allow --cidr-block "$cidr" "--$direction"
      done
    done
    echo "DRY RUN: replace each exact association discovered from $vpc_stack and write $state_file"
    return 0
  fi

  mkdir -p -- "$state_dir"
  if [ -e "$state_file" ] || [ -e "$created_file" ]; then
    load_state || return 1
    verify_state_scope || return 1
    [ "$(jq -r '.onprem_cidr' "$state_file")" = "$onprem_cidr" ] || {
      echo "FAIL: state was cut with another --onprem-cidr; use the recorded value" >&2; return 1;
    }
    state=$(cat "$state_file")
    echo "resuming recorded partial cut with $outage_nacl_id"
  else
    discover || return 1
    create_json=$(run_get '{}' aws ec2 create-network-acl --vpc-id "$vpc_id" --output json) || return 1
    outage_nacl_id=$(jq -r '.NetworkAcl.NetworkAclId' <<<"$create_json")
    [[ $outage_nacl_id =~ ^acl-[A-Za-z0-9]+$ ]] || {
      echo "FAIL: create-network-acl returned no valid ID" >&2; return 1;
    }
    printf 'network-acl\t%s\n' "$outage_nacl_id" >"$created_file"
    state=$(jq --arg infra "$infra_id" --arg region "$region" --arg onprem "$onprem_cidr" \
      --arg acl "$outage_nacl_id" \
      '. + {infra_id:$infra,region:$region,onprem_cidr:$onprem,outage_network_acl_id:$acl,restored:false}' \
      <<<"$discovery_json")
    write_state "$state"
    state_vpc=$vpc_id
    run aws ec2 create-tags --resources "$outage_nacl_id" --tags "Key=Name,Value=$infra_id-outage-sim"
    run aws ec2 create-network-acl-entry --network-acl-id "$outage_nacl_id" --rule-number 100 \
      --protocol -1 --rule-action allow --cidr-block "$vpc_cidr" --ingress
    run aws ec2 create-network-acl-entry --network-acl-id "$outage_nacl_id" --rule-number 110 \
      --protocol -1 --rule-action allow --cidr-block "$onprem_cidr" --ingress
    run aws ec2 create-network-acl-entry --network-acl-id "$outage_nacl_id" --rule-number 100 \
      --protocol -1 --rule-action allow --cidr-block "$vpc_cidr" --egress
    run aws ec2 create-network-acl-entry --network-acl-id "$outage_nacl_id" --rule-number 110 \
      --protocol -1 --rule-action allow --cidr-block "$onprem_cidr" --egress
  fi

  # Before replacing an association, its exact current ID must be either the saved original or
  # the replacement ID returned to this script during an earlier partial cut.
  while IFS=$'\t' read -r sid original_assoc original_nacl recorded_outage_assoc; do
    current_json=$(run_get '{}' aws ec2 describe-network-acls \
      --filters "Name=association.subnet-id,Values=$sid" --output json) || return 1
    current_nacl=$(jq -r '.NetworkAcls[0].NetworkAclId' <<<"$current_json")
    current_assoc=$(jq -r --arg sid "$sid" '.NetworkAcls[0].Associations[] | select(.SubnetId == $sid) | .NetworkAclAssociationId' <<<"$current_json")
    [ "$(jq -r '.NetworkAcls[0].VpcId' <<<"$current_json")" = "$state_vpc" ] || {
      echo "FAIL: exact-ID safety: current NACL for $sid is outside $state_vpc" >&2; return 1;
    }
    if [ "$current_nacl" = "$outage_nacl_id" ] && [ "$current_assoc" = "$recorded_outage_assoc" ]; then
      echo "already cut: $sid ($current_assoc)"
      continue
    fi
    [ "$current_assoc" = "$original_assoc" ] && [ "$current_nacl" = "$original_nacl" ] || {
      echo "FAIL: exact-ID safety: $sid now has unrecorded association/NACL '$current_assoc'/'$current_nacl'; refusing to modify it" >&2
      return 1
    }
    replace_json=$(run_get '{}' aws ec2 replace-network-acl-association \
      --association-id "$original_assoc" --network-acl-id "$outage_nacl_id" --output json) || return 1
    new_assoc=$(jq -r '.NewAssociationId' <<<"$replace_json")
    [[ $new_assoc =~ ^aclassoc-[A-Za-z0-9]+$ ]] || {
      echo "FAIL: replace-network-acl-association returned no valid ID for $sid" >&2; return 1;
    }
    state=$(jq --arg sid "$sid" --arg aid "$new_assoc" \
      '(.subnets[] | select(.subnet_id == $sid) | .outage_association_id) = $aid' <<<"$state")
    write_state "$state"
    echo "cut: $sid $original_assoc -> $new_assoc ($outage_nacl_id)"
  done < <(jq -r '.subnets[] | [.subnet_id,.original_association_id,.original_network_acl_id,(.outage_association_id // "")] | @tsv' <<<"$state")
}

do_restore() {
  local state sid original_assoc original_nacl outage_assoc current_json
  local current_nacl current_assoc replace_json new_assoc
  if ! $yes; then
    echo "Restore would read $state_file and $created_file, verify $vpc_stack still outputs the recorded VPC,"
    echo "replace only recorded outage association IDs with their exact original NACL IDs, verify, then:"
    dry aws ec2 delete-network-acl --network-acl-id "<the-single-network-acl-id-in-created.txt>"
    return 0
  fi

  load_state || return 1
  verify_state_scope || return 1
  state=$(cat "$state_file")

  while IFS=$'\t' read -r sid original_assoc original_nacl outage_assoc; do
    current_json=$(run_get '{}' aws ec2 describe-network-acls \
      --filters "Name=association.subnet-id,Values=$sid" --output json) || return 1
    current_nacl=$(jq -r '.NetworkAcls[0].NetworkAclId' <<<"$current_json")
    current_assoc=$(jq -r --arg sid "$sid" '.NetworkAcls[0].Associations[] | select(.SubnetId == $sid) | .NetworkAclAssociationId' <<<"$current_json")
    [ "$(jq -r '.NetworkAcls[0].VpcId' <<<"$current_json")" = "$state_vpc" ] || {
      echo "FAIL: exact-ID safety: current NACL for $sid is outside $state_vpc" >&2; return 1;
    }
    if [ "$current_nacl" = "$original_nacl" ]; then
      echo "already restored: $sid ($current_assoc -> $original_nacl)"
      continue
    fi
    [ -n "$outage_assoc" ] && [ "$current_nacl" = "$outage_nacl_id" ] && [ "$current_assoc" = "$outage_assoc" ] || {
      echo "FAIL: exact-ID safety: $sid has unrecorded association '$current_assoc' / NACL '$current_nacl'" >&2
      return 1
    }
    replace_json=$(run_get '{}' aws ec2 replace-network-acl-association \
      --association-id "$outage_assoc" --network-acl-id "$original_nacl" --output json) || return 1
    new_assoc=$(jq -r '.NewAssociationId' <<<"$replace_json")
    echo "restored: $sid $outage_assoc -> $new_assoc ($original_nacl)"
  done < <(jq -r '.subnets[] | [.subnet_id,.original_association_id,.original_network_acl_id,(.outage_association_id // "")] | @tsv' <<<"$state")

  # Verify every subnet is back on its exact original NACL before deleting our one recorded ACL.
  while IFS=$'\t' read -r sid original_nacl; do
    current_json=$(run_get '{}' aws ec2 describe-network-acls \
      --filters "Name=association.subnet-id,Values=$sid" --output json) || return 1
    current_nacl=$(jq -r '.NetworkAcls[0].NetworkAclId' <<<"$current_json")
    [ "$current_nacl" = "$original_nacl" ] || {
      echo "FAIL: restore verification: $sid uses $current_nacl, expected $original_nacl" >&2; return 1;
    }
  done < <(jq -r '.subnets[] | [.subnet_id,.original_network_acl_id] | @tsv' <<<"$state")

  if [ "$(jq -r '.restored // false' <<<"$state")" = true ]; then
    echo "already deleted recorded outage NACL: $outage_nacl_id"
  else
    run aws ec2 delete-network-acl --network-acl-id "$created_nacl_id"
    state=$(jq '.restored = true' <<<"$state")
    write_state "$state"
    echo "deleted recorded outage NACL only: $created_nacl_id"
  fi
}

report_command() { # report_command <heading> <command...>; records failures and continues.
  local heading=$1 output rc=0
  shift
  {
    printf '\n## %s\n\n```console\n' "$heading"
    printf '$'; printf ' %q' "$@"; printf '\n'
  } >>"$report"
  output=$("$@" 2>&1) || rc=$?
  printf '%s\n' "$output" | redact_stream >>"$report"
  printf 'exit: %s\n```\n' "$rc" >>"$report"
  echo "$heading: exit $rc"
  return 0
}

command_value() { # command_value <command...>: redacted captured output
  local output rc=0
  output=$("$@" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || { printf '%s\n' "$output" | redact_stream >&2; return "$rc"; }
  printf '%s' "$output" | redact_stream
}

do_observe() {
  local timestamp kubeconfig lb_json lb0 lb1 api_url api_host cluster_domain console_host pod_image
  local worker cached_pod pull_pod wait_output wait_rc=0
  if ! $yes; then
    echo "Observe would use KUBECONFIG=<install-test mirror_base>/<cluster>/auth/kubeconfig and write:"
    echo "  $state_dir/observe-<timestamp>.md"
    echo "Checklist: clusteroperators; nodes; /readyz through both LB EIPs; console route; cached release"
    echo "pod create/delete; quay.io pull expected to fail; node api-int DNS; node chrony sources."
    echo "No reboot is automatic; the report includes the exact optional worker reboot command."
    return 0
  fi

  for tool in oc curl jq; do command -v "$tool" >/dev/null || { echo "$tool is required" >&2; return 2; }; done
  kubeconfig=${KUBECONFIG:-}
  [ -f "$kubeconfig" ] && [[ $kubeconfig == */auth/kubeconfig ]] || {
    echo "FAIL: export KUBECONFIG=<install-test mirror_base>/<cluster>/auth/kubeconfig" >&2; return 2;
  }
  mkdir -p -- "$state_dir"
  timestamp=$(date -u +%Y%m%dT%H%M%SZ)
  report=$state_dir/observe-$timestamp.md
  printf "# T14 outage observation — %s\n\n- Infra ID: \`%s\`\n- Region: \`%s\`\n- UTC: \`%s\`\n" \
    "$infra_id" "$infra_id" "$region" "$timestamp" >"$report"

  lb_json=$(run_get '{}' aws cloudformation describe-stacks --stack-name "$lb_stack" --output json) || return 1
  lb0=$(stack_output "$lb_json" Lb0PublicIp)
  lb1=$(stack_output "$lb_json" Lb1PublicIp)
  [ -n "$lb0" ] && [ -n "$lb1" ] || { echo "FAIL: $lb_stack has no two public LB IP outputs" >&2; return 1; }
  api_url=$(command_value oc config view --minify -o 'jsonpath={.clusters[0].cluster.server}') || return 1
  api_host=${api_url#https://}; api_host=${api_host%%:*}
  cluster_domain=${api_host#api.}
  console_host=$(command_value oc -n openshift-console get route console -o 'jsonpath={.spec.host}') || return 1
  pod_image=$(command_value oc adm release info --image-for=pod) || return 1
  worker=$(command_value oc get nodes -l node-role.kubernetes.io/worker \
    -o 'jsonpath={.items[0].metadata.name}') || return 1
  [ -n "$worker" ] || { echo "FAIL: no worker node found" >&2; return 1; }

  report_command "Cluster operators" oc get co
  report_command "Nodes" oc get nodes -o wide
  report_command "API readyz through LB 0 EIP" curl --fail --silent --show-error --max-time 20 \
    --resolve "$api_host:6443:$lb0" "$api_url/readyz"
  report_command "API readyz through LB 1 EIP" curl --fail --silent --show-error --max-time 20 \
    --resolve "$api_host:6443:$lb1" "$api_url/readyz"
  report_command "Console route through ingress" curl --insecure --head --silent --show-error --max-time 20 \
    "https://$console_host/"

  cached_pod=outage-cached-${timestamp,,}
  cached_pod=${cached_pod//:/-}
  report_command "Create pod from release pod image already on nodes" oc run "$cached_pod" \
    --image="$pod_image" --image-pull-policy=IfNotPresent --restart=Never
  report_command "Wait for cached-image pod" oc wait --for=condition=Ready "pod/$cached_pod" --timeout=90s
  report_command "Delete cached-image pod" oc delete pod "$cached_pod" --ignore-not-found=true --wait=true

  pull_pod=outage-quay-${timestamp,,}
  pull_pod=${pull_pod//:/-}
  report_command "Create pod requiring a quay.io pull (failure expected during outage)" oc run "$pull_pod" \
    --image=quay.io/libpod/alpine:latest --image-pull-policy=Always --restart=Never --command -- sleep 300
  wait_output=$(oc wait --for=condition=Ready "pod/$pull_pod" --timeout=60s 2>&1) || wait_rc=$?
  {
    printf '\n## Wait for quay.io-pull pod (nonzero expected during outage)\n\n```console\n'
    printf '%s\n' "$wait_output" | redact_stream
    printf 'exit: %s (expected nonzero while cut)\n```\n' "$wait_rc"
  } >>"$report"
  report_command "quay.io-pull pod status" oc get pod "$pull_pod" -o wide
  report_command "quay.io-pull pod events" oc describe pod "$pull_pod"
  report_command "Delete quay.io-pull pod" oc delete pod "$pull_pod" --ignore-not-found=true --wait=true

  report_command "Resolve api-int from worker host" oc debug "node/$worker" --quiet -- \
    chroot /host getent ahostsv4 "api-int.$cluster_domain"
  report_command "Chrony sources on worker (169.254.169.123 should remain reachable)" oc debug \
    "node/$worker" --quiet -- chroot /host chronyc sources -v
  {
    printf '\n## Optional manual worker reboot (not run)\n\n```console\n'
    printf 'oc debug node/%s -- chroot /host systemctl reboot\n```\n' "$worker"
  } >>"$report"
  echo "observation report: $report"
}

require_live_tools
case $mode in
  plan) discover; print_plan ;;
  cut) do_cut ;;
  observe) do_observe ;;
  restore) do_restore ;;
esac
