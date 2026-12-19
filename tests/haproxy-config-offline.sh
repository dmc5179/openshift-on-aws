#!/usr/bin/env bash
# Render and inspect the platform-none HAProxy configuration. No podman or AWS calls.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
role=$repo/playbooks/roles/haproxy_lb
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0

mkdir -p "$work/ansible-local" "$work/ansible-remote"
export ANSIBLE_LOCAL_TEMP="$work/ansible-local" ANSIBLE_REMOTE_TEMP="$work/ansible-remote"

pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; failures=$((failures + 1)); }

check_count() { # description expected regex file
  local description=$1 expected=$2 regex=$3 file=$4 actual
  actual=$(rg -c "$regex" "$file" || true)
  if [ "$actual" = "$expected" ]; then
    pass "$description"
  else
    fail "$description (expected $expected, got $actual)"
  fi
}

check_present() { # description regex file
  if rg -q "$2" "$3"; then pass "$1"; else fail "$1"; fi
}

check_absent() { # description regex file
  if rg -q "$2" "$3"; then fail "$1"; else pass "$1"; fi
}

cat >"$work/render.yml" <<EOF
---
- hosts: localhost
  connection: local
  gather_facts: false
  vars_files:
    - $role/defaults/main.yml
  tasks:
    - ansible.builtin.template:
        src: $role/templates/haproxy.cfg.j2
        dest: "{{ output }}"
EOF

render() { # state output worker JSON list
  (cd "$repo/playbooks" && ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, \
    "$work/render.yml" -e "output=$2" -e "haproxy_bootstrap=$1" \
    -e 'haproxy_bootstrap_ip=10.0.1.10' \
    -e '{"haproxy_master_ips":["10.0.2.10","10.0.2.11","10.0.2.12"]}' \
    -e "{\"haproxy_worker_ips\":$3}") >"$work/render.log" 2>&1
}

render present "$work/present.cfg" '["10.0.3.10","10.0.3.11"]' || {
  tail -n 20 "$work/render.log"
  exit 1
}
render absent "$work/absent.cfg" '["10.0.3.10","10.0.3.11","10.0.3.12"]' || {
  tail -n 20 "$work/render.log"
  exit 1
}

for config in "$work/present.cfg" "$work/absent.cfg"; do
  check_count "$(basename "$config"): four listeners" 4 '^listen ' "$config"
  check_count "$(basename "$config"): TCP defaults and four TCP listeners" 5 '^    mode tcp$' "$config"
  check_count "$(basename "$config"): API ready check" 1 '^    option httpchk GET /readyz HTTP/1\.0$' "$config"
  check_count "$(basename "$config"): MCS health check" 1 '^    option httpchk GET /healthz HTTP/1\.0$' "$config"
  check_count "$(basename "$config"): ingress ready checks" 2 '^    option httpchk GET /healthz/ready HTTP/1\.0$' "$config"
  check_count "$(basename "$config"): API/MCS check timeout" 2 '^    timeout check 10s$' "$config"
  check_count "$(basename "$config"): ingress check timeout" 2 '^    timeout check 5s$' "$config"
  check_count "$(basename "$config"): source-balanced ingress" 2 '^    balance source$' "$config"
  check_count "$(basename "$config"): one-hour client timeout" 1 '^    timeout client 1h$' "$config"
  check_count "$(basename "$config"): one-hour server timeout" 1 '^    timeout server 1h$' "$config"
  check_count "$(basename "$config"): one-hour tunnel timeout" 1 '^    timeout tunnel 1h$' "$config"
  check_absent "$(basename "$config"): no non-local stats listener" '^listen .*stats|^    bind .*8404' "$config"
done

check_count "present: bootstrap on API and MCS only" 2 '^    server bootstrap ' "$work/present.cfg"
check_count "present: three masters on API and MCS" 6 '^    server master[0-2] ' "$work/present.cfg"
check_count "present: two workers on both ingress listeners" 4 '^    server worker[0-1] ' "$work/present.cfg"
check_count "present: HTTPS checks for API/MCS servers" 8 'check check-ssl verify none inter 10s rise 2 fall 2$' "$work/present.cfg"
check_count "present: ingress checks use port 1936" 4 'check port 1936 inter 10s rise 2 fall 2$' "$work/present.cfg"
check_absent "present: bootstrap is not an ingress backend" '^    server bootstrap .*:(80|443) ' "$work/present.cfg"

check_absent "absent: bootstrap removed" '^    server bootstrap ' "$work/absent.cfg"
check_count "absent: three masters on API and MCS" 6 '^    server master[0-2] ' "$work/absent.cfg"
check_count "absent: three workers on both ingress listeners" 6 '^    server worker[0-2] ' "$work/absent.cfg"
check_count "absent: HTTPS checks for API/MCS servers" 6 'check check-ssl verify none inter 10s rise 2 fall 2$' "$work/absent.cfg"
check_count "absent: ingress checks use port 1936" 6 'check port 1936 inter 10s rise 2 fall 2$' "$work/absent.cfg"

if (cd "$repo/playbooks" && ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, \
  haproxy_config.yaml -e cf_load_balancer_mode=nlb) >"$work/nlb.log" 2>&1; then
  check_present "nlb mode reports that no configuration changed" 'no configuration was changed' "$work/nlb.log"
  check_absent "nlb mode has no changed tasks" 'changed=[1-9]' "$work/nlb.log"
else
  tail -n 20 "$work/nlb.log"
  fail "nlb mode exits successfully"
fi

if (cd "$repo/playbooks" && ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, \
  haproxy_config.yaml -e cf_load_balancer_mode=none \
  -e '{"lb_private_ips":["10.0.1.20","10.0.1.21"],
       "bootstrap_private_ip":"10.0.2.9",
       "master_private_ips":["10.0.2.10","10.0.2.11"],
       "worker_private_ips":["10.0.3.10","10.0.3.11"],"worker_count":2}') \
  >"$work/missing.log" 2>&1; then
  fail "missing required fixed IP fails"
else
  check_present "missing required fixed IP has a clear error" 'Fixed-IP lists must contain exactly' "$work/missing.log"
fi

echo "failures: $failures"
exit "$failures"
