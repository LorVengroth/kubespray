
#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

# ==========================================
# Configuration
# ==========================================

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$PROJECT_DIR/terraform"
ADC_FILE="$TF_DIR/credentials/adc.json"

SSH_KEY="$HOME/.ssh/lorvengroth_gcpkey"

LOG=$(mktemp /tmp/terraform-provision.XXXXXX)
PLAN_FILE=$(mktemp /tmp/kubespray-plan.XXXXXX.tfplan)

# ==========================================
# Helper Functions
# ==========================================

trap 'printf "\n[ERROR] Provisioning failed.\nLog: %s\n" "$LOG" >&2; tail -n 30 "$LOG" >&2' ERR

trap 'rm -f "$PLAN_FILE"' EXIT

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

run() {
    "$@" >>"$LOG" 2>&1
}

section "KUBESPRAY INFRASTRUCTURE PROVISIONING"

# ==========================================
# Step 1 - Check Required Tools
# ==========================================

section "STEP 1 - CHECK REQUIRED TOOLS"

TOOLS=(terraform curl ssh-keygen ssh python3)

for TOOL in "${TOOLS[@]}"; do

    if command -v "$TOOL" >/dev/null 2>&1; then
        ok "$TOOL is available."
    else
        fail "$TOOL is not installed."
    fi

done

# ==========================================
# Step 2 - Check GCP Credentials
# ==========================================

section "STEP 2 - CHECK GCP CREDENTIALS"

if [[ ! -s "$ADC_FILE" ]]; then
    fail "Missing credentials: $ADC_FILE"
fi

chmod 600 "$ADC_FILE"

export GOOGLE_APPLICATION_CREDENTIALS="$ADC_FILE"

ok "GCP credentials are ready."

# ==========================================
# Step 3 - Check Configuration Files
# ==========================================

section "STEP 3 - CHECK CONFIGURATION FILES"

FILES=(
    provider.tf
    variables.tf
    terraform.tfvars
    nodes.auto.tfvars
    main.tf
    outputs.tf
)

for FILE in "${FILES[@]}"; do

    if [[ ! -s "$TF_DIR/$FILE" ]]; then
        fail "Missing or empty file: $FILE"
    fi

    ok "$FILE is ready."

done

# ==========================================
# Step 4 - Generate SSH Key
# ==========================================

section "STEP 4 - GENERATE SSH KEY"

mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

if [[ -f "$SSH_KEY" && -f "$SSH_KEY.pub" ]]; then

    ok "Existing SSH key found."
    ok "Reusing existing SSH key."

elif [[ -e "$SSH_KEY" || -e "$SSH_KEY.pub" ]]; then

    fail "Incomplete SSH key pair. Please check $SSH_KEY"

else

    run ssh-keygen \
        -t ed25519 \
        -f "$SSH_KEY" \
        -C "lorvengroth_gcpkey" \
        -N ""

    ok "SSH key generated successfully."

fi

chmod 600 "$SSH_KEY"
chmod 644 "$SSH_KEY.pub"

ok "SSH key permissions configured."

echo "Private Key: $SSH_KEY"
echo "Public Key : $SSH_KEY.pub"

# ==========================================
# Step 5 - Detect Control Node Public IP
# ==========================================

section "STEP 5 - DETECT CONTROL NODE PUBLIC IP"

if [[ -z "${CONTROL_NODE_IP:-}" ]]; then

    CONTROL_NODE_IP=$(curl -4 -fsS \
        --connect-timeout 10 \
        --max-time 20 \
        https://api.ipify.org)

fi

if ! python3 -c '
import ipaddress
import sys

try:
    ip = ipaddress.IPv4Address(sys.argv[1])
    sys.exit(0 if ip.is_global else 1)
except ValueError:
    sys.exit(1)
' "$CONTROL_NODE_IP"; then

    fail "Invalid public IPv4 address."

fi

export TF_VAR_control_node_ip="$CONTROL_NODE_IP"

ok "Control node public IP detected."

echo "Public IP: $CONTROL_NODE_IP"
echo "SSH source range: $CONTROL_NODE_IP/32"

# ==========================================
# Step 6 - Display Configuration
# ==========================================

section "STEP 6 - DISPLAY CONFIGURATION"

cd "$TF_DIR"

echo "GCP Configuration:"
cat terraform.tfvars

echo ""
echo "Node Configuration:"
cat nodes.auto.tfvars

# ==========================================
# Step 7 - Initialize Terraform
# ==========================================

section "STEP 7 - INITIALIZE TERRAFORM"

run terraform init -input=false -no-color

ok "Terraform initialized successfully."

# ==========================================
# Step 8 - Validate Configuration
# ==========================================

section "STEP 8 - VALIDATE CONFIGURATION"

run terraform validate -no-color

ok "Terraform configuration is valid."

# ==========================================
# Step 9 - Terraform Plan
# ==========================================

section "STEP 9 - TERRAFORM PLAN"

terraform plan \
    -input=false \
    -no-color \
    -out="$PLAN_FILE"

ok "Terraform plan completed."

# ==========================================
# Step 10 - Confirm Infrastructure Creation
# ==========================================

section "STEP 10 - CONFIRM PROVISIONING"

echo "Review the Terraform plan above."
echo "Google Cloud resources may incur charges."
echo ""

read -r -p "Apply this plan? (yes/no): " CONFIRM

if [[ "$CONFIRM" != "yes" ]]; then

    echo "[INFO] Provisioning cancelled."
    exit 0

fi

# ==========================================
# Step 11 - Apply Terraform
# ==========================================

section "STEP 11 - CREATE INFRASTRUCTURE"

terraform apply \
    -input=false \
    -no-color \
    "$PLAN_FILE"

ok "Infrastructure applied successfully."

# ==========================================
# Step 12 - Display Node Information
# ==========================================

section "STEP 12 - KUBERNETES NODE INFORMATION"

terraform output -json node_details |
python3 -c '
import json
import sys

nodes = json.load(sys.stdin)

print("{:<15} {:<18} {:<17} {:<17}".format(
    "NODE",
    "MACHINE TYPE",
    "PUBLIC IP",
    "PRIVATE IP"
))

print("-" * 70)

for name, node in sorted(nodes.items()):

    print("{:<15} {:<18} {:<17} {:<17}".format(
        name,
        node["machine_type"],
        node["public_ip"],
        node["private_ip"]
    ))

print("-" * 70)
print("Total nodes:", len(nodes))
'

# ==========================================
# Step 13 - Verify Terraform Resources
# ==========================================

section "STEP 13 - VERIFY INFRASTRUCTURE"

terraform state list

ok "Terraform resources are available in state."

# ==========================================
# Final Summary
# ==========================================

section "PROVISIONING SUMMARY"

echo "Project Directory : $PROJECT_DIR"
echo "Terraform Path    : $TF_DIR"
echo "SSH Private Key   : $SSH_KEY"
echo "SSH Public Key    : $SSH_KEY.pub"
echo "SSH Source IP     : $CONTROL_NODE_IP"
echo "Log File          : $LOG"

echo ""

ok "SSH key is ready."
ok "Terraform provisioning completed."
ok "Node IP addresses are available."

section "INFRASTRUCTURE PROVISIONING COMPLETED"

echo "Ready for Part 4 - Configure SSH & Networking."
echo ""
