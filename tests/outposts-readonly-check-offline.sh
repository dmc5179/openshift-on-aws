#!/usr/bin/env bash
# Hermetic test for outposts-readonly-check.sh. A stub aws records every call, rejects any
# operation other than describe-/list-/get- (with the explicit STS exception), and returns a DVR
# rack, a CoIP rack, a failed call, and account-bearing data. No AWS endpoint is contacted.
set -uo pipefail

unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION AWS_DEFAULT_REGION \
  AWS_PROFILE AWS_CA_BUNDLE STUB_LOG STUB_MODE STUB_FAIL STUB_ACCOUNT

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
stub_account=123456789012 # gitleaks:allow (stub account ID)

check() {
  if [ "$2" = "$3" ]; then
    echo "PASS $1"
  else
    echo "FAIL $1: expected '$2', got '$3'"
    fails=$((fails + 1))
  fi
}

run_check() { # run_check <output> <log> <mode> [script arguments...]
  local output=$1 log=$2 mode=$3
  shift 3
  : >"$log"
  env PATH="$work:$PATH" STUB_LOG="$log" STUB_MODE="$mode" STUB_ACCOUNT="$stub_account" \
    AWS_PAGER="" "$here/outposts-readonly-check.sh" --region us-west-2 \
    --outpost op-0123456789abcdef0 "$@" >"$output" 2>&1
}

cat >"$work/aws" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG"
service=${1:-}
operation=${2:-}
if ! { [[ $operation =~ ^(describe-|list-|get-) ]] || \
       { [ "$service" = sts ] && [ "$operation" = get-caller-identity ]; }; }; then
  echo "FAIL stub aws rejected non-read-only operation: $*" >&2
  exit 1
fi
if [ -n "${STUB_FAIL:-}" ] && [[ "$operation" == *"$STUB_FAIL"* ]]; then
  echo "An error occurred (AccessDenied): arn:aws:iam::$STUB_ACCOUNT:user/stub cannot call $operation" >&2
  exit 255
fi
case "$service $operation" in
  "sts get-caller-identity")
    jq -cn --arg a "$STUB_ACCOUNT" '{Account:$a,Arn:("arn:aws:iam::"+$a+":user/stub"),UserId:"stub"}' ;;
  "outposts get-outpost")
    jq -cn --arg a "$STUB_ACCOUNT" '{Outpost:{OutpostId:"op-0123456789abcdef0",OwnerId:$a,OutpostArn:("arn:aws:outposts:us-west-2:"+$a+":outpost/op-0123456789abcdef0"),SiteId:"os-0123456789abcdef0",LifeCycleStatus:"ACTIVE",AvailabilityZone:"us-west-2a",AvailabilityZoneId:"usw2-az1",SupportedHardwareType:"RACK"}}' ;;
  "outposts get-outpost-instance-types")
    printf '%s' '{"InstanceTypes":[{"InstanceType":"m6i.large"},{"InstanceType":"m5.xlarge"},{"InstanceType":"m5.2xlarge"}]}' ;;
  "ec2 describe-volumes")
    jq -cn --arg a "$STUB_ACCOUNT" '{Volumes:[{VolumeId:"vol-01",VolumeType:"gp3",OutpostArn:("arn:aws:outposts:us-west-2:"+$a+":outpost/op-0123456789abcdef0")},{VolumeId:"vol-02",VolumeType:"gp2",OutpostArn:("arn:aws:outposts:us-west-2:"+$a+":outpost/op-0123456789abcdef0")},{VolumeId:"vol-regional",VolumeType:"gp3"}]}' ;;
  "ec2 describe-subnets")
    printf '%s' '{"Subnets":[{"SubnetId":"subnet-01","VpcId":"vpc-01","CidrBlock":"10.0.0.0/24","AvailabilityZone":"us-west-2a","AvailabilityZoneId":"usw2-az1","MapPublicIpOnLaunch":false}]}' ;;
  "ec2 describe-local-gateways")
    printf '%s' '{"LocalGateways":[{"LocalGatewayId":"lgw-01","OutpostArn":"stub","State":"available"}]}' ;;
  "ec2 describe-local-gateway-route-table-vpc-associations")
    printf '%s' '{"LocalGatewayRouteTableVpcAssociations":[{"LocalGatewayRouteTableId":"lgw-rtb-01","VpcId":"vpc-01","State":"associated"}]}' ;;
  "ec2 describe-local-gateway-route-tables")
    printf '{"LocalGatewayRouteTables":[{"LocalGatewayRouteTableId":"lgw-rtb-01","LocalGatewayId":"lgw-01","State":"available","Mode":"%s"}]}' "$( [ "${STUB_MODE:-dvr}" = coip ] && echo coip || echo direct-vpc-routing )" ;;
  "ec2 describe-coip-pools")
    if [ "${STUB_MODE:-dvr}" = coip ]; then
      printf '%s' '{"CoipPools":[{"PoolId":"pool-01","PoolCidrs":["198.51.100.0/24"]}]}'
    else
      printf '%s' '{"CoipPools":[]}'
    fi ;;
  "ec2 describe-local-gateway-virtual-interface-groups")
    printf '%s' '{"LocalGatewayVirtualInterfaceGroups":[{"LocalGatewayVirtualInterfaceGroupId":"lgw-vif-grp-01","LocalGatewayId":"lgw-01","LocalGatewayVirtualInterfaceIds":["lgw-vif-01","lgw-vif-02"],"ConfigurationState":"available"}]}' ;;
  "ec2 describe-local-gateway-virtual-interfaces")
    printf '%s' '{"LocalGatewayVirtualInterfaces":[{"LocalGatewayVirtualInterfaceId":"lgw-vif-01","LocalGatewayId":"lgw-01","LocalAddress":"169.254.10.1/30","PeerAddress":"169.254.10.2/30","ConfigurationState":"available"},{"LocalGatewayVirtualInterfaceId":"lgw-vif-02","LocalGatewayId":"lgw-01","LocalAddress":"169.254.20.1/30","PeerAddress":"169.254.20.2/30","ConfigurationState":"available"}]}' ;;
  "ec2 describe-placement-groups")
    printf '%s' '{"PlacementGroups":[{"GroupId":"pg-01","GroupName":"private-name","State":"available","Strategy":"spread","SpreadLevel":"host"}]}' ;;
  *) echo "stub aws has no canned response for: $*" >&2; exit 42 ;;
esac
EOF
chmod +x "$work/aws"

# The stub itself must refuse a mutation even if the checked script were changed to make one.
: >"$work/reject.log"
env PATH="$work:$PATH" STUB_LOG="$work/reject.log" STUB_ACCOUNT="$stub_account" \
  aws ec2 run-instances >"$work/reject.out" 2>&1
check "stub rejects a non-read-only operation (exit 1)" 1 "$?"
check "stub rejection is labelled FAIL" y "$(grep -q '^FAIL stub aws rejected' "$work/reject.out" && echo y)"

# DVR rack: every check completes without a failing status.
run_check "$work/dvr.out" "$work/dvr.log" dvr --vpc vpc-01
check "DVR rack exits 0" 0 "$?"
check "DVR route table is PASS" y "$(grep -Eq '^R7 +PASS +all .*direct-vpc-routing' "$work/dvr.out" && echo y)"
check "DVR rack has no CoIP pools" y "$(grep -Eq '^R9 +PASS +no CoIP pools' "$work/dvr.out" && echo y)"
check "all twelve summary rows are present" 12 "$(grep -c '^R[0-9][0-9]* ' "$work/dvr.out")"
check "R4 jq filter excludes the Regional volume" y "$(grep -q 'INFO R4 existing Outpost volumes=2 ' "$work/dvr.out" && echo y)"
check "service-link limitation is explicit" y "$(grep -q 'no direct service-link health' "$work/dvr.out" && echo y)"
check "customer VIF addresses are not printed" "" "$(grep -Eo '169\.254\.[0-9.]+' "$work/dvr.out" | tr '\n' ' ')"
check "placement-group name is not printed" "" "$(grep -o 'private-name' "$work/dvr.out")"

# CoIP is a warning (and an informational pool finding), not an API failure.
run_check "$work/coip.out" "$work/coip.log" coip
check "CoIP rack exits 0 because WARN is nonfatal" 0 "$?"
check "CoIP route table is WARN" y "$(grep -Eq '^R7 +WARN +.*CoIP' "$work/coip.out" && echo y)"
check "present CoIP pool is INFO" y "$(grep -Eq '^R9 +INFO +1 CoIP pool' "$work/coip.out" && echo y)"

# One failed API call fails the run but does not stop later checks.
: >"$work/fail.log"
env PATH="$work:$PATH" STUB_LOG="$work/fail.log" STUB_MODE=dvr STUB_ACCOUNT="$stub_account" \
  STUB_FAIL=get-outpost-instance-types AWS_PAGER="" \
  "$here/outposts-readonly-check.sh" --region us-west-2 --outpost op-0123456789abcdef0 \
  >"$work/fail.out" 2>&1
rc=$?
check "one failed call fails the run" 1 "$rc"
check "failed call is R3 FAIL" y "$(grep -Eq '^R3 +FAIL +outposts get-outpost-instance-types failed' "$work/fail.out" && echo y)"
check "failed-call account ID is masked" y "$(grep -q '<acct>' "$work/fail.out" && echo y)"
check "later R12 still runs" y "$(grep -Eq '^R12 +PASS ' "$work/fail.out" && echo y)"

# --only selects one result; dependency reads are allowed but no other check runs.
run_check "$work/only.out" "$work/only.log" dvr --only r7
check "--only r7 exits 0" 0 "$?"
check "--only prints one summary row" 1 "$(grep -c '^R[0-9][0-9]* ' "$work/only.out")"
check "--only selected R7" y "$(grep -Eq '^R7 +PASS ' "$work/only.out" && echo y)"
check "--only did not run caller identity" 0 "$(grep -c '^sts get-caller-identity' "$work/only.log" || true)"

# --out is the exact masked stdout stream.
run_check "$work/out.stdout" "$work/out.log" dvr --only r1 --out "$work/out.file"
check "--out file matches stdout" same "$(cmp -s "$work/out.stdout" "$work/out.file" && echo same || echo differs)"

# All calls made by every scenario are read-only; the rejected mutation above is checked separately.
cat "$work/dvr.log" "$work/coip.log" "$work/fail.log" "$work/only.log" "$work/out.log" >"$work/all.log"
bad_ops=$(grep -vcE '^(sts get-caller-identity|[a-z0-9-]+ (describe-|list-|get-))' "$work/all.log" || true)
check "every script AWS call is read-only" 0 "$bad_ops"
check "no write verb appears in script calls" "" \
  "$(grep -E '(^|[[:space:]])(create|put|delete|modify|update|run|start|stop|terminate|authorize|revoke|attach|detach)(-|[[:space:]]|$)' "$work/all.log" | tr '\n' ' ')"

leaks=$(grep -hoE '[0-9]{12}' "$work"/*.out "$work/out.file" 2>/dev/null | sort -u | tr '\n' ' ')
check "no 12-digit account number reaches output" "" "$leaks"

echo "failures: $fails"
[ "$fails" -eq 0 ] || exit 1
echo "outposts-readonly-check-offline: all checks passed"
