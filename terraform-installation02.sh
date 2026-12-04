
#!/usr/bin/env bash
set -Eeuo pipefail

# ==========================================
# Configuration
# ==========================================

chmod +x "${BASH_SOURCE[0]}"

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$PROJECT_DIR/terraform"
ADC_FILE="$TF_DIR/credentials/adc.json"

LOG=$(mktemp /tmp/terraform-installation.XXXXXX)

# ==========================================
# Helper Functions
# ==========================================

trap 'printf "\n[ERROR] Setup failed.\nLog: %s\n" "$LOG" >&2; tail -n 30 "$LOG" >&2' ERR

ok() {
    printf '[OK] %s\n' "$*"
}

section() {
    printf '\n==========================================\n'
    printf '%s\n' "$*"
    printf '==========================================\n'
}

run() {
    "$@" >>"$LOG" 2>&1
}

section "TERRAFORM INSTALLATION"

# ==========================================
# Step 1: Check Existing Terraform
# ==========================================

section "STEP 1 - CHECK TERRAFORM"

if command -v terraform >/dev/null 2>&1; then

    ok "Terraform is already installed."
    terraform version

else

    echo "Terraform is not installed."

    # ======================================
    # Step 2: Install Basic Packages
    # ======================================

    section "STEP 2 - INSTALL BASIC PACKAGES"

    PACKAGES=(curl gnupg ca-certificates)
    MISSING_PACKAGES=()

    for PACKAGE in "${PACKAGES[@]}"; do

        if dpkg-query -W -f='${Status}' "$PACKAGE" 2>/dev/null |
           grep -q '^install ok installed$'; then

            ok "$PACKAGE is already installed."

        else

            MISSING_PACKAGES+=("$PACKAGE")

        fi

    done

    if ! sudo -n true 2>/dev/null; then

        echo "[ERROR] Passwordless sudo is required."
        echo "Please ask an administrator to install Terraform."
        exit 1

    fi

    if (( ${#MISSING_PACKAGES[@]} > 0 )); then

        run sudo -n apt-get update

        run sudo -n apt-get install -y \
            "${MISSING_PACKAGES[@]}"

        ok "Missing packages installed successfully."

    fi

    ok "All basic packages are ready."

    # ======================================
    # Step 3: Configure HashiCorp Repository
    # ======================================

    section "STEP 3 - CONFIGURE HASHICORP REPOSITORY"

    source /etc/os-release

    CODENAME="${VERSION_CODENAME:-}"
    ARCH=$(dpkg --print-architecture)

    if [[ -z "$CODENAME" ]]; then
        echo "[ERROR] Unable to detect OS codename."
        exit 1
    fi

    TEMP_KEY=$(mktemp)

    run curl -fsSL \
        https://apt.releases.hashicorp.com/gpg \
        -o "$TEMP_KEY"

    run sudo -n gpg \
        --batch \
        --yes \
        --dearmor \
        -o /usr/share/keyrings/hashicorp-archive-keyring.gpg \
        "$TEMP_KEY"

    rm -f "$TEMP_KEY"

    ok "HashiCorp GPG key configured."

    REPOSITORY="deb [arch=$ARCH signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $CODENAME main"

    echo "$REPOSITORY" |
        sudo -n tee /etc/apt/sources.list.d/hashicorp.list \
        >>"$LOG" 2>&1

    ok "HashiCorp repository configured."

    # ======================================
    # Step 4: Install Terraform
    # ======================================

    section "STEP 4 - INSTALL TERRAFORM"

    run sudo -n apt-get update
    run sudo -n apt-get install -y terraform

    ok "Terraform installed successfully."

fi

# ==========================================
# Step 5: Verify Terraform
# ==========================================

section "STEP 5 - VERIFY TERRAFORM"

terraform version

ok "Terraform verification passed."

# ==========================================
# Step 6: Check ADC Credentials
# ==========================================

section "STEP 6 - CHECK GCP CREDENTIALS"

if [[ ! -s "$ADC_FILE" ]]; then

    echo "[ERROR] adc.json is missing or empty."
    echo "Please place your credentials file here:"
    echo "$ADC_FILE"

    exit 1

fi

chmod 600 "$ADC_FILE"

ok "adc.json found successfully."
ok "Credential file permissions configured."

# ==========================================
# Step 7: Configure Authentication
# ==========================================

section "STEP 7 - CONFIGURE GCP AUTHENTICATION"

export GOOGLE_APPLICATION_CREDENTIALS="$ADC_FILE"

ok "GCP credentials configured."

echo "Credential path: $ADC_FILE"

# ==========================================
# Step 8: Check Configuration Files
# ==========================================

section "STEP 8 - CHECK CONFIGURATION FILES"

FILES=(
    provider.tf
    variables.tf
    terraform.tfvars
    nodes.auto.tfvars
)

for FILE in "${FILES[@]}"; do

    if [[ ! -s "$TF_DIR/$FILE" ]]; then

        echo "[ERROR] Missing or empty file: $FILE"
        exit 1

    fi

    ok "$FILE is ready."

done

cd "$TF_DIR"

echo ""
echo "GCP Configuration:"
cat terraform.tfvars

echo ""
echo "Node Configuration:"
cat nodes.auto.tfvars

# ==========================================
# Step 9: Initialize Terraform
# ==========================================

section "STEP 9 - INITIALIZE TERRAFORM"

run terraform init -input=false -no-color

ok "Terraform initialized successfully."
ok "Google provider installed successfully."


# ==========================================
# PREPARE SSH KEY
# ==========================================

echo "Checking SSH key..."

SSH_KEY="$HOME/.ssh/lorvengroth_gcpkey"

mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

if [[ ! -f "$SSH_KEY" && ! -f "$SSH_KEY.pub" ]]; then

    ssh-keygen -t ed25519 \
        -f "$SSH_KEY" \
        -N "" \
        -C "kubespray-gcp"

    echo "[OK] SSH key generated successfully."

elif [[ -f "$SSH_KEY" && ! -f "$SSH_KEY.pub" ]]; then

    ssh-keygen -y -f "$SSH_KEY" > "$SSH_KEY.pub"

    echo "[OK] SSH public key restored."

elif [[ ! -f "$SSH_KEY" ]]; then

    echo "[ERROR] SSH private key is missing."
    exit 1

else

    echo "[OK] SSH key already exists."

fi

chmod 600 "$SSH_KEY"
chmod 644 "$SSH_KEY.pub"

# ==========================================
# Step 10: Validate Configuration
# ==========================================

section "STEP 10 - VALIDATE CONFIGURATION"

run terraform validate -no-color

ok "Terraform configuration is valid."

# ==========================================
# Step 11: Test GCP Connection
# ==========================================

# ==========================================
# DETECT CONTROL NODE PUBLIC IP
# ==========================================

echo "Detecting Control Node public IP..."

if [[ -z "${TF_VAR_control_node_ip:-}" ]]; then

    CONTROL_NODE_IP=$(curl -4fsS \
        --connect-timeout 10 \
        --max-time 20 \
        https://api.ipify.org) || {
        echo "[ERROR] Unable to detect public IP."
        exit 1
    }

    export TF_VAR_control_node_ip="$CONTROL_NODE_IP"

fi

if [[ ! "$TF_VAR_control_node_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "[ERROR] Invalid Control Node IPv4 address."
    exit 1
fi

echo "[OK] Control Node IP: $TF_VAR_control_node_ip"

section "STEP 11 - TEST GCP CONNECTION"

terraform plan -input=false -no-color

ok "GCP connection test passed."

# ==========================================
# Installation Summary
# ==========================================

section "INSTALLATION SUMMARY"

echo "Terraform : $(terraform version | sed -n '1p')"
echo "Directory : $TF_DIR"
echo "Credential: $ADC_FILE"
echo "Log file  : $LOG"

echo ""

ok "Terraform installation completed."
ok "Google provider initialized."
ok "Configuration validated."
ok "GCP connection verified."

section "TERRAFORM SETUP COMPLETED"

echo "Terraform is ready to provision infrastructure."
echo "No infrastructure has been created."
echo ""
