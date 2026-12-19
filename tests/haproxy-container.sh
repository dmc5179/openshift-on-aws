#!/usr/bin/env bash
# Optional HAProxy syntax/start test using the RHEL 9-compatible UBI 9 package.
# Not run by static.sh; it needs podman and access to the UBI repositories.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
role=$repo/playbooks/roles/haproxy_lb
image=${UBI_IMAGE:-registry.access.redhat.com/ubi9/ubi}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

for tool in ansible-playbook podman; do
  command -v "$tool" >/dev/null || { echo "missing $tool" >&2; exit 2; }
done

mkdir -p "$work/ansible-local" "$work/ansible-remote"
export ANSIBLE_LOCAL_TEMP="$work/ansible-local" ANSIBLE_REMOTE_TEMP="$work/ansible-remote"
cat >"$work/render.yml" <<EOF
---
- hosts: localhost
  connection: local
  gather_facts: false
  vars_files:
    - $role/defaults/main.yml
  vars:
    haproxy_bootstrap_ip: 10.0.1.10
    haproxy_master_ips: [10.0.2.10, 10.0.2.11, 10.0.2.12]
    haproxy_worker_ips: [10.0.3.10, 10.0.3.11, 10.0.3.12]
  tasks:
    - ansible.builtin.template:
        src: $role/templates/haproxy.cfg.j2
        dest: "{{ output }}"
EOF

for state in present absent; do
  (cd "$repo/playbooks" && ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, \
    "$work/render.yml" -e "output=$work/$state.cfg" -e "haproxy_bootstrap=$state") >/dev/null
done

cat >"$work/check.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
dnf -q -y install haproxy >/dev/null
rpm -q haproxy
haproxy -c -f /work/present.cfg
haproxy -c -f /work/absent.cfg
haproxy -D -p /tmp/haproxy.pid -f /work/absent.cfg
trap 'kill "$(cat /tmp/haproxy.pid)" 2>/dev/null || true' EXIT
for port in 6443 22623 80 443; do
  if timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$port"; then
    echo "PASS listening on $port"
  else
    echo "FAIL not listening on $port" >&2
    exit 1
  fi
done
EOF
chmod +x "$work/check.sh"

podman run --rm -v "$work:/work:Z" "$image" /work/check.sh
