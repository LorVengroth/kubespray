
#!/usr/bin/env bash
set -Eeuo pipefail

# ==========================================
# Configuration
# ==========================================

chmod +x "${BASH_SOURCE[0]}"

REPO="https://github.com/kubernetes-sigs/kubespray.git"

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DIR="$PROJECT_DIR/source"
LOG=$(mktemp /tmp/kubespray-installation.XXXXXX)

# ==========================================
# Helper Functions
# ==========================================

trap 'printf "\n[ERROR] Installation failed.\nLog: %s\n" "$LOG" >&2; tail -n 35 "$LOG" >&2' ERR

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

section "KUBESPRAY INSTALLATION"
echo "Interactive Installation Wizard"

# ==========================================
# Step 1: Install Basic Packages
# ==========================================

section "STEP 1 - INSTALL BASIC PACKAGES"

PACKAGES=(git curl ca-certificates)
MISSING_PACKAGES=()

for PACKAGE in "${PACKAGES[@]}"; do

    if dpkg-query -W -f='${Status}' "$PACKAGE" 2>/dev/null |
       grep -q '^install ok installed$'; then

        ok "$PACKAGE is already installed."

    else

        MISSING_PACKAGES+=("$PACKAGE")

    fi

done

if (( ${#MISSING_PACKAGES[@]} > 0 )); then

    if ! sudo -n true 2>/dev/null; then

        echo "[ERROR] Passwordless sudo is not available."
        echo "Missing packages: ${MISSING_PACKAGES[*]}"
        echo "Please ask an administrator to install these packages."
        exit 1

    fi

    run sudo -n apt-get update

    run sudo -n apt-get install -y "${MISSING_PACKAGES[@]}"

    for PACKAGE in "${MISSING_PACKAGES[@]}"; do
        ok "$PACKAGE installed successfully."
    done

fi

ok "All basic packages are ready."

# ==========================================
# Step 2: Clone Kubespray
# ==========================================

section "STEP 2 - CLONE KUBESPRAY"

# Avoid conflicts if ~/kubespray already
# contains the installation script.

if [[ -d "$DIR" && ! -d "$DIR/.git" ]]; then
    DIR="$DIR/source"
fi

if [[ ! -e "$DIR" ]]; then

    run git clone "$REPO" "$DIR"

    ok "Kubespray cloned successfully."

else

    if [[ ! -d "$DIR/.git" ]] || \
       [[ "$(git -C "$DIR" remote get-url origin)" != "$REPO" ]]; then

        echo "[ERROR] Existing directory is not a Kubespray repository."
        echo "Directory: $DIR"
        exit 1

    fi

    ok "Kubespray repository already exists."

fi

cd "$DIR"

run git fetch --tags origin

# ==========================================
# Step 3: Select Kubespray Version
# ==========================================

section "STEP 3 - SELECT KUBESPRAY VERSION"

echo "Available Kubespray versions:"
echo ""

git tag --list |
    grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' |
    sort -Vr

echo ""

while true; do

    read -r -p "Enter Kubespray version (e.g. v2.32.0): " VERSION

    if [[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] && \
       git show-ref --verify --quiet "refs/tags/$VERSION"; then

        break

    fi

    echo "[WARNING] Invalid version."
    echo "Please choose a listed version."

done

run git checkout --detach "refs/tags/$VERSION"

ok "Kubespray $VERSION selected successfully."

# ==========================================
# Step 4: Check Existing Python
# ==========================================

section "STEP 4 - CHECK EXISTING PYTHON"

if command -v python3 >/dev/null 2>&1; then

    echo "Existing Python: $(python3 --version)"

elif command -v python >/dev/null 2>&1; then

    echo "Existing Python: $(python --version)"

else

    echo "You do not have Python installed."

fi

# ==========================================
# Step 5: Display Requirements
# ==========================================

section "STEP 5 - PROJECT REQUIREMENTS"

if [[ ! -f requirements.txt ]]; then

    echo "[ERROR] requirements.txt was not found."
    exit 1

fi

echo "Contents of requirements.txt:"
echo ""

cat requirements.txt

# ==========================================
# Step 6: Recommend Python Version
# ==========================================

section "STEP 6 - PYTHON COMPATIBILITY"

ANSIBLE=$(sed -nE \
    's/^[[:space:]]*ansible==([0-9]+\.[0-9]+\.[0-9]+).*$/\1/p' \
    requirements.txt | head -n 1)

MIN=0
MAX=0
RECOMMENDED=""

case "${ANSIBLE%%.*}" in

    10)
        MIN=10
        MAX=12
        RECOMMENDED="3.12"
        ;;

    11|12)
        MIN=11
        MAX=13
        RECOMMENDED="3.12"
        ;;

    13)
        MIN=12
        MAX=14
        RECOMMENDED="3.12"
        ;;

esac

if [[ -n "$RECOMMENDED" ]]; then

    echo "Required Ansible version: $ANSIBLE"
    echo "Supported controller Python: 3.$MIN - 3.$MAX"
    echo "Recommended Python version: $RECOMMENDED"

else

    echo "[WARNING] No built-in Python recommendation."
    echo "Please check the official compatibility documentation."

fi

echo ""
echo "Official Ansible documentation:"
echo "https://docs.ansible.com/projects/ansible/latest/reference_appendices/release_and_maintenance.html"

# ==========================================
# Step 7: Select Python Version
# ==========================================

section "STEP 7 - SELECT PYTHON VERSION"

while true; do

    read -r -p "Enter Python version${RECOMMENDED:+ [$RECOMMENDED]}: " PYTHON_VERSION

    PYTHON_VERSION="${PYTHON_VERSION:-$RECOMMENDED}"

    if [[ ! "$PYTHON_VERSION" =~ ^3\.([0-9]{1,2})(\.[0-9]+)?$ ]]; then

        echo "[WARNING] Enter a valid Python version."
        echo "Example: 3.12 or 3.12.16"

        continue

    fi

    minor=$((10#${BASH_REMATCH[1]}))

    if (( MIN > 0 && (minor < MIN || minor > MAX) )); then

        echo "[WARNING] Python $PYTHON_VERSION is outside the supported range."
        echo "Please choose Python 3.$MIN - 3.$MAX."

        continue

    fi

    break

done

ok "Python $PYTHON_VERSION selected."

# ==========================================
# Step 8: Install uv
# ==========================================

section "STEP 8 - INSTALL UV"

export PATH="$HOME/.local/bin:$PATH"

if ! command -v uv >/dev/null 2>&1; then

    INSTALLER=$(mktemp)

    run curl -fsSL \
        https://astral.sh/uv/install.sh \
        -o "$INSTALLER"

    run env \
        UV_INSTALL_DIR="$HOME/.local/bin" \
        UV_NO_MODIFY_PATH=1 \
        sh "$INSTALLER"

    rm -f "$INSTALLER"

    ok "uv installed successfully."

else

    ok "uv is already installed."

fi

echo "Version: $(uv --version)"

# ==========================================
# Step 9: Install Compatible Python
# ==========================================

section "STEP 9 - INSTALL PYTHON"

run uv python install "$PYTHON_VERSION"

ok "Python $PYTHON_VERSION is ready."

# ==========================================
# Step 10: Create Virtual Environment
# ==========================================

section "STEP 10 - CREATE VIRTUAL ENVIRONMENT"

if [[ -e .venv ]]; then

    if [[ ! -x .venv/bin/python ]]; then

        echo "[ERROR] Existing virtual environment is invalid."
        echo "Move the existing .venv directory aside and rerun."
        exit 1

    fi

    ACTUAL_PYTHON=$(
        .venv/bin/python -c \
        'import platform; print(platform.python_version())'
    )

    if [[ "$ACTUAL_PYTHON" != "$PYTHON_VERSION" && \
          "$ACTUAL_PYTHON" != "$PYTHON_VERSION".* ]]; then

        echo "[ERROR] Existing virtual environment uses Python $ACTUAL_PYTHON."
        echo "Selected Python version: $PYTHON_VERSION"
        echo "Move the existing .venv directory aside and rerun."
        exit 1

    fi

    ok "Compatible virtual environment already exists."

else

    run uv venv \
        --python "$PYTHON_VERSION" \
        --seed \
        .venv

    ok "Virtual environment created successfully."

fi

echo "Environment directory: $DIR/.venv"

# ==========================================
# Step 11: Activate Virtual Environment
# ==========================================

section "STEP 11 - ACTIVATE VIRTUAL ENVIRONMENT"

source .venv/bin/activate

ok "Virtual environment activated successfully."

# ==========================================
# Step 12: Install Dependencies
# ==========================================

section "STEP 12 - INSTALL DEPENDENCIES"

run uv pip install \
    --python .venv/bin/python \
    -r requirements.txt

ok "Ansible and all required dependencies installed successfully."

# ==========================================
# Step 13: Verify Installation
# ==========================================

section "STEP 13 - VERIFY INSTALLATION"

echo ""
echo "===== Python Version ====="

python --version

echo ""
echo "===== Ansible Version ====="

ansible --version

echo ""
echo "===== Kubespray Version ====="

git describe --tags --exact-match

echo ""
echo "===== Dependency Check ====="

uv pip check --python .venv/bin/python

echo ""
echo "===== Virtual Environment ====="

echo "$VIRTUAL_ENV"

# ==========================================
# Installation Summary
# ==========================================

section "INSTALLATION SUMMARY"

echo "Kubespray   : $(git describe --tags --exact-match)"

echo "Python      : $(python --version)"

echo "Ansible     : $(python -c \
    'from importlib.metadata import version; print(version("ansible"))')"

echo "Ansible Core: $(python -c \
    'from importlib.metadata import version; print(version("ansible-core"))')"

echo "uv          : $(uv --version)"

echo "Directory   : $DIR"

echo "Environment : $VIRTUAL_ENV"

echo "Log file    : $LOG"

echo ""

ok "All installation checks passed."

section "KUBESPRAY INSTALLATION COMPLETED"

echo "Kubespray is ready for configuration."

echo ""
echo "To activate Kubespray in your terminal:"
echo ""

echo "  cd \"$DIR\""
echo "  source .venv/bin/activate"

echo ""
