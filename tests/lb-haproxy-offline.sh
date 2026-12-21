#!/usr/bin/env bash
# Offline checks for the platform-none HAProxy load balancer template. No AWS calls.
#
#   tests/lb-haproxy-offline.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
template=$here/../cloudformation/lb-haproxy.yaml
fails=0

check_cmd() { # check_cmd <what> <command...>
  local what=$1
  shift
  if "$@" >/dev/null; then
    echo "PASS $what"
  else
    echo "FAIL $what"
    fails=$((fails + 1))
  fi
}

no_ssm() {
  ! rg -ni '(^|[^[:alnum:]])ssm([^[:alnum:]]|$)|systems[[:space:]]+manager' "$template"
}

no_aws_cli_in_user_data() {
  ! yq -r '.. | select(tag == "!!map") | select(has("UserData")) | .UserData' "$template" |
    rg -i '(^|[[:space:]])aws[[:space:]]'
}

regions=(us-east-1 us-gov-west-1 us-iso-east-1 us-isob-east-1 us-isof-south-1)
check_cmd "cfn-lint (${regions[*]})" cfn-lint --regions "${regions[@]}" -- "$template"

required=(InfrastructureName VpcId VpcCidr Lb0Subnet Lb1Subnet Lb0PrivateIp Lb1PrivateIp LbAmiId LbKeyName)
for parameter in "${required[@]}"; do
  check_cmd "$parameter is required" \
    yq -e ".Parameters.$parameter | has(\"Default\") | not" "$template"
done

for parameter in MasterSecurityGroupId WorkerSecurityGroupId; do
  check_cmd "$parameter is optional" \
    yq -e ".Parameters.$parameter.Default == \"\"" "$template"
done

check_cmd "22623 has no CIDR-sourced rule" \
  yq -e '[.. | select(tag == "!!map") | select(.FromPort == 22623 and has("CidrIp"))] | length == 0' "$template"

check_cmd "22623 is sourced from the existing master and worker security groups" \
  yq -e '(.Resources.LbIngressMasterMachineConfig.Properties.SourceSecurityGroupId == "MasterSecurityGroupId") and
    (.Resources.LbIngressWorkerMachineConfig.Properties.SourceSecurityGroupId == "WorkerSecurityGroupId") and
    (.Resources.LbIngressMasterMachineConfig.Condition == "HasMasterSecurityGroup") and
    (.Resources.LbIngressWorkerMachineConfig.Condition == "HasWorkerSecurityGroup")' "$template"

for parameter in VpcCidr SshAllowedCidr InternalClientCidr; do
  check_cmd "$parameter rejects 0.0.0.0/0" \
    bash -c 'yq -r ".Rules.RejectWorldOpenCidrs.Assertions[]" "$1" | rg -q "0\\.0\\.0\\.0/0.*!Ref $2"' \
    bash "$template" "$parameter"
done

check_cmd "EIP mode requires external publish" \
  bash -c 'yq -r ".Rules.ExternalAddressNeedsExternalPublish" "$1" |
    rg -q "RuleCondition:.*eip.*ExternalAddressMode" &&
    yq -r ".Rules.ExternalAddressNeedsExternalPublish" "$1" |
    rg -q "Assert:.*external.*Publish"' bash "$template"

check_cmd "LB metadata requires IMDSv2 with hop limit one" \
  yq -e '(.Parameters.MetadataHttpTokens.Default == "required") and
    (.Resources.LbLaunchTemplate.Properties.LaunchTemplateData.MetadataOptions.HttpPutResponseHopLimit == 1)' "$template"

check_cmd "placement group spread level is a parameter (host on Outposts, rack in a Region)" \
  yq -e '((.Resources.LbPlacementGroup.Properties.SpreadLevel | tag) == "!Ref") and
    (.Resources.LbPlacementGroup.Properties.SpreadLevel == "PlacementSpreadLevel") and
    ((.Parameters.PlacementSpreadLevel.AllowedValues | join(",")) == "host,rack")' "$template"

check_cmd "both EIPs are conditional on UseEips" \
  yq -e '([.Resources[] | select(.Type == "AWS::EC2::EIP")] | length == 2) and
    (.Resources.Lb0Eip.Condition == "UseEips") and (.Resources.Lb1Eip.Condition == "UseEips")' "$template"

check_cmd "no IAM resources" \
  yq -e '[.Resources[] | select(.Type | test("^AWS::IAM::"))] | length == 0' "$template"

check_cmd "no Systems Manager references" no_ssm

outputs=(LbSecurityGroupId Lb0PrivateIp Lb1PrivateIp Lb0PublicIp Lb1PublicIp Lb0InstanceId Lb1InstanceId)
for output in "${outputs[@]}"; do
  check_cmd "$output output exists" yq -e ".Outputs | has(\"$output\")" "$template"
done

check_cmd "user data contains no AWS CLI calls" no_aws_cli_in_user_data

check_cmd "placeholder enables HAProxy without starting its listener-free configuration" \
  bash -c '[ "$(rg -c "systemctl enable haproxy" "$1")" -eq 2 ] && ! rg -q "enable --now haproxy" "$1"' \
  bash "$template"

if [ "$fails" -ne 0 ]; then
  echo "failures: $fails"
  exit 1
fi
echo "failures: 0"
