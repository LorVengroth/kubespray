
#!/usr/bin/env bash

set -Eeuo pipefail

# ==========================================
# CONFIGURATION
# ==========================================

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$BASE_DIR/terraform"
LOG_DIR="$BASE_DIR/logs"
ADC_FILE="$TF_DIR/credentials/adc.json"

START_TIME=$(date +%s)

mkdir -p "$LOG_DIR"

LOG_FILE=$(mktemp "$LOG_DIR/terraform-destroy.XXXXXX.log")

PLAN_DIR=""
chmod 600 "$LOG_FILE"

# ==========================================
# COLORS
# ==========================================

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# ==========================================
# HELPER FUNCTIONS
# ==========================================

info() {
    echo -e "${CYAN}[INFO]${NC} $1"
}

success() {
    echo -e "${GREEN}[OK]${NC} $1"
}

warning() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
    exit 1
}

section() {
    echo
    echo "=========================================="
    echo "$1"
    echo "=========================================="
    echo
}

cleanup() {
    if [[ -n "$PLAN_DIR" && -d "$PLAN_DIR" ]]; then
        rm -rf -- "$PLAN_DIR"
    fi
}

trap cleanup EXIT

trap 'echo -e "${RED}[ERROR]${NC} Failed at line $LINENO. Review: $LOG_FILE" >&2' ERR

# ==========================================
# START
# ==========================================

clear

section "TERRAFORM INFRASTRUCTURE DESTROY"

info "Project directory: $BASE_DIR"
info "Terraform directory: $TF_DIR"
info "Log file: $LOG_FILE"

# ==========================================
# STEP 1 - CHECK REQUIREMENTS
# ==========================================

section "STEP 1 - CHECK REQUIREMENTS"

command -v terraform >/dev/null 2>&1 \
    || error "Terraform is not installed."

success "Terraform is installed."

command -v curl >/dev/null 2>&1 \
    || error "curl is not installed."

success "curl is installed."

[[ -d "$TF_DIR" ]] \
    || error "Terraform directory not found."

success "Terraform directory found."

[[ -s "$ADC_FILE" ]] \
    || error "GCP ADC credentials not found or empty."

chmod 600 "$ADC_FILE"

export GOOGLE_APPLICATION_CREDENTIALS="$ADC_FILE"

success "GCP ADC credentials found."

cd "$TF_DIR"

# ==========================================
# STEP 2 - CHECK TERRAFORM STATE
# ==========================================

section "STEP 2 - CHECK TERRAFORM STATE"

[[ -s terraform.tfstate ]] \
    || error "Local Terraform state not found or empty."

success "Terraform state file found."

STATE_RESOURCES=$(terraform state list 2>>"$LOG_FILE") \
    || error "Unable to read Terraform state."

MANAGED_RESOURCES=$(printf '%s\n' "$STATE_RESOURCES" |
    awk 'NF && $0 !~ /(^|\.)data\./')

if [[ -z "$MANAGED_RESOURCES" ]]; then
    success "No managed resources found in Terraform state."
    info "Nothing to destroy."
    exit 0
fi

RESOURCE_COUNT=$(printf '%s\n' "$MANAGED_RESOURCES" |
    awk 'NF {count++} END {print count+0}')

info "Managed resources in state: $RESOURCE_COUNT"

echo
printf '%s\n' "$MANAGED_RESOURCES"
echo

# ==========================================
# STEP 3 - DETECT CONTROL NODE IP
# ==========================================

section "STEP 3 - DETECT CONTROL NODE PUBLIC IP"

if [[ -z "${TF_VAR_control_node_ip:-}" ]]; then

    CONTROL_NODE_IP=$(curl -4fsS \
        --connect-timeout 10 \
        --max-time 20 \
        https://api.ipify.org) \
        || error "Unable to detect public IP."

    [[ "$CONTROL_NODE_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
        || error "Invalid public IPv4 address."

    export TF_VAR_control_node_ip="$CONTROL_NODE_IP"

fi

success "Control Node IP: $TF_VAR_control_node_ip"

# ==========================================
# STEP 4 - INITIALIZE TERRAFORM
# ==========================================

section "STEP 4 - INITIALIZE TERRAFORM"

terraform init \
    -input=false \
    -no-color \
    2>&1 | tee -a "$LOG_FILE"

success "Terraform initialized."

terraform validate -no-color \
    2>&1 | tee -a "$LOG_FILE"

success "Terraform configuration validated."

# ==========================================
# STEP 5 - GENERATE DESTROY PLAN
# ==========================================

section "STEP 5 - GENERATE DESTROY PLAN"

PLAN_DIR=$(mktemp -d)
chmod 700 "$PLAN_DIR"

PLAN_FILE="$PLAN_DIR/destroy.tfplan"

terraform plan \
    -destroy \
    -input=false \
    -no-color \
    -out="$PLAN_FILE" \
    2>&1 | tee -a "$LOG_FILE"

success "Destroy plan generated."

# ==========================================
# STEP 6 - USER CONFIRMATION
# ==========================================

section "STEP 6 - DESTROY CONFIRMATION"

warning "Terraform-managed infrastructure will be deleted."
warning "Kubernetes workloads and node data may be lost."
warning "This operation cannot be undone."

echo
echo "Please review the destroy plan above."
echo
echo "The following local files will be retained:"
echo "  - Terraform source code"
echo "  - Kubespray source code"
echo "  - Automation scripts"
echo "  - GCP ADC credentials"
echo "  - SSH keys"
echo "  - Terraform state file"
echo

read -r -p "Type DESTROY to confirm: " CONFIRM

if [[ "$CONFIRM" != "DESTROY" ]]; then
    warning "Destroy operation cancelled."
    exit 0
fi

success "Destroy operation confirmed."

# ==========================================
# STEP 7 - DESTROY INFRASTRUCTURE
# ==========================================

section "STEP 7 - DESTROY INFRASTRUCTURE"

info "Destroying Terraform-managed resources..."

terraform apply \
    -input=false \
    -no-color \
    "$PLAN_FILE" \
    2>&1 | tee -a "$LOG_FILE"

success "Terraform destroy plan applied."

# ==========================================
# STEP 8 - VERIFY DESTROY RESULT
# ==========================================

section "STEP 8 - VERIFY DESTROY RESULT"

REMAINING=$(terraform state list 2>>"$LOG_FILE") \
    || error "Unable to verify Terraform state."

REMAINING_MANAGED=$(printf '%s\n' "$REMAINING" |
    awk 'NF && $0 !~ /(^|\.)data\./')

if [[ -n "$REMAINING_MANAGED" ]]; then

    warning "Some managed resources remain in state."

    printf '%s\n' "$REMAINING_MANAGED"

    error "Destroy verification failed."

fi

success "No managed resources remain in Terraform state."

# ==========================================
# STEP 9 - DESTROY SUMMARY
# ==========================================

END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))

HOURS=$((DURATION / 3600))
MINUTES=$(((DURATION % 3600) / 60))
SECONDS=$((DURATION % 60))

section "INFRASTRUCTURE DESTROY SUMMARY"

{
    echo "Destroy Status       : SUCCESS"
    echo "Resources Before     : $RESOURCE_COUNT"
    echo "Remaining Managed    : 0"
    echo "Terraform State      : Retained"
    echo "GCP Credentials      : Retained"
    echo "SSH Keys             : Retained"
    echo "Automation Scripts   : Retained"

    printf "Duration             : %02dh %02dm %02ds\n" \
        "$HOURS" "$MINUTES" "$SECONDS"

    echo "Log File             : $LOG_FILE"

} | tee -a "$LOG_FILE"

section "TERRAFORM DESTROY COMPLETED"

success "No managed infrastructure remains in Terraform state."

info "You can recreate the cluster using automation scripts 03-07."

echo
