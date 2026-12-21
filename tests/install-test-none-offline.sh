#!/usr/bin/env bash
# Offline coverage for install-test.sh's platform-none / HAProxy path. Dry runs use guard stubs;
# --yes runs use deterministic aws/ansible/oc/installer stubs and never contact AWS.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
script=$here/install-test.sh
fails=0

check() {
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

have() {
  if grep -qF -- "$3" "$2"; then echo "PASS $1"
  else echo "FAIL $1: '$3' not found in $(basename "$2")"; fails=$((fails + 1)); fi
}

have_not() {
  if grep -qF -- "$3" "$2"; then
    echo "FAIL $1: '$3' found in $(basename "$2")"; fails=$((fails + 1))
  else echo "PASS $1"; fi
}

before() { # before <what> <file> <first-fixed-string> <second-fixed-string>
  local a b
  a=$(grep -nF -m1 -- "$3" "$2" | cut -d: -f1)
  b=$(grep -nF -m1 -- "$4" "$2" | cut -d: -f1)
  if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then echo "PASS $1"
  else echo "FAIL $1: '$3' (${a:-missing}) is not before '$4' (${b:-missing})"; fails=$((fails + 1)); fi
}

tmp=$(mktemp -d /tmp/install-test-none.XXXXXX)
if [ -n "${INSTALL_NONE_KEEP:-}" ]; then trap 'echo "scratch dir kept: $tmp"' EXIT
else trap 'rm -rf -- "$tmp"' EXIT; fi
mkdir -p "$tmp/bin" "$tmp/params" "$tmp/mirror"
printf '[helper_node]\nlocalhost ansible_connection=local\n[httpd_server]\nlocalhost ansible_connection=local\n' > "$tmp/inventory"

write_vars() { # write_vars <case> <Internal|External> <none|eip> [platform]
  local name=$1 publish=$2 address_mode=$3 platform=${4:-none}
  cat > "$tmp/vars-$name.yml" <<EOF
infrastructure_id: $name
aws_region: us-east-2
ocp_cluster_name: $name
ocp_base_domain: example.com
ocp_cluster_publish: $publish
ocp_platform: $platform
worker_count: 2
master_count: 3
cf_params_dir: $tmp/params
cf_bootstrap_ignition_location: s3://$name-ignition/bootstrap.ign
mirror_base: $tmp/mirror
openshift_install: $tmp/bin/openshift-install
lb_external_address_mode: $address_mode
EOF
}

expected_stages='bucket
vpc
infra-security
dns
ignition
nodes
bootstrap
install
verify
teardown'

assert_stage_order() { # assert_stage_order <case>
  local got
  got=$(sed -n 's/^== stage //p' "$tmp/out-$1")
  check "$1: all stages are in order" "$expected_stages" "$got"
}

assert_none_shape() { # assert_none_shape <case> [command-transcript]
  local name=$1 out=$tmp/out-$1 commands=${2:-$tmp/out-$1}
  have "$name: HAProxy stack template" "$commands" "lb-haproxy.yaml"
  have_not "$name: no 02 stack" "$commands" "02_cluster_infra.yaml"
  before "$name: LB stack created before 03" "$commands" \
    "create-stack --stack-name $name-lb" "create-stack --stack-name $name-security"
  before "$name: worker stacks precede HAProxy present" "$commands" \
    "create-stack --stack-name $name-worker-1" "haproxy_bootstrap=present"
  if [ "$commands" = "$out" ]; then
    before "$name: HAProxy present precedes bootstrap stage" "$out" \
      "haproxy_bootstrap=present" "== stage bootstrap"
  else
    before "$name: HAProxy present precedes bootstrap wait" "$commands" \
      "haproxy_bootstrap=present" "wait-for bootstrap-complete"
  fi
  before "$name: HAProxy absent precedes bootstrap deletion" "$commands" \
    "haproxy_bootstrap=absent" "delete-stack --stack-name $name-bootstrap"
  have_not "$name: no NLB target playbook" "$commands" "cloudformation_targets.yaml"
  before "$name: teardown 04-06 before 03" "$commands" \
    "delete-stack --stack-name $name-masters" "delete-stack --stack-name $name-security"
  before "$name: teardown 03 before LB" "$commands" \
    "delete-stack --stack-name $name-security" "delete-stack --stack-name $name-lb"
  before "$name: teardown LB before 01" "$commands" \
    "delete-stack --stack-name $name-lb" "delete-stack --stack-name $name-vpc"
  have "$name: failures: 0" "$out" "failures: 0"
}

# Guard stubs prove dry runs invoke nothing external.
for cmd in aws ansible-playbook oc openshift-install; do
  cat > "$tmp/bin/$cmd" <<'EOF'
#!/bin/sh
echo "guard stub called: $0 $*" >&2
exit 99
EOF
  chmod +x "$tmp/bin/$cmd"
done
export PATH="$tmp/bin:$PATH"

run_dry() {
  timeout 60 bash "$script" --vars "$tmp/vars-$1.yml" --inventory "$tmp/inventory" \
    --log-dir "$tmp/log-dry-$1" --stop-after teardown > "$tmp/out-$1" 2>&1
  check "$1 dry run exits 0" 0 "$?"
  assert_stage_order "$1"
  assert_none_shape "$1"
}

echo "== platform-none dry runs"
write_vars dry-internal Internal none
run_dry dry-internal
have "Internal: private api-int has both LB outputs and TTL 60" "$tmp/out-dry-internal" \
  "record: api-int.dry-internal.example.com -> <dry-internal-lb.Lb0PrivateIp>, <dry-internal-lb.Lb1PrivateIp> (TTL 60"
have_not "Internal: no public zone lookup" "$tmp/out-dry-internal" "<public-zone-id>"

write_vars dry-eip External eip
run_dry dry-eip
have "External eip: public API has both public outputs" "$tmp/out-dry-eip" \
  "record: api.dry-eip.example.com -> <dry-eip-lb.Lb0PublicIp>, <dry-eip-lb.Lb1PublicIp> (TTL 60"
have "External eip: public apps has both public outputs" "$tmp/out-dry-eip" \
  "record: *.apps.dry-eip.example.com -> <dry-eip-lb.Lb0PublicIp>, <dry-eip-lb.Lb1PublicIp> (TTL 60"

write_vars dry-none External none
run_dry dry-none
have "External none: API manual-DNS instruction" "$tmp/out-dry-none" \
  "manual DNS required (the HAProxy stack has no public IP pair): create TTL 60 A record api.dry-none.example.com"
have "External none: apps manual-DNS instruction" "$tmp/out-dry-none" \
  "manual DNS required (the HAProxy stack has no public IP pair): create TTL 60 A record *.apps.dry-none.example.com"

# The checked-in T13 example itself must remain a complete no-call input, including the explicit
# ignition_configs path consumed by cloudformation_params.yml and haproxy_config.yaml.
example=$repo/variants/outposts/t13-external-eip.vars.yml.example
timeout 60 bash "$script" --vars "$example" --inventory "$tmp/inventory" \
  --log-dir "$tmp/log-t13-example" --stop-after teardown > "$tmp/out-t13-example" 2>&1
check "T13 example dry run exits 0" 0 "$?"
got=$(sed -n 's/^== stage //p' "$tmp/out-t13-example")
check "T13 example prints every stage" "$expected_stages" "$got"
check "T13 example defines ignition_configs" '{{ mirror_base }}/{{ ocp_cluster_name }}' \
  "$(yq -r '.ignition_configs' "$example")"
have "T13 example reaches HAProxy present" "$tmp/out-t13-example" "haproxy_bootstrap=present"
have "T13 example reaches HAProxy absent" "$tmp/out-t13-example" "haproxy_bootstrap=absent"

# Compare the platform-aws dry-run transcript with main. Normalize only each script's repository
# root; command ordering and every argument remain byte-for-byte compared.
echo "== platform-aws dry-run output is unchanged from main"
write_vars aws-same External eip aws
mkdir -p "$tmp/main/tests"
git -C "$repo" show main:tests/install-test.sh > "$tmp/main/tests/install-test.sh"
chmod +x "$tmp/main/tests/install-test.sh"
bash "$script" --vars "$tmp/vars-aws-same.yml" --inventory "$tmp/inventory" \
  --log-dir "$tmp/aws-logs" --stop-after teardown > "$tmp/aws-current.out" 2>&1
current_rc=$?
bash "$tmp/main/tests/install-test.sh" --vars "$tmp/vars-aws-same.yml" --inventory "$tmp/inventory" \
  --log-dir "$tmp/aws-logs" --stop-after teardown > "$tmp/aws-main.out" 2>&1
main_rc=$?
sed "s|$repo|<repo>|g" "$tmp/aws-current.out" > "$tmp/aws-current.normalized"
sed "s|$tmp/main|<repo>|g" "$tmp/aws-main.out" > "$tmp/aws-main.normalized"
check "platform aws current dry run exits like main" "$main_rc" "$current_rc"
if cmp -s "$tmp/aws-main.normalized" "$tmp/aws-current.normalized"; then
  echo "PASS platform aws dry-run output unchanged"
else
  echo "FAIL platform aws dry-run output changed"
  diff -u "$tmp/aws-main.normalized" "$tmp/aws-current.normalized" | head -n 80
  fails=$((fails + 1))
fi

# Replace guard stubs with successful live-run stubs.
cat > "$tmp/bin/aws" <<'EOF'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >> "${NONE_CALLS:?}"
case "$1 $2" in
  "s3api head-bucket") exit 1 ;;
  "cloudformation describe-stacks")
    case "$*" in
      *"OutputKey=='VpcId'"*) echo vpc-00000000000000001 ;;
      *"OutputKey=='Lb0PrivateIp'"*) echo 10.0.0.10 ;; # gitleaks:allow (stub output key, not a secret)
      *"OutputKey=='Lb1PrivateIp'"*) echo 10.0.0.11 ;; # gitleaks:allow (stub output key, not a secret)
      *"OutputKey=='Lb0PublicIp'"*)
        if [ "${NONE_PUBLIC_MODE:-none}" = eip ]; then echo 198.51.100.10; else echo None; fi ;;
      *"OutputKey=='Lb1PublicIp'"*)
        if [ "${NONE_PUBLIC_MODE:-none}" = eip ]; then echo 198.51.100.11; else echo None; fi ;;
    esac ;;
  "route53 create-hosted-zone") echo /hostedzone/ZPRIVATE ;;
  "route53 list-hosted-zones-by-name")
    if [[ $* == *'PrivateZone'* && $* != *'PrivateZone==`false`'* ]]; then
      echo /hostedzone/ZPRIVATE
    elif [ "${NONE_ZONE_MODE:-found}" = missing ]; then echo None
    else echo /hostedzone/ZPUBLIC
    fi ;;
  "route53 list-resource-record-sets")
    if [[ $* == *'--query length('* ]]; then echo 0
    elif [ -n "${NONE_FOREIGN_ZONE:-}" ] && [[ $* == *"--hosted-zone-id $NONE_FOREIGN_ZONE"* ]] && \
      [ -n "${NONE_FOREIGN_RECORD:-}" ]; then
      printf '[{"Name":"%s","Type":"A","TTL":300,"ResourceRecords":[{"Value":"192.0.2.50"}]}]\n' \
        "$NONE_FOREIGN_RECORD"
    elif [ -e "${NONE_TEARDOWN_MARKER:?}" ]; then
      printf '[{"Name":"api.%s.","Type":"A","TTL":60,"ResourceRecords":[{"Value":"10.0.0.10"},{"Value":"10.0.0.11"}]},{"Name":"api-int.%s.","Type":"A","TTL":60,"ResourceRecords":[{"Value":"10.0.0.10"},{"Value":"10.0.0.11"}]},{"Name":"*.apps.%s.","Type":"A","TTL":60,"ResourceRecords":[{"Value":"10.0.0.10"},{"Value":"10.0.0.11"}]}]\n' \
        "${NONE_RECORD_DOMAIN:?}" "${NONE_RECORD_DOMAIN:?}" "${NONE_RECORD_DOMAIN:?}"
    else echo '[]'; fi ;;
  "route53 change-resource-record-sets")
    if [ "${NONE_FAIL_PUBLIC_DELETE:-no}" = yes ] && [[ $* == *'--hosted-zone-id ZPUBLIC'* ]] && \
      [[ $* == *'"Action":"DELETE"'* ]]; then exit 1; fi ;;
  "cloudformation list-stacks"|"ec2 describe-instances"|"elbv2 describe-load-balancers"|\
  "s3api list-buckets"|"route53 list-hosted-zones") echo 0 ;;
esac
exit 0
EOF

cat > "$tmp/bin/ansible-playbook" <<'EOF'
#!/usr/bin/env bash
printf 'ansible-playbook %s\n' "$*" >> "${NONE_CALLS:?}"
if [[ $* == *generate_ignition.yaml* ]]; then
  for arg in "$@"; do [[ $arg == @* ]] && vars=${arg#@}; done
  mirror=$(yq -r '.mirror_base' "$vars")
  cluster=$(yq -r '.ocp_cluster_name' "$vars")
  infra=$(yq -r '.infrastructure_id' "$vars")
  mkdir -p "$mirror/$cluster"
  printf '{"infraID":"%s"}\n' "$infra" > "$mirror/$cluster/metadata.json"
fi
exit 0
EOF

cat > "$tmp/bin/openshift-install" <<'EOF'
#!/usr/bin/env bash
printf 'openshift-install %s\n' "$*" >> "${NONE_CALLS:?}"
if [ "${1:-} ${2:-}" = 'destroy cluster' ]; then : > "${NONE_TEARDOWN_MARKER:?}"; fi
if [ "${1:-} ${2:-}" = 'wait-for install-complete' ]; then sleep 0.2; fi
exit 0
EOF

cat > "$tmp/bin/oc" <<'EOF'
#!/usr/bin/env bash
printf 'oc %s\n' "$*" >> "${NONE_CALLS:?}"
case "$*" in
  *'get csr -o name'*) echo 'certificatesigningrequest.certificates.k8s.io/test-csr' ;;
  *'adm certificate approve'*)
    echo 'approved for account 123456789012 AWS_SESSION_TOKEN=fake-session-token-value' ;; # gitleaks:allow (stub token, not a secret)
  *'get clusteroperators -o json'*) echo '{"items":[]}' ;;
  *'get nodes -l node-role.kubernetes.io/master --no-headers'*)
    printf 'm0 Ready\nm1 Ready\nm2 Ready\n' ;;
  *'get nodes -l node-role.kubernetes.io/worker --no-headers'*)
    printf 'w0 Ready\nw1 Ready\n' ;;
esac
exit 0
EOF
chmod +x "$tmp/bin/aws" "$tmp/bin/ansible-playbook" "$tmp/bin/openshift-install" "$tmp/bin/oc"

assert_upsert() { # assert_upsert <what> <calls> <zone> <name> <ip0> <ip1>
  local lines
  lines=$(grep -F '"Action":"UPSERT"' "$2" | grep -F -- "--hosted-zone-id $3" | \
    grep -F "\"Name\":\"$4\"" | grep -F "\"Value\":\"$5\"" | grep -F "\"Value\":\"$6\"" || true)
  if grep -qF '"TTL":60' <<< "$lines"; then echo "PASS $1"
  else echo "FAIL $1: matching TTL-60 UPSERT not found"; fails=$((fails + 1)); fi
}

assert_delete() { # assert_delete <what> <calls> <zone> <record-name>
  local lines
  lines=$(grep -F '"Action":"DELETE"' "$2" | grep -F -- "--hosted-zone-id $3" | \
    grep -F "\"Name\":\"$4\"" || true)
  if [ -n "$lines" ]; then echo "PASS $1"
  else echo "FAIL $1: matching DELETE not found"; fails=$((fails + 1)); fi
}

run_stub() { # run_stub <case> <publish> <mode> [zone-mode]
  local name=$1 publish=$2 mode=$3 zone_mode=${4:-found}
  write_vars "$name" "$publish" "$mode"
  : > "$tmp/calls-$name"
  rm -f "$tmp/teardown-$name"
  NONE_CALLS="$tmp/calls-$name" NONE_PUBLIC_MODE="$mode" NONE_ZONE_MODE="$zone_mode" \
    NONE_RECORD_DOMAIN="$name.example.com" \
    NONE_TEARDOWN_MARKER="$tmp/teardown-$name" timeout 90 bash "$script" \
      --vars "$tmp/vars-$name.yml" --inventory "$tmp/inventory" --log-dir "$tmp/log-$name" \
      --yes --stop-after teardown > "$tmp/out-$name" 2>&1
  check "$name stubbed run exits 0" 0 "$?"
  assert_stage_order "$name"
  assert_none_shape "$name" "$tmp/calls-$name"
  assert_upsert "$name: private API A record" "$tmp/calls-$name" ZPRIVATE \
    "api.$name.example.com" 10.0.0.10 10.0.0.11
  assert_upsert "$name: private api-int A record" "$tmp/calls-$name" ZPRIVATE \
    "api-int.$name.example.com" 10.0.0.10 10.0.0.11
  assert_upsert "$name: private apps A record" "$tmp/calls-$name" ZPRIVATE \
    "*.apps.$name.example.com" 10.0.0.10 10.0.0.11
  # T13 attempt 6: the operators need *.apps before install-complete. The record is written in the
  # dns stage, so its first UPSERT comes before the bootstrap wait and the install-complete wait.
  local apps_line boot_line done_line
  apps_line=$(grep -nF '"Action":"UPSERT"' "$tmp/calls-$name" | grep -F "\"Name\":\"*.apps.$name.example.com\"" \
    | head -1 | cut -d: -f1)
  boot_line=$(grep -nF 'wait-for bootstrap-complete' "$tmp/calls-$name" | head -1 | cut -d: -f1)
  done_line=$(grep -nF 'wait-for install-complete' "$tmp/calls-$name" | head -1 | cut -d: -f1)
  if [ -n "$apps_line" ] && [ -n "$boot_line" ] && [ -n "$done_line" ] && \
     [ "$apps_line" -lt "$boot_line" ] && [ "$apps_line" -lt "$done_line" ]; then
    echo "PASS $name: *.apps written before the bootstrap and install-complete waits"
  else
    echo "FAIL $name: *.apps UPSERT line '${apps_line:-none}' not before waits (${boot_line:-none}, ${done_line:-none})"
    fails=$((fails + 1))
  fi
  assert_delete "$name: private api purge" "$tmp/calls-$name" ZPRIVATE "api.$name.example.com."
  assert_delete "$name: private api-int purge" "$tmp/calls-$name" ZPRIVATE "api-int.$name.example.com."
  assert_delete "$name: private apps purge" "$tmp/calls-$name" ZPRIVATE "*.apps.$name.example.com."
  if [ ! -e "$tmp/mirror/$name/.install-test-dns" ]; then
    echo "PASS $name: DNS state file removed by successful teardown"
  else
    echo "FAIL $name: DNS state file remains after successful teardown"
    fails=$((fails + 1))
  fi
}

echo "== platform-none stubbed runs"
run_stub stub Internal none
have_not "Internal: no public-zone changes" "$tmp/calls-stub" "--hosted-zone-id ZPUBLIC"
have_not "CSR log redacts the account ID" "$tmp/log-stub/csrs.log" "123456789012"
have_not "CSR log redacts the fake token" "$tmp/log-stub/csrs.log" "fake-session-token-value" # gitleaks:allow (stub token, not a secret)
have "CSR log contains the account placeholder" "$tmp/log-stub/csrs.log" "<acct>"
have "CSR log contains the token placeholder" "$tmp/log-stub/csrs.log" "AWS_SESSION_TOKEN=<REDACTED>"

run_stub stub-eip External eip
assert_upsert "External eip: public API A record" "$tmp/calls-stub-eip" ZPUBLIC \
  api.stub-eip.example.com 198.51.100.10 198.51.100.11
assert_upsert "External eip: public apps A record" "$tmp/calls-stub-eip" ZPUBLIC \
  '*.apps.stub-eip.example.com' 198.51.100.10 198.51.100.11
assert_delete "External eip: public API purge" "$tmp/calls-stub-eip" ZPUBLIC api.stub-eip.example.com.
assert_delete "External eip: public apps purge" "$tmp/calls-stub-eip" ZPUBLIC '*.apps.stub-eip.example.com.'
before "External eip: public DNS purge precedes LB stack deletion" "$tmp/calls-stub-eip" \
  'change-resource-record-sets --hosted-zone-id ZPUBLIC --change-batch {"Changes":[{"Action":"DELETE"' \
  'cloudformation delete-stack --stack-name stub-eip-lb'

run_stub stub-none External none
have "External none: live API instruction" "$tmp/out-stub-none" \
  "manual DNS required (the HAProxy stack has no public IP pair): create TTL 60 A record api.stub-none.example.com"
have "External none: live apps instruction" "$tmp/out-stub-none" \
  "manual DNS required (the HAProxy stack has no public IP pair): create TTL 60 A record *.apps.stub-none.example.com"
have_not "External none: no public UPSERT" "$tmp/calls-stub-none" \
  "change-resource-record-sets --hosted-zone-id ZPUBLIC --change-batch {\"Changes\":[{\"Action\":\"UPSERT\""
have_not "External none: no public purge" "$tmp/calls-stub-none" \
  "change-resource-record-sets --hosted-zone-id ZPUBLIC --change-batch {\"Changes\":[{\"Action\":\"DELETE\""

run_stub stub-no-zone External eip missing
have "External eip without public zone: API instruction carries both EIPs" "$tmp/out-stub-no-zone" \
  "manual DNS required (no public hosted zone found): create TTL 60 A record api.stub-no-zone.example.com with 198.51.100.10 and 198.51.100.11"
have "External eip without public zone: apps instruction carries both EIPs" "$tmp/out-stub-no-zone" \
  "manual DNS required (no public hosted zone found): create TTL 60 A record *.apps.stub-no-zone.example.com with 198.51.100.10 and 198.51.100.11"

echo "== platform-none resume and teardown-only discovery"
write_vars resume-none External eip
printf 'cf_stack_lb: resume-custom-lb\n' >> "$tmp/vars-resume-none.yml"
: > "$tmp/calls-resume-none"
rm -f "$tmp/teardown-resume-none"
NONE_CALLS="$tmp/calls-resume-none" NONE_PUBLIC_MODE=eip NONE_ZONE_MODE=found \
  NONE_RECORD_DOMAIN=resume-none.example.com NONE_TEARDOWN_MARKER="$tmp/teardown-resume-none" \
  timeout 60 bash "$script" --vars "$tmp/vars-resume-none.yml" --inventory "$tmp/inventory" \
    --log-dir "$tmp/log-resume-none" --yes --from install --stop-after install --keep \
    > "$tmp/out-resume-none" 2>&1
check "resumed platform-none install exits 0" 0 "$?"
have "resume discovers the private zone" "$tmp/calls-resume-none" \
  "route53 list-hosted-zones-by-name --dns-name resume-none.example.com."
have "resume discovers the public zone" "$tmp/calls-resume-none" \
  "route53 list-hosted-zones-by-name --dns-name example.com."
have "resume reads the configured LB stack" "$tmp/calls-resume-none" \
  "cloudformation describe-stacks --stack-name resume-custom-lb"
assert_upsert "resume writes private apps to the restored zone" "$tmp/calls-resume-none" ZPRIVATE \
  '*.apps.resume-none.example.com' 10.0.0.10 10.0.0.11
assert_upsert "resume writes public apps to the restored zone" "$tmp/calls-resume-none" ZPUBLIC \
  '*.apps.resume-none.example.com' 198.51.100.10 198.51.100.11
have "resume persists private DNS ownership" "$tmp/mirror/resume-none/.install-test-dns" \
  $'ZPRIVATE\t*.apps.resume-none.example.com'
have "resume persists public DNS ownership" "$tmp/mirror/resume-none/.install-test-dns" \
  $'ZPUBLIC\t*.apps.resume-none.example.com'

: > "$tmp/calls-teardown-only"
: > "$tmp/teardown-only-marker"
NONE_CALLS="$tmp/calls-teardown-only" NONE_PUBLIC_MODE=eip NONE_ZONE_MODE=found \
  NONE_RECORD_DOMAIN=resume-none.example.com NONE_TEARDOWN_MARKER="$tmp/teardown-only-marker" \
  timeout 60 bash "$script" --vars "$tmp/vars-resume-none.yml" --inventory "$tmp/inventory" \
    --log-dir "$tmp/log-teardown-only" --yes --teardown-only > "$tmp/out-teardown-only" 2>&1
check "platform-none teardown-only exits 0" 0 "$?"
have "teardown-only deletes the configured LB stack" "$tmp/calls-teardown-only" \
  "cloudformation delete-stack --stack-name resume-custom-lb"
have "teardown-only rediscovers the private zone" "$tmp/calls-teardown-only" \
  "route53 list-hosted-zones-by-name --dns-name resume-none.example.com."
have "teardown-only rediscovers the public zone" "$tmp/calls-teardown-only" \
  "route53 list-hosted-zones-by-name --dns-name example.com."
assert_delete "teardown-only purges private apps" "$tmp/calls-teardown-only" ZPRIVATE \
  '*.apps.resume-none.example.com.'
assert_delete "teardown-only purges public apps" "$tmp/calls-teardown-only" ZPUBLIC \
  '*.apps.resume-none.example.com.'
if [ ! -e "$tmp/mirror/resume-none/.install-test-dns" ]; then
  echo "PASS teardown-only removes the DNS state file"
else
  echo "FAIL teardown-only leaves the DNS state file"
  fails=$((fails + 1))
fi

echo "== caller-owned zone collision and empty-state teardown"
write_vars caller-foreign Internal none
printf 'aws_private_zone_id: ZCALLER\n' >> "$tmp/vars-caller-foreign.yml"
: > "$tmp/calls-caller-foreign"
rm -f "$tmp/teardown-caller-foreign"
NONE_CALLS="$tmp/calls-caller-foreign" NONE_PUBLIC_MODE=none NONE_ZONE_MODE=found \
  NONE_RECORD_DOMAIN=caller-foreign.example.com \
  NONE_TEARDOWN_MARKER="$tmp/teardown-caller-foreign" NONE_FOREIGN_ZONE=ZCALLER \
  NONE_FOREIGN_RECORD='\\052.apps.caller-foreign.example.com.' timeout 90 bash "$script" \
    --vars "$tmp/vars-caller-foreign.yml" --inventory "$tmp/inventory" \
    --log-dir "$tmp/log-caller-foreign" --yes --stop-after install --keep \
    > "$tmp/out-caller-foreign" 2>&1
caller_foreign_rc=$?
if [ "$caller_foreign_rc" -ne 0 ]; then echo "PASS caller-owned foreign apps record makes install fail"
else echo "FAIL caller-owned foreign apps record was overwritten"; fails=$((fails + 1)); fi
have "foreign-record refusal explains ownership state" "$tmp/out-caller-foreign" \
  "refusing to overwrite existing A record *.apps.caller-foreign.example.com in caller-owned zone ZCALLER"
have_not "foreign caller apps record is not UPSERTed" "$tmp/calls-caller-foreign" \
  '"Name":"*.apps.caller-foreign.example.com"'

write_vars no-dns External eip
printf 'aws_private_zone_id: ZCALLER\naws_public_zone_id: ZPUBLIC\n' >> "$tmp/vars-no-dns.yml"
: > "$tmp/calls-no-dns"
rm -rf -- "$tmp/mirror/no-dns"
rm -f "$tmp/teardown-no-dns"
NONE_CALLS="$tmp/calls-no-dns" NONE_PUBLIC_MODE=eip NONE_ZONE_MODE=found \
  NONE_RECORD_DOMAIN=no-dns.example.com NONE_TEARDOWN_MARKER="$tmp/teardown-no-dns" \
  timeout 60 bash "$script" --vars "$tmp/vars-no-dns.yml" --inventory "$tmp/inventory" \
    --log-dir "$tmp/log-no-dns" --yes --teardown-only > "$tmp/out-no-dns" 2>&1
check "teardown-only without DNS state exits 0" 0 "$?"
have_not "teardown-only without state deletes nothing in caller private zone" "$tmp/calls-no-dns" \
  'change-resource-record-sets --hosted-zone-id ZCALLER'
have_not "teardown-only without state deletes nothing in caller public zone" "$tmp/calls-no-dns" \
  'change-resource-record-sets --hosted-zone-id ZPUBLIC'

echo "== failed public purge preserves the LB stack and ownership state"
write_vars fail-public External eip
printf 'aws_private_zone_id: ZCALLER\naws_public_zone_id: ZPUBLIC\n' >> "$tmp/vars-fail-public.yml"
mkdir -p "$tmp/mirror/fail-public"
printf 'ZPUBLIC\tapi.fail-public.example.com\n' > "$tmp/mirror/fail-public/.install-test-dns"
: > "$tmp/calls-fail-public"
: > "$tmp/teardown-fail-public"
NONE_CALLS="$tmp/calls-fail-public" NONE_PUBLIC_MODE=eip NONE_ZONE_MODE=found \
  NONE_RECORD_DOMAIN=fail-public.example.com NONE_TEARDOWN_MARKER="$tmp/teardown-fail-public" \
  NONE_FAIL_PUBLIC_DELETE=yes timeout 60 bash "$script" --vars "$tmp/vars-fail-public.yml" \
    --inventory "$tmp/inventory" --log-dir "$tmp/log-fail-public" --yes --teardown-only \
    > "$tmp/out-fail-public" 2>&1
fail_public_rc=$?
if [ "$fail_public_rc" -ne 0 ]; then echo "PASS failed public purge exits non-zero"
else echo "FAIL failed public purge exits zero"; fails=$((fails + 1)); fi
have "failed public purge warns that EIPs remain allocated" "$tmp/out-fail-public" \
  "keeping HAProxy stack fail-public-lb so its EIPs are not released"
have "failed public purge prints the record requiring cleanup" "$tmp/out-fail-public" \
  $'ZPUBLIC\tapi.fail-public.example.com'
have_not "failed public purge does not delete the LB stack" "$tmp/calls-fail-public" \
  'cloudformation delete-stack --stack-name fail-public-lb'
if [ -f "$tmp/mirror/fail-public/.install-test-dns" ]; then
  echo "PASS failed public purge preserves the DNS state file for retry"
else
  echo "FAIL failed public purge removed the DNS state file"
  fails=$((fails + 1))
fi

echo "== inventory without helper_node/httpd_server groups"
printf '[local]\nlocalhost ansible_connection=local\n' > "$tmp/inventory-nogroups"
NONE_CALLS=$tmp/calls-nogroups timeout 60 bash "$script" --vars "$tmp/vars-dry-internal.yml" \
  --inventory "$tmp/inventory-nogroups" --log-dir "$tmp/log-nogroups" --yes > "$tmp/out-nogroups" 2>&1
check "live run with no helper_node/httpd_server hosts exits 2" 2 "$?"
have "the inventory failure names both groups" "$tmp/out-nogroups" "no hosts in: helper_node httpd_server"
if [ -s "$tmp/calls-nogroups" ]; then
  echo "FAIL the inventory failure happened after external calls"; fails=$((fails + 1))
else
  echo "PASS the inventory failure happens before any external call"
fi
timeout 60 bash "$script" --vars "$tmp/vars-dry-internal.yml" --inventory "$tmp/inventory-nogroups" \
  --log-dir "$tmp/log-nogroups-dry" --stop-after vpc > "$tmp/out-nogroups-dry" 2>&1
check "dry run with no helper_node/httpd_server hosts still exits 0" 0 "$?"
have "the dry run warns about the inventory" "$tmp/out-nogroups-dry" "WARN inventory"

echo
echo "failures: $fails"
exit "$fails"
