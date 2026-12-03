
#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

# ==========================================
# Configuration
# ==========================================

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

KUBESPRAY_DIR="$PROJECT_DIR/source"
VENV_DIR="$KUBESPRAY_DIR/.venv"

INVENTORY="$KUBESPRAY_DIR/inventory/mycluster/inventory.ini"
PLAYBOOK="$KUBESPRAY_DIR/cluster.yml"

LOG_DIR="$PROJECT_DIR/logs"

mkdir -p "$LOG_DIR"

LOG=$(mktemp "$LOG_DIR/kubespray-deploy.XXXXXX.log")

START_TIME=$(date +%s)

# ==========================================
# Helper Functions
# ==========================================

section() {
    printf '\n==========================================\n'
    printf '%s\n' "$*"
    printf '==========================================\n'
}

info() {
    echo "[INFO] $*" | tee -a "$LOG"
}

success() {
    echo "[OK] $*" | tee -a "$LOG"
}

error() {
    echo "[ERROR] $*" | tee -a "$LOG" >&2
}

check() {
    local NAME="$1"
    shift

    info "$NAME"

    if "$@" 2>&1 | tee -a "$LOG"; then

        success "$NAME"

    else

        error "$NAME failed."
        error "Review log: $LOG"

        exit 1

    fi
}

show_duration() {
    local END_TIME
    local DURATION

    END_TIME=$(date +%s)
    DURATION=$((END_TIME - START_TIME))

    printf 'Duration: %02dh %02dm %02ds\n' \
        "$((DURATION / 3600))" \
        "$((DURATION % 3600 / 60))" \
        "$((DURATION % 60))"
}

section "KUBESPRAY CLUSTER DEPLOYMENT"

# ==========================================
# Step 1 - Check Required Files
# ==========================================

section "STEP 1 - CHECK REQUIRED FILES"

if [[ ! -f "$VENV_DIR/bin/activate" ]]; then

    error "Python virtual environment not found."
    exit 1

fi

if [[ ! -f "$INVENTORY" ]]; then

    error "Kubespray inventory not found."
    exit 1

fi

if [[ ! -f "$PLAYBOOK" ]]; then

    error "Kubespray cluster.yml not found."
    exit 1

fi

success "All required files are available."

# ==========================================
# Step 2 - Activate Environment
# ==========================================

section "STEP 2 - ACTIVATE ENVIRONMENT"

source "$VENV_DIR/bin/activate"

cd "$KUBESPRAY_DIR"

for TOOL in python ansible ansible-inventory ansible-playbook git; do

    if ! command -v "$TOOL" >/dev/null 2>&1; then

        error "$TOOL is not installed."
        exit 1

    fi

done

KUBESPRAY_VERSION=$(git describe --tags --always)

echo "Kubespray : $KUBESPRAY_VERSION"
echo "Python    : $(python --version)"

ansible --version | sed -n '1p'

success "Python virtual environment activated."

# ==========================================
# Step 3 - Validate Inventory
# ==========================================

section "STEP 3 - VALIDATE INVENTORY"

check "Inventory validation" \
    ansible-inventory \
    -i "$INVENTORY" \
    --graph

check "Expected cluster topology" \
    python -c '
import json
import subprocess
import sys

inventory = sys.argv[1]

data = json.loads(
    subprocess.check_output(
        ["ansible-inventory", "-i", inventory, "--list"],
        text=True
    )
)

def hosts(group, visited=None):
    visited = set() if visited is None else visited

    if group in visited:
        return set()

    visited.add(group)
    item = data.get(group, {})
    result = set(item.get("hosts", []))

    for child in item.get("children", []):
        result.update(hosts(child, visited))

    return result

expected = {
    "kube_control_plane": {"master-01"},
    "etcd": {"master-01"},
    "kube_node": {"worker-01", "worker-02"}
}

for group, required in expected.items():
    actual = hosts(group)

    print(f"{group}: {sorted(actual)}")

    if actual != required:
        sys.exit(f"Unexpected hosts in {group}")

all_expected = {
    "master-01",
    "worker-01",
    "worker-02"
}

if hosts("all") != all_expected:
    sys.exit("Unexpected hosts in inventory")

print("Cluster topology is valid.")
' "$INVENTORY"

# ==========================================
# Step 4 - Test Connectivity
# ==========================================

section "STEP 4 - TEST CONNECTIVITY"

check "Ansible connectivity" \
    ansible all \
    -i "$INVENTORY" \
    -m ping

# ==========================================
# Step 5 - Test sudo Permission
# ==========================================

section "STEP 5 - TEST SUDO PERMISSION"

check "Passwordless sudo" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "sudo -n true"

# ==========================================
# Step 6 - Check Playbook Syntax
# ==========================================

section "STEP 6 - CHECK PLAYBOOK SYNTAX"

check "Kubespray playbook syntax" \
    ansible-playbook \
    -i "$INVENTORY" \
    "$PLAYBOOK" \
    --syntax-check

# ==========================================
# Step 7 - Deployment Confirmation
# ==========================================

section "STEP 7 - DEPLOYMENT CONFIRMATION"

echo ""
echo "Kubernetes Cluster Configuration"
echo "------------------------------------------"
echo "Kubespray    : $KUBESPRAY_VERSION"
echo "Control Plane: master-01"
echo "etcd         : master-01"
echo "Worker Nodes : worker-01, worker-02"
echo "Inventory    : $INVENTORY"
echo "Playbook     : $PLAYBOOK"
echo "Log File     : $LOG"
echo "------------------------------------------"
echo ""
echo "This operation will install Kubernetes"
echo "and configure all three cluster nodes."
echo ""

read -r -p "Continue deployment? (yes/no): " CONFIRM

if [[ "$CONFIRM" != "yes" ]]; then

    info "Deployment cancelled."
    exit 0

fi

# ==========================================
# Step 8 - Deploy Kubernetes Cluster
# ==========================================

section "STEP 8 - DEPLOY KUBERNETES CLUSTER"

info "Starting Kubernetes deployment..."
info "Please do not interrupt the deployment."

export ANSIBLE_FORCE_COLOR=1

if ansible-playbook \
    -i "$INVENTORY" \
    --become \
    "$PLAYBOOK" \
    2>&1 | tee -a "$LOG"; then

    success "Kubespray deployment completed."

else

    section "KUBERNETES DEPLOYMENT FAILED"

    error "Kubespray returned a deployment error."

    show_duration

    echo "Log File: $LOG"
    echo "Review the failed task before retrying."

    exit 1

fi

# ==========================================
# Step 9 - Verify Kubernetes Nodes
# ==========================================

section "STEP 9 - VERIFY KUBERNETES NODES"

check "Kubernetes API and node registration" \
    ansible kube_control_plane \
    -i "$INVENTORY" \
    --become \
    -m command \
    -a "kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes -o wide"

check "Wait for Kubernetes nodes to become Ready" \
    ansible kube_control_plane \
    -i "$INVENTORY" \
    --become \
    -m command \
    -a "kubectl --kubeconfig=/etc/kubernetes/admin.conf wait --for=condition=Ready nodes --all --timeout=300s"

check "Verify expected Kubernetes nodes" \
    ansible kube_control_plane \
    -i "$INVENTORY" \
    --become \
    -m shell \
    -a 'set -e
actual=$(kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes -o name | sort)
expected=$(printf "%s\n" node/master-01 node/worker-01 node/worker-02)
printf "%s\n" "$actual"
test "$actual" = "$expected"'

# ==========================================
# Step 10 - Check System Pods
# ==========================================

section "STEP 10 - CHECK SYSTEM PODS"

check "List Kubernetes system pods" \
    ansible kube_control_plane \
    -i "$INVENTORY" \
    --become \
    -m command \
    -a "kubectl --kubeconfig=/etc/kubernetes/admin.conf get pods -A -o wide"

# ==========================================
# Final Summary
# ==========================================

section "KUBERNETES DEPLOYMENT SUMMARY"

{
    echo "Deployment    : SUCCESS"
    echo "Kubespray     : $KUBESPRAY_VERSION"
    echo "Control Plane : master-01"
    echo "etcd          : master-01"
    echo "Worker Nodes  : worker-01, worker-02"
    echo "Total Nodes   : 3"
    echo "Node Status   : Ready"

    show_duration

    echo "Log File      : $LOG"

} | tee -a "$LOG"

section "KUBERNETES DEPLOYMENT COMPLETED"

success "All three Kubernetes nodes are registered and Ready."

echo ""
echo "Ready for Part 9 - Verify Kubernetes Cluster."
echo ""
echo "Access the control plane:"
echo "  ssh master-01"
echo ""
echo "Check Kubernetes nodes:"
echo "  sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes"
echo ""

exit 0
