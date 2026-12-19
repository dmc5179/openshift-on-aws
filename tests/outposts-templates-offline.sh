#!/usr/bin/env bash
# Offline schema and default-behavior checks for the optional Outposts template parameters.
# No AWS calls.
#
#   tests/outposts-templates-offline.sh
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
cd "$here"

fails=0
templates=(
  cloudformation/01_vpc.yaml
  cloudformation/03_cluster_security.yaml
  cloudformation/04_cluster_bootstrap.yaml
  cloudformation/05_cluster_master_nodes.yaml
  cloudformation/06_cluster_worker_node.yaml
)
regions=(us-east-1 us-gov-west-1 us-iso-east-1 us-isob-east-1 us-isof-south-1)

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; fails=$((fails + 1)); }

check_yq() { # check_yq <description> <expected> <expression> <file>
  local description=$1 expected=$2 expression=$3 file=$4 actual
  if ! actual=$(yq -r "$expression" "$file"); then
    fail "$description (yq failed)"
  elif [ "$actual" = "$expected" ]; then
    pass "$description"
  else
    fail "$description (expected '$expected', got '$actual')"
  fi
}

if cfn-lint -r "${regions[@]}" -t "${templates[@]}"; then
  pass "cfn-lint accepts all five templates in commercial, GovCloud, ISO, ISO-B, and ISO-F"
else
  fail "cfn-lint rejected an Outposts template"
fi

# Contract parameter names and their compatibility defaults.
declare -A parameters=(
  [cloudformation/01_vpc.yaml]="OutpostArn AvailabilityZone LocalGatewayId LocalGatewayRouteTableId OnPremCidrs"
  [cloudformation/03_cluster_security.yaml]="LoadBalancerSecurityGroupId"
  [cloudformation/04_cluster_bootstrap.yaml]="BootstrapPrivateIp RootVolumeType"
  [cloudformation/05_cluster_master_nodes.yaml]="Master0PrivateIp Master1PrivateIp Master2PrivateIp PlacementGroupName"
  [cloudformation/06_cluster_worker_node.yaml]="WorkerPrivateIp PlacementGroupName"
)
for file in "${templates[@]}"; do
  for parameter in ${parameters[$file]}; do
    check_yq "$file has contract parameter $parameter" "true" ".Parameters | has(\"$parameter\")" "$file"
  done
done

for parameter in OutpostArn AvailabilityZone LocalGatewayId LocalGatewayRouteTableId OnPremCidrs; do
  check_yq "01 default for $parameter is empty" "" ".Parameters.$parameter.Default" cloudformation/01_vpc.yaml
done
check_yq "03 load balancer security group default is empty" "" \
  '.Parameters.LoadBalancerSecurityGroupId.Default' cloudformation/03_cluster_security.yaml
for specification in \
  'cloudformation/04_cluster_bootstrap.yaml BootstrapPrivateIp' \
  'cloudformation/05_cluster_master_nodes.yaml Master0PrivateIp' \
  'cloudformation/05_cluster_master_nodes.yaml Master1PrivateIp' \
  'cloudformation/05_cluster_master_nodes.yaml Master2PrivateIp' \
  'cloudformation/05_cluster_master_nodes.yaml PlacementGroupName' \
  'cloudformation/06_cluster_worker_node.yaml WorkerPrivateIp' \
  'cloudformation/06_cluster_worker_node.yaml PlacementGroupName'; do
  read -r file parameter <<< "$specification"
  check_yq "$parameter default is empty" "" ".Parameters.$parameter.Default" "$file"
done

# Each optional property selects AWS::NoValue (or the original AZ expression) under a false-by-default condition.
check_yq "AvailabilityZone condition is false for its empty default" \
  "!Not [!Equals ['', !Ref AvailabilityZone]]" '.Conditions.HasAvailabilityZone' cloudformation/01_vpc.yaml
check_yq "OutpostArn condition is false for its empty default" \
  "!Not [!Equals ['', !Ref OutpostArn]]" '.Conditions.HasOutpostArn' cloudformation/01_vpc.yaml
for subnet in PrivateSubnet1 PrivateSubnet2 PrivateSubnet3; do
  check_yq "$subnet OutpostArn is conditional" \
    '!If [HasOutpostArn, !Ref OutpostArn, !Ref "AWS::NoValue"]' \
    ".Resources.$subnet.Properties.OutpostArn" cloudformation/01_vpc.yaml
done
check_yq "subnet 1 AZ keeps the original default selection" \
  '!If [HasAvailabilityZone, !Ref AvailabilityZone, !Select [0, {'"'"'Fn::GetAZs'"'"': !Ref "AWS::Region"}]]' \
  '.Resources.PrivateSubnet1.Properties.AvailabilityZone' cloudformation/01_vpc.yaml
check_yq "public subnet 1 AZ keeps the original default selection" \
  '!If [HasAvailabilityZone, !Ref AvailabilityZone, !Select [0, {'"'"'Fn::GetAZs'"'"': !Ref "AWS::Region"}]]' \
  '.Resources.PublicSubnet1.Properties.AvailabilityZone' cloudformation/01_vpc.yaml

# All local-gateway and HAProxy ingress resources have explicit conditions whose empty inputs are false.
check_yq "local gateway condition requires both non-empty IDs" "!And" \
  '.Conditions.HasLocalGateway | tag' cloudformation/01_vpc.yaml
for resource in LocalGatewayRouteTableVpcAssociation \
  LocalGatewayRoute1Cidr1 LocalGatewayRoute1Cidr2 LocalGatewayRoute1Cidr3 \
  LocalGatewayRoute2Cidr1 LocalGatewayRoute2Cidr2 LocalGatewayRoute2Cidr3 \
  LocalGatewayRoute3Cidr1 LocalGatewayRoute3Cidr2 LocalGatewayRoute3Cidr3; do
  check_yq "$resource has an explicit condition" "true" \
    ".Resources.$resource | has(\"Condition\")" cloudformation/01_vpc.yaml
done
check_yq "load balancer security group condition is false for its empty default" \
  "!Not [!Equals ['', !Ref LoadBalancerSecurityGroupId]]" \
  '.Conditions.HasLoadBalancerSg' cloudformation/03_cluster_security.yaml
for resource in MasterIngressLoadBalancerApi MasterIngressLoadBalancerMachineConfig \
  LoadBalancerIngressMasterMachineConfig LoadBalancerIngressWorkerMachineConfig \
  WorkerIngressLoadBalancerHttp WorkerIngressLoadBalancerHttps WorkerIngressLoadBalancerMetrics; do
  check_yq "$resource has an explicit condition" "HasLoadBalancerSg" \
    ".Resources.$resource.Condition" cloudformation/03_cluster_security.yaml
done
check_yq "03 admits master machine-config requests to the HAProxy group" "MasterSecurityGroup.GroupId" \
  '.Resources.LoadBalancerIngressMasterMachineConfig.Properties.SourceSecurityGroupId' \
  cloudformation/03_cluster_security.yaml
check_yq "03 admits worker machine-config requests to the HAProxy group" "WorkerSecurityGroup.GroupId" \
  '.Resources.LoadBalancerIngressWorkerMachineConfig.Properties.SourceSecurityGroupId' \
  cloudformation/03_cluster_security.yaml
check_yq "03 admits HAProxy API return traffic to masters" "LoadBalancerSecurityGroupId" \
  '.Resources.MasterIngressLoadBalancerApi.Properties.SourceSecurityGroupId' \
  cloudformation/03_cluster_security.yaml
check_yq "03 admits HAProxy machine-config return traffic to masters" "LoadBalancerSecurityGroupId" \
  '.Resources.MasterIngressLoadBalancerMachineConfig.Properties.SourceSecurityGroupId' \
  cloudformation/03_cluster_security.yaml
check_yq "04 attaches the master group to bootstrap for HAProxy return traffic" "MasterSecurityGroupId" \
  '.Resources.BootstrapInstance.Properties.NetworkInterfaces[0].GroupSet[1]' \
  cloudformation/04_cluster_bootstrap.yaml

for specification in \
  'cloudformation/04_cluster_bootstrap.yaml HasBootstrapPrivateIp BootstrapInstance PrivateIpAddress BootstrapPrivateIp' \
  'cloudformation/05_cluster_master_nodes.yaml HasMaster0PrivateIp Master0 PrivateIpAddress Master0PrivateIp' \
  'cloudformation/05_cluster_master_nodes.yaml HasMaster1PrivateIp Master1 PrivateIpAddress Master1PrivateIp' \
  'cloudformation/05_cluster_master_nodes.yaml HasMaster2PrivateIp Master2 PrivateIpAddress Master2PrivateIp' \
  'cloudformation/06_cluster_worker_node.yaml HasWorkerPrivateIp Worker PrivateIpAddress WorkerPrivateIp'; do
  read -r file condition resource property parameter <<< "$specification"
  check_yq "$condition is false for the empty default" \
    "!Not [!Equals [!Ref $parameter, \"\"]]" ".Conditions.$condition" "$file"
  check_yq "$resource $property is removed by default" \
    "!If [$condition, !Ref $parameter, !Ref \"AWS::NoValue\"]" \
    ".Resources.$resource.Properties.NetworkInterfaces[0].$property" "$file"
done
for file in cloudformation/05_cluster_master_nodes.yaml cloudformation/06_cluster_worker_node.yaml; do
  check_yq "$file placement condition is false for the empty default" \
    '!Not [!Equals [!Ref PlacementGroupName, ""]]' '.Conditions.HasPlacementGroup' "$file"
done
for resource in Master0 Master1 Master2; do
  check_yq "$resource placement group is removed by default" \
    '!If [HasPlacementGroup, !Ref PlacementGroupName, !Ref "AWS::NoValue"]' \
    ".Resources.$resource.Properties.PlacementGroupName" cloudformation/05_cluster_master_nodes.yaml
done
check_yq "worker placement group is removed by default" \
  '!If [HasPlacementGroup, !Ref PlacementGroupName, !Ref "AWS::NoValue"]' \
  '.Resources.Worker.Properties.PlacementGroupName' cloudformation/06_cluster_worker_node.yaml

echo "failures: $fails"
[ "$fails" -eq 0 ]
