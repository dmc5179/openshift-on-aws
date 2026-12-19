#!/usr/bin/env bash
# Offline rendering checks for the platform-none ignition inputs. No AWS or openshift-install calls.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
role=$(cd "$here/../playbooks/roles/generate_ignition" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
fails=0
mkdir -p "$d/ansible-local" "$d/ansible-remote"
export ANSIBLE_LOCAL_TEMP="$d/ansible-local" ANSIBLE_REMOTE_TEMP="$d/ansible-remote"
b64=$(printf x | base64)

cat > "$d/render.yml" <<EOF
- hosts: localhost
  gather_facts: false
  vars_files: [$role/defaults/main.yml]
  tasks:
    - ansible.builtin.template: {src: $role/templates/install-config.yaml.j2, dest: "$d/install.yaml"}
    - ansible.builtin.template: {src: $role/templates/cluster-ingress-default-ingresscontroller.yaml.j2, dest: "$d/ingress.yaml"}
EOF
cat > "$d/vars.yml" <<EOF
slurped_pull_secret_b64: {content: '$b64'}
slurped_key_b64: {content: '$b64'}
private_registry: false
ocp_base_domain: example.com
ocp_cluster_name: c
ocp_cluster_publish: Internal
cluster_network_cidr: 10.128.0.0/14
cluster_network_prefix: 23
service_network_cidr: 172.30.0.0/16
ocp_sdn: OVNKubernetes
master_count: 3
worker_count: 3
fips_enabled: true
rhcos_ami_id: ami-0123456789abcdef0
aws_region: us-east-1
additional_cas: ''
EOF
render() {
  ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, -c local "$d/render.yml" \
    -e @"$d/vars.yml" -e "$1" >"$d/log" 2>&1
}
check() {
  if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

render '{"ocp_platform":"none","platform":"none"}' || { tail -20 "$d/log"; exit 1; }
check "none install-config has platform.none" '{} ' "$(yq -o json '.platform.none' "$d/install.yaml") "
check "none install-config has no AWS section" null "$(yq '.platform.aws' "$d/install.yaml")"
check "none install-config has no amiID" 0 "$(rg -c 'amiID:' "$d/install.yaml" || echo 0)"
check "none keeps FIPS" true "$(yq '.fips' "$d/install.yaml")"
check "none keeps networking" OVNKubernetes "$(yq '.networking.networkType' "$d/install.yaml")"
check "none ingress uses HostNetwork" HostNetwork "$(yq '.spec.endpointPublishingStrategy.type' "$d/ingress.yaml")"
check "none ingress replicas equal worker_count" 3 "$(yq '.spec.replicas' "$d/ingress.yaml")"
check "none ingress selects workers" '' "$(yq '.spec.nodePlacement.nodeSelector.matchLabels."node-role.kubernetes.io/worker"' "$d/ingress.yaml")"

render '{"platform":"aws"}'; cp "$d/install.yaml" "$d/aws-old.yaml"; cp "$d/ingress.yaml" "$d/aws-old-ingress.yaml"
render '{"platform":"aws","ocp_platform":"aws"}'
check "explicit ocp_platform aws install-config unchanged" same \
  "$(cmp -s "$d/aws-old.yaml" "$d/install.yaml" && echo same || echo different)"
check "explicit ocp_platform aws ingress unchanged" same \
  "$(cmp -s "$d/aws-old-ingress.yaml" "$d/ingress.yaml" && echo same || echo different)"

echo "failures: $fails"
exit "$fails"
