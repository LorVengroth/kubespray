
#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

# ==========================================
# Configuration
# ==========================================

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KUBESPRAY_DIR="$PROJECT_DIR/source"

INVENTORY="$KUBESPRAY_DIR/inventory/mycluster/inventory.ini"
VENV_DIR="$KUBESPRAY_DIR/.venv"

REGISTRY_URL="https://registry.k8s.io/v2/pause/manifests/3.10"

LOG=$(mktemp /tmp/kubespray-precheck.XXXXXX)

PASS=0
WARN=0
FAIL=0

NODES=(master-01 worker-01 worker-02)

# ==========================================
# Helper Functions
# ==========================================

section() {
    printf '\n==========================================\n'
    printf '%s\n' "$*"
    printf '==========================================\n'
}

pass() {
    echo "[PASS] $*" | tee -a "$LOG"
    PASS=$((PASS + 1))
}

warn() {
    echo "[WARN] $*" | tee -a "$LOG"
    WARN=$((WARN + 1))
}

fail() {
    echo "[FAIL] $*" | tee -a "$LOG"
    FAIL=$((FAIL + 1))
}

check() {
    local NAME="$1"
    shift

    echo ""
    echo "Checking: $NAME" | tee -a "$LOG"

    if "$@" 2>&1 | tee -a "$LOG"; then
        pass "$NAME"
    else
        fail "$NAME"
    fi
}

section "KUBESPRAY PRE-DEPLOYMENT TESTING"

# ==========================================
# Step 1 - Check Local Environment
# ==========================================

section "STEP 1 - CHECK LOCAL ENVIRONMENT"

if [[ ! -f "$VENV_DIR/bin/activate" ]]; then
    echo "[ERROR] Virtual environment not found."
    exit 1
fi

if [[ ! -f "$INVENTORY" ]]; then
    echo "[ERROR] Inventory file not found."
    exit 1
fi

if [[ ! -f "$KUBESPRAY_DIR/cluster.yml" ]]; then
    echo "[ERROR] Kubespray cluster.yml not found."
    exit 1
fi

source "$VENV_DIR/bin/activate"

cd "$KUBESPRAY_DIR"

for TOOL in python ansible ansible-inventory ansible-playbook; do

    if ! command -v "$TOOL" >/dev/null 2>&1; then
        echo "[ERROR] $TOOL is not available."
        exit 1
    fi

done

echo "Python: $(python --version)"
ansible --version | sed -n '1p'

echo "Inventory: $INVENTORY"
echo "Log File : $LOG"

pass "Local environment is ready"

# ==========================================
# Step 2 - Validate Inventory
# ==========================================

section "STEP 2 - VALIDATE INVENTORY"

check "Ansible inventory" \
    ansible-inventory -i "$INVENTORY" --graph

# ==========================================
# Step 3 - Test Ansible Connectivity
# ==========================================

section "STEP 3 - TEST ANSIBLE CONNECTIVITY"

check "Ansible ping" \
    ansible all \
    -i "$INVENTORY" \
    -m ping

# ==========================================
# Step 4 - Test sudo Permission
# ==========================================

section "STEP 4 - TEST SUDO PERMISSION"

check "Passwordless sudo" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "sudo -n true"

# ==========================================
# Step 5 - Check Operating System
# ==========================================

section "STEP 5 - CHECK OPERATING SYSTEM"

check "Operating system information" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "cat /etc/os-release"

# ==========================================
# Step 6 - Check Python
# ==========================================

section "STEP 6 - CHECK PYTHON"

check "Remote Python version" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "python3 --version"

# ==========================================
# Step 7 - Check CPU
# ==========================================

section "STEP 7 - CHECK CPU"

check "CPU information" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "nproc"

check "Minimum 2 logical CPUs" \
    ansible all \
    -i "$INVENTORY" \
    -m shell \
    -a 'test "$(nproc)" -ge 2'

# ==========================================
# Step 8 - Check RAM
# ==========================================

section "STEP 8 - CHECK MEMORY"

check "Memory information" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "free -h"

# Recommended control plane memory:
# Approximately 4 GB for this learning lab.

echo ""
echo "Checking: Control plane memory" | tee -a "$LOG"

if ansible kube_control_plane \
    -i "$INVENTORY" \
    -m shell \
    -a "awk '/^MemTotal:/ {exit !(\$2 >= 3500000)}' /proc/meminfo" \
    2>&1 | tee -a "$LOG"; then

    pass "Control plane memory recommendation"

else

    warn "Control plane memory is below recommendation or could not be verified"

    echo "[INFO] Recommended machine type: e2-medium"
    echo "[INFO] Recommended RAM: approximately 4 GB"

fi

# ==========================================
# Step 9 - Check Disk
# ==========================================

section "STEP 9 - CHECK DISK SPACE"

check "Disk information" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "df -h /"

check "At least 10 GiB free disk space" \
    ansible all \
    -i "$INVENTORY" \
    -m shell \
    -a "df -Pk / | awk 'NR==2 {exit !(\$4 >= 10485760)}'"

# ==========================================
# Step 10 - Check Swap
# ==========================================

section "STEP 10 - CHECK SWAP"

check "Swap information" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "swapon --show"

echo ""
echo "Checking: Swap status" | tee -a "$LOG"

if ansible all \
    -i "$INVENTORY" \
    -m shell \
    -a 'test "$(wc -l < /proc/swaps)" -eq 1' \
    2>&1 | tee -a "$LOG"; then

    pass "Swap is disabled"

else

    warn "Swap is enabled or could not be checked"

fi

# ==========================================
# Step 11 - Check Internal Network
# ==========================================

section "STEP 11 - CHECK INTERNAL NETWORK"

for SOURCE in "${NODES[@]}"; do

    for TARGET in "${NODES[@]}"; do

        if [[ "$SOURCE" != "$TARGET" ]]; then

            check "$SOURCE -> $TARGET" \
                ansible "$SOURCE" \
                -i "$INVENTORY" \
                -m command \
                -a "ssh -o BatchMode=yes -o ConnectTimeout=10 $TARGET true"

        fi

    done

done

# ==========================================
# Step 12 - Check DNS
# ==========================================

section "STEP 12 - CHECK DNS"

check "Kubernetes registry DNS" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "getent hosts registry.k8s.io"

# ==========================================
# Step 13 - Check Internet Connectivity
# ==========================================

section "STEP 13 - CHECK INTERNET CONNECTIVITY"

# FIX:
# The registry root endpoint /v2/ may return HTTP 401.
# Test a public Kubernetes image manifest instead.

check "Kubernetes container registry access" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "curl -fsSL --max-time 60 -o /dev/null -w %{http_code} $REGISTRY_URL"

check "GitHub access" \
    ansible all \
    -i "$INVENTORY" \
    -m command \
    -a "curl -fsSL --max-time 30 -o /dev/null -w %{http_code} https://github.com"

# ==========================================
# Step 14 - Check Playbook Syntax
# ==========================================

section "STEP 14 - CHECK PLAYBOOK SYNTAX"

check "Kubespray cluster playbook syntax" \
    ansible-playbook \
    -i "$INVENTORY" \
    cluster.yml \
    --syntax-check

# ==========================================
# Final Summary
# ==========================================

section "PRE-DEPLOYMENT TESTING SUMMARY"

{
    echo "Total Checks : $((PASS + WARN + FAIL))"
    echo "Passed       : $PASS"
    echo "Warnings     : $WARN"
    echo "Failed       : $FAIL"
    echo "Log File     : $LOG"
} | tee -a "$LOG"

echo ""

if [[ "$FAIL" -gt 0 ]]; then

    section "PRE-DEPLOYMENT TESTING FAILED"

    echo "Fix failed checks before deployment."
    echo "Review log file: $LOG"

    exit 1

elif [[ "$WARN" -gt 0 ]]; then

    section "PRE-DEPLOYMENT COMPLETED WITH WARNINGS"

    echo "All mandatory custom checks passed."
    echo "Review warnings before deploying Kubernetes."
    echo "Review log file: $LOG"

    exit 2

else

    section "PRE-DEPLOYMENT TESTING COMPLETED"

    echo "All custom pre-deployment checks passed."
    echo "Ready for Part 7 - Deploy Kubernetes Cluster."

    exit 0

fi
