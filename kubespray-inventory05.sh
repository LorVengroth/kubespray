
#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

# ==========================================
# Configuration
# ==========================================

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TF_DIR="$PROJECT_DIR/terraform"
KUBESPRAY_DIR="$PROJECT_DIR/source"

SAMPLE_DIR="$KUBESPRAY_DIR/inventory/sample"
INVENTORY_DIR="$KUBESPRAY_DIR/inventory/mycluster"
INVENTORY_FILE="$INVENTORY_DIR/inventory.ini"

VENV_DIR="$KUBESPRAY_DIR/.venv"

SSH_USER="ubuntu"
SSH_KEY="$HOME/.ssh/lorvengroth_gcpkey"

LOG=$(mktemp /tmp/kubespray-inventory.XXXXXX)
WORK_DIR=$(mktemp -d)

# ==========================================
# Helper Functions
# ==========================================

trap 'printf "\n[ERROR] Inventory configuration failed.\nLog: %s\n" "$LOG" >&2; tail -n 20 "$LOG" >&2' ERR

trap 'rm -rf "$WORK_DIR"' EXIT

section() {
    printf '\n==========================================\n'
    printf '%s\n' "$*"
    printf '==========================================\n'
}

ok() {
    printf '[OK] %s\n' "$*"
}

fail() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}

section "KUBESPRAY INVENTORY CONFIGURATION"

# ==========================================
# Step 1 - Check Required Tools
# ==========================================

section "STEP 1 - CHECK REQUIRED TOOLS"

for TOOL in terraform git python3; do

    command -v "$TOOL" >/dev/null 2>&1 \
        || fail "$TOOL is not installed."

    ok "$TOOL is available."

done

# ==========================================
# Step 2 - Check Kubespray Installation
# ==========================================

section "STEP 2 - CHECK KUBESPRAY INSTALLATION"

[[ -d "$KUBESPRAY_DIR" ]] \
    || fail "Kubespray directory not found."

[[ -f "$VENV_DIR/bin/activate" ]] \
    || fail "Python virtual environment not found."

[[ -f "$SAMPLE_DIR/inventory.ini" ]] \
    || fail "Sample inventory not found."

[[ -d "$SAMPLE_DIR/group_vars" ]] \
    || fail "Sample group_vars not found."

[[ -f "$KUBESPRAY_DIR/cluster.yml" ]] \
    || fail "Kubespray cluster.yml not found."

VERSION=$(git -C "$KUBESPRAY_DIR" describe --tags --always)

ok "Kubespray version: $VERSION"
ok "Sample inventory is available."

# ==========================================
# Step 3 - Activate Virtual Environment
# ==========================================

section "STEP 3 - ACTIVATE VIRTUAL ENVIRONMENT"

source "$VENV_DIR/bin/activate"

[[ -x "$VENV_DIR/bin/ansible-inventory" ]] \
    || fail "ansible-inventory not found in virtual environment."

ok "Virtual environment activated."

python --version
ansible --version | sed -n '1p'

# ==========================================
# Step 4 - Check SSH Private Key
# ==========================================

section "STEP 4 - CHECK SSH PRIVATE KEY"

[[ -s "$SSH_KEY" ]] \
    || fail "SSH private key not found: $SSH_KEY"

chmod 600 "$SSH_KEY"

ok "SSH private key is ready."

echo "SSH User: $SSH_USER"
echo "SSH Key : $SSH_KEY"

# ==========================================
# Step 5 - Read Terraform Outputs
# ==========================================

section "STEP 5 - READ TERRAFORM OUTPUTS"

terraform -chdir="$TF_DIR" \
    output -json node_details > "$WORK_DIR/nodes.json"

python3 - "$WORK_DIR/nodes.json" <<'PYTHON'
import json
import sys
import ipaddress

with open(sys.argv[1]) as file:
    nodes = json.load(file)

required = ["master-01", "worker-01", "worker-02"]

if set(nodes) != set(required):
    sys.exit("Expected exactly master-01, worker-01 and worker-02.")

print("{:<15} {:<15} {:<18} {:<18}".format(
    "NODE", "MACHINE TYPE", "PUBLIC IP", "PRIVATE IP"
))

print("-" * 70)

for name in required:
    node = nodes[name]

    public_ip = ipaddress.IPv4Address(node["public_ip"])
    private_ip = ipaddress.IPv4Address(node["private_ip"])

    print("{:<15} {:<15} {:<18} {:<18}".format(
        name,
        node["machine_type"],
        str(public_ip),
        str(private_ip)
    ))

print("-" * 70)
print("Total nodes:", len(nodes))
PYTHON

ok "Terraform node information loaded."

# ==========================================
# Step 6 - Prepare Custom Inventory
# ==========================================

section "STEP 6 - PREPARE CUSTOM INVENTORY"

if [[ ! -d "$INVENTORY_DIR" ]]; then

    mkdir -p "$INVENTORY_DIR"

    cp -a "$SAMPLE_DIR/." "$INVENTORY_DIR/"

    ok "Default inventory copied successfully."

else

    ok "Existing custom inventory found."
    ok "Preserving existing group_vars configuration."

fi

if [[ ! -d "$INVENTORY_DIR/group_vars" ]]; then

    cp -a "$SAMPLE_DIR/group_vars" "$INVENTORY_DIR/"

    ok "Missing group_vars restored from sample."

fi

# ==========================================
# Step 7 - Generate Inventory File
# ==========================================

section "STEP 7 - GENERATE INVENTORY FILE"

python3 - \
    "$WORK_DIR/nodes.json" \
    "$WORK_DIR/inventory.ini" \
    "$SSH_USER" \
    "$SSH_KEY" <<'PYTHON'
import json
import sys
import shlex
import ipaddress

json_file = sys.argv[1]
inventory_file = sys.argv[2]
ssh_user = sys.argv[3]
ssh_key = sys.argv[4]

with open(json_file) as file:
    nodes = json.load(file)

lines = [
    "# Automatically generated by kubespray-inventory.sh",
    "",
    "[all]"
]

for name in ["master-01", "worker-01", "worker-02"]:

    node = nodes[name]

    public_ip = str(ipaddress.IPv4Address(node["public_ip"]))
    private_ip = str(ipaddress.IPv4Address(node["private_ip"]))

    lines.append(
        f"{name} "
        f"ansible_host={public_ip} "
        f"ip={private_ip} "
        f"access_ip={private_ip}"
    )

lines.extend([
    "",
    "[all:vars]",
    f"ansible_user={ssh_user}",
    f"ansible_ssh_private_key_file={shlex.quote(ssh_key)}",
    "",
    "[kube_control_plane]",
    "master-01",
    "",
    "[etcd]",
    "master-01",
    "",
    "[kube_node]",
    "worker-01",
    "worker-02",
    "",
    "[k8s_cluster:children]",
    "kube_control_plane",
    "kube_node",
    ""
])

with open(inventory_file, "w") as file:
    file.write("\n".join(lines))
PYTHON

ok "New inventory generated."

# ==========================================
# Step 8 - Backup and Install Inventory
# ==========================================

section "STEP 8 - INSTALL CUSTOM INVENTORY"

if [[ -f "$INVENTORY_FILE" ]]; then

    BACKUP=$(mktemp "$WORK_DIR/inventory-backup.XXXXXX")

    cp -p "$INVENTORY_FILE" "$BACKUP"

    mkdir -p "$PROJECT_DIR/backups"

    BACKUP_FILE=$(mktemp \
        "$PROJECT_DIR/backups/inventory.XXXXXX")

    cp -p "$BACKUP" "$BACKUP_FILE"

    ok "Previous inventory backed up: $BACKUP_FILE"

fi

install -m 600 \
    "$WORK_DIR/inventory.ini" \
    "$INVENTORY_FILE"

ok "Custom inventory installed successfully."

# ==========================================
# Step 9 - Display Inventory
# ==========================================

section "STEP 9 - DISPLAY GENERATED INVENTORY"

cat "$INVENTORY_FILE"

# ==========================================
# Step 10 - Validate Ansible Inventory
# ==========================================

section "STEP 10 - VALIDATE ANSIBLE INVENTORY"

cd "$KUBESPRAY_DIR"

ansible-inventory \
    -i "$INVENTORY_FILE" \
    --list > "$WORK_DIR/parsed-inventory.json" 2>>"$LOG"

python3 - "$WORK_DIR/parsed-inventory.json" <<'PYTHON'
import json
import sys

with open(sys.argv[1]) as file:
    inventory = json.load(file)

expected = {
    "kube_control_plane": {"master-01"},
    "etcd": {"master-01"},
    "kube_node": {"worker-01", "worker-02"}
}

for group, required_hosts in expected.items():

    actual_hosts = set(
        inventory.get(group, {}).get("hosts", [])
    )

    if actual_hosts != required_hosts:
        sys.exit(f"Invalid inventory group: {group}")

    print(f"[OK] {group}: {', '.join(sorted(actual_hosts))}")

children = set(
    inventory.get("k8s_cluster", {}).get("children", [])
)

if not {"kube_control_plane", "kube_node"} <= children:
    sys.exit("Invalid k8s_cluster group.")

print("[OK] All inventory groups are valid.")
PYTHON

ansible-inventory \
    -i "$INVENTORY_FILE" \
    --graph

ok "Ansible inventory validation passed."

# ==========================================
# Final Summary
# ==========================================

section "INVENTORY CONFIGURATION SUMMARY"

echo "Kubespray Version : $VERSION"
echo "Inventory Name    : mycluster"
echo "Inventory File    : $INVENTORY_FILE"
echo "Control Plane     : master-01"
echo "etcd Node         : master-01"
echo "Worker Nodes      : worker-01, worker-02"
echo "Total Nodes       : 3"
echo "SSH User          : $SSH_USER"
echo "SSH Key           : $SSH_KEY"
echo "Log File          : $LOG"

echo ""

ok "Inventory generated successfully."
ok "Default group_vars are available."
ok "Control plane group configured."
ok "Worker group configured."
ok "etcd group configured."
ok "Inventory validation completed."

section "KUBESPRAY INVENTORY CONFIGURATION COMPLETED"

echo "Ready for Part 7 - Pre-deployment Testing."
echo ""
