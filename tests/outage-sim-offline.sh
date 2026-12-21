#!/usr/bin/env bash
# Offline stateful test for outage-sim.sh. Stub aws/oc/curl commands provide canned answers;
# no credentials or network are used.
set -uo pipefail

unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE AWS_CA_BUNDLE

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stub=$work/stub
log=$work/calls.log
aws_state=$work/aws-state.tsv
fails=0
mkdir -p "$stub" "$work/kube/auth"
: >"$work/kube/auth/kubeconfig"

check() {
  if [ "$2" = "$3" ]; then echo "PASS $1"
  else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

cat >"$stub/aws" <<'EOF'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >>"$STUB_LOG"

arg_after() {
  local want=$1 previous="" item
  shift
  for item in "$@"; do
    [ "$previous" = "$want" ] && { printf '%s' "$item"; return; }
    previous=$item
  done
}

case " $* " in
  *" cloudformation describe-stacks "*)
    stack=$(arg_after --stack-name "$@")
    if [[ $stack == *-lb ]]; then
      printf '%s\n' '{"Stacks":[{"StackName":"t14-lb","Outputs":[{"OutputKey":"Lb0PublicIp","OutputValue":"198.51.100.10"},{"OutputKey":"Lb1PublicIp","OutputValue":"198.51.100.11"}]}]}'
    else
      printf '%s\n' '{"Stacks":[{"StackName":"t14-vpc","Outputs":[{"OutputKey":"VpcId","OutputValue":"vpc-stack1"},{"OutputKey":"VpcCidr","OutputValue":"10.0.0.0/16"},{"OutputKey":"PublicSubnetIds","OutputValue":"subnet-public1"},{"OutputKey":"PrivateSubnetIds","OutputValue":"subnet-private1"}]}]}'
    fi
    ;;
  *" ec2 describe-subnets "*)
    if [ -e "$STUB_MISMATCH" ]; then other=vpc-other; else other=vpc-stack1; fi
    printf '{"Subnets":[{"SubnetId":"subnet-public1","VpcId":"%s"},{"SubnetId":"subnet-private1","VpcId":"vpc-stack1"}]}\n' "$other"
    ;;
  *" ec2 describe-network-acls "*)
    filter=$(arg_after --filters "$@")
    sid=${filter##*Values=}
    row=$(awk -v sid="$sid" '$1 == sid {print; exit}' "$STUB_STATE")
    read -r _ assoc nacl <<<"$row"
    printf '{"NetworkAcls":[{"NetworkAclId":"%s","VpcId":"vpc-stack1","Associations":[{"NetworkAclAssociationId":"%s","SubnetId":"%s"}]}]}\n' "$nacl" "$assoc" "$sid"
    ;;
  *" ec2 create-network-acl "*)
    printf '%s\n' '{"NetworkAcl":{"NetworkAclId":"acl-outage1","OwnerId":"123456789012"}}' # gitleaks:allow (stub account, not a secret)
    ;;
  *" ec2 create-tags "*)
    echo 'tagged by account 123456789012' # gitleaks:allow (stub account, masking fixture)
    ;;
  *" ec2 create-network-acl-entry "*) : ;;
  *" ec2 replace-network-acl-association "*)
    old=$(arg_after --association-id "$@")
    target=$(arg_after --network-acl-id "$@")
    row=$(awk -v old="$old" '$2 == old {print; exit}' "$STUB_STATE")
    [ -n "$row" ] || { echo "stub: unknown association $old" >&2; exit 44; }
    read -r sid _ _ <<<"$row"
    suffix=${sid#subnet-}
    if [ "$target" = acl-outage1 ]; then new=aclassoc-cut${suffix%1}1; else new=aclassoc-restored${suffix%1}1; fi
    awk -v sid="$sid" -v assoc="$new" -v nacl="$target" \
      'BEGIN{OFS="\t"} $1 == sid {$2=assoc; $3=nacl} {print}' "$STUB_STATE" >"$STUB_STATE.tmp"
    mv "$STUB_STATE.tmp" "$STUB_STATE"
    printf '{"NewAssociationId":"%s"}\n' "$new"
    ;;
  *" ec2 delete-network-acl "*)
    acl=$(arg_after --network-acl-id "$@")
    printf '%s\n' "$acl" >"$STUB_DELETED"
    ;;
  *) echo "stub aws: unhandled call: $*" >&2; exit 42 ;;
esac
EOF

cat >"$stub/oc" <<'EOF'
#!/usr/bin/env bash
printf 'oc %s\n' "$*" >>"$STUB_LOG"
case " $* " in
  *" config view "*) echo 'https://api.cluster.example:6443' ;;
  *" get route console "*) echo 'console-openshift-console.apps.cluster.example' ;;
  *" adm release info --image-for=pod "*) echo 'quay.io/openshift-release-dev/ocp-v4.0-art-dev@sha256:stubpod' ;;
  *" get nodes -l "*) echo 'worker-0' ;;
  *" wait "*outage-quay*) echo 'timed out waiting for the condition' >&2; exit 1 ;;
  *" get co "*) echo 'authentication 4.22 True False False' ;;
  *" get nodes -o wide "*) echo 'worker-0 Ready worker' ;;
  *" run "*) echo 'pod created' ;;
  *" wait "*) echo 'condition met' ;;
  *" delete pod "*) echo 'pod deleted' ;;
  *" get pod "*) echo 'ImagePullBackOff' ;;
  *" describe pod "*) echo 'Failed to pull image' ;;
  *" debug "*" getent "*) echo '10.0.0.10 STREAM api-int.cluster.example' ;;
  *" debug "*" chronyc "*) echo '^* 169.254.169.123 3 6 377' ;;
  *) echo "stub oc: unhandled call: $*" >&2; exit 43 ;;
esac
EOF

cat >"$stub/curl" <<'EOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >>"$STUB_LOG"
case " $* " in *readyz*) echo ok ;; *) echo 'HTTP/2 200' ;; esac
EOF
chmod +x "$stub/aws" "$stub/oc" "$stub/curl"

reset_aws() {
  printf 'subnet-public1\taclassoc-original-public\tacl-original-public\nsubnet-private1\taclassoc-original-private\tacl-original-private\n' >"$aws_state"
  : >"$log"
  rm -f "$work/mismatch" "$work/deleted"
}

run_sim() {
  local state_dir=$1
  shift
  out=$(STUB_LOG="$log" STUB_STATE="$aws_state" STUB_MISMATCH="$work/mismatch" \
    STUB_DELETED="$work/deleted" PATH="$stub:$PATH" KUBECONFIG="$work/kube/auth/kubeconfig" \
    "$here/outage-sim.sh" --infra-id t14 --region us-east-2 --onprem-cidr 203.0.113.7/32 \
      --state-dir "$state_dir" "$@" 2>&1)
  rc=$?
}

mutations() { rg -c 'aws ec2 (create-|replace-|delete-)' "$log" 2>/dev/null || echo 0; }

echo "== plan is read-only"
reset_aws
run_sim "$work/plan" plan --yes
check "plan exits 0" 0 "$rc"
check "plan makes no mutating calls" 0 "$(mutations)"
check "plan reads exact VPC stack" 1 "$(rg -c 'cloudformation describe-stacks --stack-name t14-vpc' "$log")"
check "plan prints both exact associations" 2 "$(rg -c 'association aclassoc-original-' <<<"$out")"

echo "== dry cut and restore make no calls"
reset_aws
run_sim "$work/dry" cut
check "dry cut exits 0" 0 "$rc"
check "dry cut makes zero AWS calls" 0 "$(wc -l <"$log")"
check "dry cut writes no state" no "$([ -e "$work/dry/state.json" ] && echo yes || echo no)"
run_sim "$work/dry" restore
check "dry restore exits 0" 0 "$rc"
check "dry restore makes zero AWS calls" 0 "$(wc -l <"$log")"

echo "== live cut creates one NACL and replaces only recorded associations"
reset_aws
run_sim "$work/live" cut --yes
check "cut exits 0" 0 "$rc"
check "one NACL created" 1 "$(rg -c 'aws ec2 create-network-acl --vpc-id' "$log")"
check "four allow entries" 4 "$(rg -c 'aws ec2 create-network-acl-entry' "$log")"
check "two associations replaced" 2 "$(rg -c 'aws ec2 replace-network-acl-association' "$log")"
check "only original associations replaced" 2 \
  "$(rg 'replace-network-acl-association' "$log" | rg -c 'aclassoc-original-(public|private)')"
check "created.txt records only the created NACL" $'network-acl\tacl-outage1' "$(cat "$work/live/created.txt")"
check "state records two original associations" 2 "$(jq '[.subnets[].original_association_id] | length' "$work/live/state.json")"
check "account number is masked" 0 "$(rg '123456789012' <<<"$out" | wc -l)" # gitleaks:allow (stub assertion)
check "mask marker appears" yes "$(rg -q '<acct>' <<<"$out" && echo yes || echo no)"

echo "== restore reinstates originals and deletes only created NACL"
: >"$log"
run_sim "$work/live" restore --yes
check "restore exits 0" 0 "$rc"
check "two outage associations restored" 2 \
  "$(rg 'replace-network-acl-association' "$log" | rg -c 'aclassoc-cut(public|private)1')"
check "public original NACL restored" acl-original-public "$(awk '$1=="subnet-public1" {print $3}' "$aws_state")"
check "private original NACL restored" acl-original-private "$(awk '$1=="subnet-private1" {print $3}' "$aws_state")"
check "only created NACL deleted" acl-outage1 "$(cat "$work/deleted")"
check "one delete-network-acl call" 1 "$(rg -c 'delete-network-acl' "$log")"
: >"$log"
run_sim "$work/live" restore --yes
check "second restore is idempotent" 0 "$rc"
check "second restore makes no delete call" 0 "$(rg 'delete-network-acl' "$log" | wc -l)"

echo "== VPC mismatch is refused before mutation"
reset_aws
touch "$work/mismatch"
run_sim "$work/mismatch-state" cut --yes
check "VPC mismatch exits nonzero" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
check "VPC mismatch explains exact-ID safety" yes "$(rg -q 'exact-ID safety' <<<"$out" && echo yes || echo no)"
check "VPC mismatch makes no mutating call" 0 "$(mutations)"

echo "== observe uses canned oc/curl and writes the checklist"
reset_aws
run_sim "$work/observe" observe --yes
check "observe exits 0" 0 "$rc"
report=$(fd -t f '^observe-.*\.md$' "$work/observe" | head -n 1)
check "one observation report written" 1 "$(fd -t f '^observe-.*\.md$' "$work/observe" | wc -l)"
check "report has both EIP readyz checks" 2 "$(rg -c '^## API readyz through LB [01] EIP' "$report")"
check "report uses release pod image lookup" 1 "$(rg -c 'Create pod from release pod image' "$report")"
check "report records expected quay failure" 1 "$(rg -c 'expected nonzero while cut' "$report")"
check "report has api-int DNS and chrony" 2 "$(rg -c '^## (Resolve api-int|Chrony sources)' "$report")"
check "report lists but does not run reboot" 1 "$(rg -c '^oc debug node/worker-0 -- chroot /host systemctl reboot$' "$report")"
check "reboot command was not called" 0 "$(rg 'oc .*systemctl reboot' "$log" | wc -l)"

echo "failures: $fails"
[ "$fails" -eq 0 ] || exit 1
