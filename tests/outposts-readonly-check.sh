#!/usr/bin/env bash
# Read-only inventory for an AWS Outposts rack. The output is intended to be safe to share:
# every AWS operation is get-/describe-/list-, account IDs are masked, names/tags are omitted,
# and customer-network addresses are reduced to prefix lengths.
#
#   outposts-readonly-check.sh --region <parent-region> --outpost <ARN-or-ID> [--vpc <vpc-id>]
#     [--instance-types m6i.large,m5.xlarge,m5.2xlarge] [--out <file>] [--only <id,...>]
#   outposts-readonly-check.sh --help
#
# AWS CLI v2 operation references (also repeated beside the checks that use them):
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/sts/get-caller-identity.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/outposts/get-outpost.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/outposts/get-outpost-instance-types.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-volumes.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-subnets.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-local-gateways.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-local-gateway-route-tables.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-local-gateway-route-table-vpc-associations.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-coip-pools.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-local-gateway-virtual-interface-groups.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-local-gateway-virtual-interfaces.html
# https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-placement-groups.html
# Functions are invoked by the check_${id} dispatcher near the end of the file.
# shellcheck disable=SC2329
set -uo pipefail

usage() { sed -n '2,10p' "$0"; }

region=""
outpost=""
vpc=""
instance_types="m6i.large,m5.xlarge,m5.2xlarge"
out_file=""
only=""

need_value() {
  [ $# -ge 2 ] && [ -n "$2" ] || { echo "$1 requires a value (see --help)" >&2; exit 2; }
}

while [ $# -gt 0 ]; do
  case $1 in
    --region) need_value "$@"; region=$2; shift 2 ;;
    --outpost) need_value "$@"; outpost=$2; shift 2 ;;
    --vpc) need_value "$@"; vpc=$2; shift 2 ;;
    --instance-types) need_value "$@"; instance_types=$2; shift 2 ;;
    --out) need_value "$@"; out_file=$2; shift 2 ;;
    --only) need_value "$@"; only=${2,,}; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option $1 (see --help)" >&2; exit 2 ;;
  esac
done

[ -n "$region" ] || { echo "--region is required (see --help)" >&2; exit 2; }
[ -n "$outpost" ] || { echo "--outpost is required (see --help)" >&2; exit 2; }
[[ $region =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || { echo "invalid --region '$region'" >&2; exit 2; }
[[ $outpost =~ ^op-[A-Za-z0-9-]+$ || $outpost =~ ^arn:[^:]+:outposts:[^:]+:[0-9]{12}:outpost/op-[A-Za-z0-9-]+$ ]] || {
  echo "--outpost must be an Outpost ID or ARN" >&2; exit 2;
}
[ -z "$vpc" ] || [[ $vpc =~ ^vpc-[A-Za-z0-9]+$ ]] || { echo "invalid --vpc '$vpc'" >&2; exit 2; }
[[ $instance_types =~ ^[A-Za-z0-9.]+(,[A-Za-z0-9.]+)*$ ]] || {
  echo "--instance-types must be a comma-separated list" >&2; exit 2;
}

command -v aws >/dev/null || { echo "aws CLI not found on PATH" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq not found on PATH" >&2; exit 2; }

tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT

out=/dev/null
if [ -n "$out_file" ]; then
  : >"$out_file" || { echo "cannot write --out $out_file" >&2; exit 2; }
  out=$out_file
fi
mask() { sed -E 's/[0-9]{12}/<acct>/g'; }
say() { printf '%s\n' "$*" | mask | tee -a "$out"; }
first_err() { grep -m1 . "$tmp/err" 2>/dev/null | mask; }

declare -A statuses meanings
failures=0
record() {
  local id=$1 status=$2 meaning=$3
  statuses[$id]=$status
  meanings[$id]=$meaning
  [ "$status" != FAIL ] || failures=$((failures + 1))
}

all_ids="r1 r2 r3 r4 r5 r6 r7 r8 r9 r10 r11 r12"
run_ids=$all_ids
if [ -n "$only" ]; then
  run_ids=""
  for id in ${only//,/ }; do
    case " $all_ids " in
      *" $id "*) run_ids+=" $id" ;;
      *) echo "--only: unknown check id '$id' (one of: $all_ids)" >&2; exit 2 ;;
    esac
  done
fi

export AWS_REGION=$region AWS_DEFAULT_REGION=$region AWS_PAGER=""
say "== outposts-readonly-check region=$region outpost=$outpost $(date +%Y%m%d-%H%M%S)"
say "INFO Output omits names/tags and masks every 12-digit account ID as <acct>."

# Cache prerequisite reads so a full run calls each inventory operation only once. A subset run
# still resolves an Outpost ID to its ARN when an EC2 filter requires the ARN.
fetch_outpost() {
  [ -s "$tmp/outpost.json" ] && return 0
  # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/outposts/get-outpost.html
  aws outposts get-outpost --outpost-id "$outpost" --output json >"$tmp/outpost.json" 2>"$tmp/err"
}
outpost_arn() {
  fetch_outpost || return 1
  jq -er '.Outpost.OutpostArn' "$tmp/outpost.json" 2>/dev/null
}
fetch_lgws() {
  local arn
  [ -s "$tmp/lgws.json" ] && return 0
  arn=$(outpost_arn) || return 1
  # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-local-gateways.html
  aws ec2 describe-local-gateways --filters "Name=outpost-arn,Values=$arn" --output json >"$tmp/lgws.json" 2>"$tmp/err"
}
fetch_route_tables() {
  local arn
  [ -s "$tmp/route-tables.json" ] && return 0
  arn=$(outpost_arn) || return 1
  # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-local-gateway-route-tables.html
  aws ec2 describe-local-gateway-route-tables --filters "Name=outpost-arn,Values=$arn" --output json >"$tmp/route-tables.json" 2>"$tmp/err"
}

check_r1() {
  local j arn partition expected
  # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/sts/get-caller-identity.html
  if ! j=$(aws sts get-caller-identity --output json 2>"$tmp/err"); then
    record R1 FAIL "sts get-caller-identity failed: $(first_err)"; return
  fi
  arn=$(jq -r '.Arn // empty' <<<"$j")
  partition=$(cut -d: -f2 <<<"$arn")
  case $region in
    us-gov-*) expected=aws-us-gov ;;
    cn-*) expected=aws-cn ;;
    us-iso-*) expected=aws-iso ;;
    us-isob-*) expected=aws-iso-b ;;
    us-isof-*) expected=aws-iso-f ;;
    *) expected=aws ;;
  esac
  say "INFO R1 caller partition: arn:${partition}: (account and principal withheld)"
  if [ "$partition" = "$expected" ]; then
    record R1 PASS "credentials are in the $expected partition expected for $region"
  else
    record R1 FAIL "credentials are in '${partition:-unknown}', expected $expected for $region"
  fi
}

check_r2() {
  local state az azid site hardware oid
  if ! fetch_outpost; then
    record R2 FAIL "outposts get-outpost failed: $(first_err)"; return
  fi
  state=$(jq -r '.Outpost.LifeCycleStatus // "unknown"' "$tmp/outpost.json")
  az=$(jq -r '.Outpost.AvailabilityZone // "unknown"' "$tmp/outpost.json")
  azid=$(jq -r '.Outpost.AvailabilityZoneId // "unknown"' "$tmp/outpost.json")
  site=$(jq -r '.Outpost.SiteId // "unknown"' "$tmp/outpost.json")
  hardware=$(jq -r '.Outpost.SupportedHardwareType // "not-exposed"' "$tmp/outpost.json")
  oid=$(jq -r '.Outpost.OutpostId // "unknown"' "$tmp/outpost.json")
  say "INFO R2 outpost=$oid lifecycle=$state az=$az az-id=$azid site=$site hardware=$hardware"
  say "INFO R2 get-outpost exposes no generation field; RACK confirms the form factor, not first vs second generation."
  if [ "$state" = ACTIVE ] && [ "$hardware" = RACK ]; then
    record R2 PASS "Outpost is an ACTIVE rack; generation is not exposed by this API"
  elif [ "$hardware" = SERVER ]; then
    record R2 WARN "Outpost reports SERVER hardware, not the rack required by this design"
  else
    record R2 WARN "Outpost lifecycle=$state hardware=$hardware; verify it is an active rack"
  fi
}

check_r3() {
  local j requested present missing count=0 type
  # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/outposts/get-outpost-instance-types.html
  if ! j=$(aws outposts get-outpost-instance-types --outpost-id "$outpost" --output json 2>"$tmp/err"); then
    record R3 FAIL "outposts get-outpost-instance-types failed: $(first_err)"; return
  fi
  requested=${instance_types//,/ }
  present=""
  missing=""
  for type in $requested; do
    if jq -e --arg t "$type" '.InstanceTypes // [] | map(.InstanceType) | index($t)' <<<"$j" >/dev/null; then
      present+="$type "
      count=$((count + 1))
    else
      missing+="$type "
    fi
  done
  say "INFO R3 requested instance types present: ${present:-none}; absent: ${missing:-none}"
  if [ -z "$missing" ]; then
    record R3 PASS "all $count requested instance types are present on the rack"
  else
    record R3 WARN "some requested instance types are absent: $missing"
  fi
}

check_r4() {
  local arn az j total types gp2 gp3
  arn=$(outpost_arn) || { record R4 FAIL "cannot resolve Outpost ARN: $(first_err)"; return; }
  az=$(jq -r '.Outpost.AvailabilityZone // empty' "$tmp/outpost.json")
  # There is no EC2/Outposts capability API for EBS types, and describe-volumes does not support
  # an outpost-arn request filter. Limit the response to gp2/gp3 in the parent AZ, then select the
  # documented Volumes[].OutpostArn field locally with jq.
  # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-volumes.html
  if ! j=$(aws ec2 describe-volumes --filters "Name=availability-zone,Values=$az" \
    "Name=volume-type,Values=gp2,gp3" --output json 2>"$tmp/err"); then
    record R4 FAIL "ec2 describe-volumes failed: $(first_err)"; return
  fi
  total=$(jq --arg a "$arn" '[.Volumes[]? | select(.OutpostArn == $a)] | length' <<<"$j")
  types=$(jq -r --arg a "$arn" '[.Volumes[]? | select(.OutpostArn == $a) | .VolumeType] | unique | if length == 0 then "none" else join(",") end' <<<"$j")
  gp2=$(jq --arg a "$arn" '[.Volumes[]? | select(.OutpostArn == $a and .VolumeType == "gp2")] | length' <<<"$j")
  gp3=$(jq --arg a "$arn" '[.Volumes[]? | select(.OutpostArn == $a and .VolumeType == "gp3")] | length' <<<"$j")
  say "INFO R4 existing Outpost volumes=$total types=$types (gp2=$gp2 gp3=$gp3; volume IDs omitted)"
  if [ "$gp3" -gt 0 ]; then
    record R4 PASS "gp3 is observed on an existing rack volume; this is not a capacity guarantee"
  elif [ "$gp2" -gt 0 ]; then
    record R4 WARN "gp2 is observed but gp3 is not; no API reports unallocated EBS type capability"
  else
    record R4 INFO "no gp2/gp3 evidence exists; no API reports unallocated EBS type capability"
  fi
}

check_r5() {
  local arn j filters count
  arn=$(outpost_arn) || { record R5 FAIL "cannot resolve Outpost ARN: $(first_err)"; return; }
  filters=(--filters "Name=outpost-arn,Values=$arn")
  [ -z "$vpc" ] || filters+=("Name=vpc-id,Values=$vpc")
  # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-subnets.html
  if ! j=$(aws ec2 describe-subnets "${filters[@]}" --output json 2>"$tmp/err"); then
    record R5 FAIL "ec2 describe-subnets failed: $(first_err)"; return
  fi
  count=$(jq '[.Subnets[]?] | length' <<<"$j")
  say "INFO R5 Outpost subnets${vpc:+ in $vpc}: $count"
  while IFS= read -r line; do say "INFO R5 $line"; done < <(
    jq -r '.Subnets[]? | "subnet=\(.SubnetId) cidr=\(.CidrBlock) az=\(.AvailabilityZone) az-id=\(.AvailabilityZoneId // "unknown") map-public-ip=\(.MapPublicIpOnLaunch)"' <<<"$j")
  if [ "$count" -gt 0 ]; then
    record R5 PASS "$count Outpost subnet(s) found${vpc:+ in $vpc}"
  else
    record R5 WARN "no Outpost subnets found${vpc:+ in $vpc}"
  fi
}

check_r6() {
  local count available
  if ! fetch_lgws; then
    record R6 FAIL "ec2 describe-local-gateways failed (or Outpost ARN unavailable): $(first_err)"; return
  fi
  count=$(jq '[.LocalGateways[]?] | length' "$tmp/lgws.json")
  available=$(jq '[.LocalGateways[]? | select(.State == "available")] | length' "$tmp/lgws.json")
  say "INFO R6 local gateways: $(jq -r '[.LocalGateways[]? | "\(.LocalGatewayId)=\(.State)"] | if length == 0 then "none" else join(",") end' "$tmp/lgws.json")"
  if [ "$count" -gt 0 ] && [ "$available" -eq "$count" ]; then
    record R6 PASS "$count local gateway(s) found and available"
  elif [ "$count" -gt 0 ]; then
    record R6 WARN "$count local gateway(s) found but only $available are available"
  else
    record R6 WARN "no local gateway was returned for the Outpost"
  fi
}

check_r7() {
  local count dvr coip other modes
  if ! fetch_route_tables; then
    record R7 FAIL "ec2 describe-local-gateway-route-tables failed (or Outpost ARN unavailable): $(first_err)"; return
  fi
  count=$(jq '[.LocalGatewayRouteTables[]?] | length' "$tmp/route-tables.json")
  dvr=$(jq '[.LocalGatewayRouteTables[]? | select(.Mode == "direct-vpc-routing")] | length' "$tmp/route-tables.json")
  coip=$(jq '[.LocalGatewayRouteTables[]? | select(.Mode == "coip")] | length' "$tmp/route-tables.json")
  other=$((count - dvr - coip))
  modes=$(jq -r '[.LocalGatewayRouteTables[]? | "\(.LocalGatewayRouteTableId)=\(.Mode // "not-exposed")/\(.State)"] | if length == 0 then "none" else join(",") end' "$tmp/route-tables.json")
  say "INFO R7 local gateway route tables: $modes"
  if [ "$count" -gt 0 ] && [ "$dvr" -eq "$count" ]; then
    record R7 PASS "all $count local gateway route table(s) use direct-vpc-routing"
  elif [ "$coip" -gt 0 ]; then
    record R7 WARN "$coip of $count local gateway route table(s) use CoIP; this design requires DVR"
  elif [ "$count" -eq 0 ]; then
    record R7 WARN "no local gateway route table was returned for the Outpost"
  else
    record R7 WARN "$other of $count route table(s) do not expose a recognized DVR/CoIP mode"
  fi
}

check_r8() {
  local table j id all='[]' count requested=0
  if ! fetch_route_tables; then
    record R8 FAIL "cannot list Outpost local gateway route tables: $(first_err)"; return
  fi
  while IFS= read -r table; do
    [ -n "$table" ] || continue
    # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-local-gateway-route-table-vpc-associations.html
    if ! j=$(aws ec2 describe-local-gateway-route-table-vpc-associations \
      --filters "Name=local-gateway-route-table-id,Values=$table" --output json 2>"$tmp/err"); then
      record R8 FAIL "ec2 describe-local-gateway-route-table-vpc-associations failed for $table: $(first_err)"; return
    fi
    all=$(jq -c --argjson old "$all" '$old + (.LocalGatewayRouteTableVpcAssociations // [])' <<<"$j")
  done < <(jq -r '.LocalGatewayRouteTables[]?.LocalGatewayRouteTableId' "$tmp/route-tables.json")
  count=$(jq 'length' <<<"$all")
  say "INFO R8 VPC associations: $(jq -r 'if length == 0 then "none" else map("\(.VpcId)=\(.State)") | unique | join(",") end' <<<"$all")"
  if [ -n "$vpc" ]; then
    requested=$(jq --arg v "$vpc" '[.[] | select(.VpcId == $v and .State == "associated")] | length' <<<"$all")
  fi
  if [ -n "$vpc" ] && [ "$requested" -eq 0 ]; then
    record R8 WARN "$vpc has no associated local gateway route table"
  elif [ "$count" -gt 0 ]; then
    record R8 PASS "$count local gateway route-table/VPC association(s) found"
  else
    record R8 WARN "no local gateway route-table/VPC associations found"
  fi
}

check_r9() {
  local table j total=0 n
  if ! fetch_route_tables; then
    record R9 FAIL "cannot list Outpost local gateway route tables: $(first_err)"; return
  fi
  while IFS= read -r table; do
    [ -n "$table" ] || continue
    # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-coip-pools.html
    if ! j=$(aws ec2 describe-coip-pools \
      --filters "Name=coip-pool.local-gateway-route-table-id,Values=$table" --output json 2>"$tmp/err"); then
      record R9 FAIL "ec2 describe-coip-pools failed for $table: $(first_err)"; return
    fi
    n=$(jq '[.CoipPools[]?] | length' <<<"$j")
    total=$((total + n))
  done < <(jq -r '.LocalGatewayRouteTables[]?.LocalGatewayRouteTableId' "$tmp/route-tables.json")
  say "INFO R9 customer-owned IP pools attached to these route tables: $total (pool CIDRs omitted)"
  if [ "$total" -eq 0 ]; then
    record R9 PASS "no CoIP pools found, as expected for the DVR-only design"
  else
    record R9 INFO "$total CoIP pool(s) exist; confirm they are unrelated to this DVR-only cluster"
  fi
}

check_r10() {
  local lgw groups vifs group_count=0 vif_count=0 bad_state=0 group_states vif_states prefix_summary
  if ! fetch_lgws; then
    record R10 FAIL "cannot list Outpost local gateways: $(first_err)"; return
  fi
  while IFS= read -r lgw; do
    [ -n "$lgw" ] || continue
    # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-local-gateway-virtual-interface-groups.html
    if ! groups=$(aws ec2 describe-local-gateway-virtual-interface-groups \
      --filters "Name=local-gateway-id,Values=$lgw" --output json 2>"$tmp/err"); then
      record R10 FAIL "describe-local-gateway-virtual-interface-groups failed for $lgw: $(first_err)"; return
    fi
    # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-local-gateway-virtual-interfaces.html
    if ! vifs=$(aws ec2 describe-local-gateway-virtual-interfaces \
      --filters "Name=local-gateway-id,Values=$lgw" --output json 2>"$tmp/err"); then
      record R10 FAIL "describe-local-gateway-virtual-interfaces failed for $lgw: $(first_err)"; return
    fi
    group_count=$((group_count + $(jq '[.LocalGatewayVirtualInterfaceGroups[]?] | length' <<<"$groups")))
    vif_count=$((vif_count + $(jq '[.LocalGatewayVirtualInterfaces[]?] | length' <<<"$vifs")))
    bad_state=$((bad_state + $(jq '[.LocalGatewayVirtualInterfaceGroups[]? | select((.ConfigurationState // "not-exposed") != "available")] | length' <<<"$groups")))
    bad_state=$((bad_state + $(jq '[.LocalGatewayVirtualInterfaces[]? | select((.ConfigurationState // "not-exposed") != "available")] | length' <<<"$vifs")))
    group_states=$(jq -r '[.LocalGatewayVirtualInterfaceGroups[]? | (.ConfigurationState // "not-exposed")] | group_by(.) | map("\(.[0])=\(length)") | if length == 0 then "none" else join(",") end' <<<"$groups")
    vif_states=$(jq -r '[.LocalGatewayVirtualInterfaces[]? | (.ConfigurationState // "not-exposed")] | group_by(.) | map("\(.[0])=\(length)") | if length == 0 then "none" else join(",") end' <<<"$vifs")
    prefix_summary=$(jq -r '[.LocalGatewayVirtualInterfaces[]? | (.LocalAddress // ""), (.PeerAddress // "") | if contains("/") then "/" + (split("/")[1]) else "not-exposed" end] | group_by(.) | map("\(.[0])=\(length)") | if length == 0 then "none" else join(",") end' <<<"$vifs")
    say "INFO R10 $lgw groups=$(jq '[.LocalGatewayVirtualInterfaceGroups[]?] | length' <<<"$groups") group-states=$group_states vifs=$(jq '[.LocalGatewayVirtualInterfaces[]?] | length' <<<"$vifs") vif-states=$vif_states address-prefix-lengths=$prefix_summary"
  done < <(jq -r '.LocalGateways[]?.LocalGatewayId' "$tmp/lgws.json")
  say "INFO R10 VIF APIs expose configuration state, not live BGP session/peer state; no customer IP address is printed."
  if [ "$group_count" -eq 0 ] || [ "$vif_count" -eq 0 ]; then
    record R10 WARN "found $group_count VIF group(s) and $vif_count VIF(s); expected both"
  elif [ "$bad_state" -eq 0 ]; then
    record R10 PASS "$group_count VIF group(s) and $vif_count VIF(s) report available"
  else
    record R10 WARN "$bad_state VIF/group state(s) are not available or are not exposed"
  fi
}

check_r11() {
  local state
  # get-outpost reference: https://awscli.amazonaws.com/v2/documentation/api/latest/reference/outposts/get-outpost.html
  if ! fetch_outpost; then
    record R11 FAIL "outposts get-outpost failed: $(first_err)"; return
  fi
  state=$(jq -r '.Outpost.LifeCycleStatus // "unknown"' "$tmp/outpost.json")
  say "INFO R11 get-outpost lifecycle=$state. The Outposts/EC2 read APIs expose no direct service-link health or connectivity field."
  record R11 INFO "lifecycle is $state, but this does not verify current service-link health"
}

check_r12() {
  local j count available
  # https://awscli.amazonaws.com/v2/documentation/api/latest/reference/ec2/describe-placement-groups.html
  if ! j=$(aws ec2 describe-placement-groups \
    --filters Name=strategy,Values=spread Name=spread-level,Values=host --output json 2>"$tmp/err"); then
    record R12 FAIL "ec2 describe-placement-groups failed: $(first_err)"; return
  fi
  count=$(jq '[.PlacementGroups[]?] | length' <<<"$j")
  available=$(jq '[.PlacementGroups[]? | select(.State == "available")] | length' <<<"$j")
  say "INFO R12 spread/host placement groups=$count available=$available (group names and IDs omitted)"
  if [ "$available" -gt 0 ]; then
    record R12 PASS "$available available host-level spread placement group(s) exist"
  else
    record R12 WARN "no available host-level spread placement group exists; this script does not create one"
  fi
}

for id in $run_ids; do
  "check_$id"
done

say "== summary"
say "ID   STATUS  MEANING"
for id in $run_ids; do
  upper=${id^^}
  say "$(printf '%-4s %-7s %s' "$upper" "${statuses[$upper]}" "${meanings[$upper]}")"
done
say "== failures: $failures"
exit "$((failures > 0))"
