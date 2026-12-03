
#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

# ==========================================
# Configuration
# ==========================================

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$PROJECT_DIR/terraform"

SSH_DIR="$HOME/.ssh"
SSH_KEY="$SSH_DIR/lorvengroth_gcpkey"
SSH_CONFIG="$SSH_DIR/config"

SSH_USER="ubuntu"
REMOTE_KEY="lorvengroth_internal_key"

LOG=$(mktemp /tmp/ssh-configuration.XXXXXX)
WORK_DIR=$(mktemp -d)

NODES=(master-01 worker-01 worker-02)

declare -A PUBLIC_IPS
declare -A PRIVATE_IPS
declare -A PUBLIC_KEYS

SUCCESS=0
FAILED=0

SSH_OPTIONS=(
    -o BatchMode=yes
    -o ConnectTimeout=10
    -o StrictHostKeyChecking=accept-new
    -o IdentitiesOnly=yes
    -i "$SSH_KEY"
)

# ==========================================
# Helper Functions
# ==========================================

trap 'printf "\n[ERROR] Configuration failed.\nLog: %s\n" "$LOG" >&2' ERR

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

remote() {
    local NODE="$1"
    shift

    ssh "${SSH_OPTIONS[@]}" \
        "$SSH_USER@${PUBLIC_IPS[$NODE]}" "$@"
}

# Safely replace only a managed SSH config block.
# Preserve unrelated SSH configuration.

update_config() {
    local CONFIG="$1"
    local BLOCK="$2"
    local TEMP

    TEMP=$(mktemp)

    if [[ -f "$CONFIG" ]]; then
        awk '
            /^# BEGIN KUBESPRAY MANAGED$/ {
                skip=1
                next
            }

            /^# END KUBESPRAY MANAGED$/ {
                skip=0
                next
            }

            !skip { print }
        ' "$CONFIG" > "$TEMP"
    fi

    cat "$BLOCK" "$TEMP" > "$CONFIG"

    chmod 600 "$CONFIG"

    rm -f "$TEMP"
}

section "KUBESPRAY SSH & NETWORK CONFIGURATION"

# ==========================================
# Step 1 - Check Required Tools
# ==========================================

section "STEP 1 - CHECK REQUIRED TOOLS"

for TOOL in terraform ssh ssh-keygen python3 awk; do

    command -v "$TOOL" >/dev/null 2>&1 \
        || fail "$TOOL is not installed."

    ok "$TOOL is available."

done

[[ -s "$SSH_KEY" ]] \
    || fail "Private key not found: $SSH_KEY"

[[ -s "$SSH_KEY.pub" ]] \
    || fail "Public key not found: $SSH_KEY.pub"

chmod 600 "$SSH_KEY"

ok "Control node SSH key is ready."

# ==========================================
# Step 2 - Read Terraform Outputs
# ==========================================

section "STEP 2 - READ TERRAFORM OUTPUTS"

terraform -chdir="$TF_DIR" \
    output -json node_details > "$WORK_DIR/nodes.json"

python3 - "$WORK_DIR/nodes.json" > "$WORK_DIR/nodes.tsv" <<'PYTHON'
import json
import sys
import ipaddress

with open(sys.argv[1]) as file:
    nodes = json.load(file)

required = ["master-01", "worker-01", "worker-02"]

for name in required:
    if name not in nodes:
        sys.exit(f"Missing node: {name}")

    node = nodes[name]

    public_ip = str(ipaddress.IPv4Address(node["public_ip"]))
    private_ip = str(ipaddress.IPv4Address(node["private_ip"]))

    print(name, public_ip, private_ip, sep="\t")
PYTHON

while IFS=$'\t' read -r NAME PUBLIC PRIVATE; do

    PUBLIC_IPS["$NAME"]="$PUBLIC"
    PRIVATE_IPS["$NAME"]="$PRIVATE"

done < "$WORK_DIR/nodes.tsv"

printf '%-15s %-18s %-18s\n' \
    "NODE" "PUBLIC IP" "PRIVATE IP"

printf '%s\n' \
    "---------------------------------------------------"

for NODE in "${NODES[@]}"; do

    printf '%-15s %-18s %-18s\n' \
        "$NODE" \
        "${PUBLIC_IPS[$NODE]}" \
        "${PRIVATE_IPS[$NODE]}"

done

ok "Terraform node information loaded."

# ==========================================
# Step 3 - Test Initial SSH Connections
# ==========================================

section "STEP 3 - TEST CONTROL NODE SSH"

for NODE in "${NODES[@]}"; do

    echo "Connecting to $NODE..."

    CONNECTED=false

    for ATTEMPT in {1..6}; do

        if remote "$NODE" "true" >>"$LOG" 2>&1; then

            CONNECTED=true
            break

        fi

        echo "[INFO] Retry $ATTEMPT/6..."
        sleep 5

    done

    if [[ "$CONNECTED" == "true" ]]; then

        ok "Control Node -> $NODE"

    else

        fail "Cannot SSH to $NODE. Check firewall and log: $LOG"

    fi

done

# ==========================================
# Step 4 - Configure Control Node SSH Aliases
# ==========================================

section "STEP 4 - CONFIGURE SSH SHORT NAMES"

mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"

{
    echo "# BEGIN KUBESPRAY MANAGED"

    for NODE in "${NODES[@]}"; do

        cat <<EOF

Host $NODE
    HostName ${PUBLIC_IPS[$NODE]}
    User $SSH_USER
    IdentityFile $SSH_KEY
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
    ConnectTimeout 10
EOF

    done

    echo ""
    echo "# END KUBESPRAY MANAGED"
    echo ""
    echo "Host *"

} > "$WORK_DIR/control-config"

if [[ -f "$SSH_CONFIG" ]]; then

    BACKUP="$SSH_CONFIG.backup.$(date +%Y%m%d-%H%M%S)"
    cp -p "$SSH_CONFIG" "$BACKUP"

    ok "Existing SSH config backed up: $BACKUP"

fi

update_config "$SSH_CONFIG" "$WORK_DIR/control-config"

ok "Control node SSH aliases configured."

for NODE in "${NODES[@]}"; do
    echo "  ssh $NODE"
done

# ==========================================
# Step 5 - Generate SSH Keys on Each VM
# ==========================================

section "STEP 5 - GENERATE INTERNAL SSH KEYS"

for NODE in "${NODES[@]}"; do

    echo "Preparing SSH key on $NODE..."

    PUBLIC_KEYS["$NODE"]=$(
        remote "$NODE" "bash -s" <<'REMOTE'
set -euo pipefail
umask 077

KEY="$HOME/.ssh/lorvengroth_internal_key"

mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

if [[ -f "$KEY" && -f "$KEY.pub" ]]; then

    :

elif [[ -e "$KEY" || -e "$KEY.pub" ]]; then

    echo "Incomplete SSH key pair." >&2
    exit 1

else

    ssh-keygen \
        -t ed25519 \
        -f "$KEY" \
        -C "$(hostname)-internal" \
        -N "" >/dev/null

fi

chmod 600 "$KEY"
chmod 644 "$KEY.pub"

cat "$KEY.pub"
REMOTE
    )

    printf '%s\n' "${PUBLIC_KEYS[$NODE]}" \
        | ssh-keygen -lf - >/dev/null \
        || fail "Invalid public key from $NODE"

    ok "$NODE internal SSH key is ready."

done

# ==========================================
# Step 6 - Distribute Public Keys
# ==========================================

section "STEP 6 - DISTRIBUTE PUBLIC KEYS"

for TARGET in "${NODES[@]}"; do

    echo "Configuring authorized_keys on $TARGET..."

    {
        echo "# BEGIN KUBESPRAY INTERNAL KEYS"

        for SOURCE in "${NODES[@]}"; do

            if [[ "$SOURCE" != "$TARGET" ]]; then

                printf 'from="%s" %s\n' \
                    "${PRIVATE_IPS[$SOURCE]}" \
                    "${PUBLIC_KEYS[$SOURCE]}"

            fi

        done

        echo "# END KUBESPRAY INTERNAL KEYS"

    } > "$WORK_DIR/authorized-$TARGET"

    remote "$TARGET" '
        set -eu
        umask 077

        mkdir -p "$HOME/.ssh"
        chmod 700 "$HOME/.ssh"

        AUTH="$HOME/.ssh/authorized_keys"
        TEMP=$(mktemp "$HOME/.ssh/authorized.XXXXXX")

        touch "$AUTH"

        awk "
            /^# BEGIN KUBESPRAY INTERNAL KEYS$/ {
                skip=1
                next
            }

            /^# END KUBESPRAY INTERNAL KEYS$/ {
                skip=0
                next
            }

            !skip { print }
        " "$AUTH" > "$TEMP"

        printf "\n" >> "$TEMP"
        cat >> "$TEMP"

        chmod 600 "$TEMP"
        mv "$TEMP" "$AUTH"

    ' < "$WORK_DIR/authorized-$TARGET"

    ok "$TARGET authorized_keys configured."

done

# ==========================================
# Step 7 - Configure Internal SSH Aliases
# ==========================================

section "STEP 7 - CONFIGURE INTERNAL SSH ALIASES"

for TARGET in "${NODES[@]}"; do

    {
        echo "# BEGIN KUBESPRAY MANAGED"

        for NODE in "${NODES[@]}"; do

            if [[ "$NODE" != "$TARGET" ]]; then

                cat <<EOF

Host $NODE
    HostName ${PRIVATE_IPS[$NODE]}
    User $SSH_USER
    IdentityFile ~/.ssh/$REMOTE_KEY
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
    ConnectTimeout 10
EOF

            fi

        done

        echo ""
        echo "# END KUBESPRAY MANAGED"
        echo ""
        echo "Host *"

    } > "$WORK_DIR/config-$TARGET"

    remote "$TARGET" '
        set -eu
        umask 077

        CONFIG="$HOME/.ssh/config"

        BLOCK=$(mktemp)
        TEMP=$(mktemp)

        cat > "$BLOCK"

        if [ -f "$CONFIG" ]; then

            cp -p "$CONFIG" \
                "$CONFIG.backup.$(date +%Y%m%d-%H%M%S)"

            awk "
                /^# BEGIN KUBESPRAY MANAGED$/ {
                    skip=1
                    next
                }

                /^# END KUBESPRAY MANAGED$/ {
                    skip=0
                    next
                }

                !skip { print }
            " "$CONFIG" > "$TEMP"

        fi

        cat "$BLOCK" "$TEMP" > "$CONFIG"

        chmod 600 "$CONFIG"

        rm -f "$BLOCK" "$TEMP"

    ' < "$WORK_DIR/config-$TARGET"

    ok "$TARGET internal SSH aliases configured."

done

# ==========================================
# Step 8 - Test Internal Network
# ==========================================

section "STEP 8 - TEST INTERNAL NETWORK"

for SOURCE in "${NODES[@]}"; do

    for TARGET in "${NODES[@]}"; do

        if [[ "$SOURCE" != "$TARGET" ]]; then

            if remote "$SOURCE" \
                "ping -c 2 -W 2 ${PRIVATE_IPS[$TARGET]}" \
                >>"$LOG" 2>&1; then

                ok "$SOURCE -> $TARGET (PING)"

            else

                echo "[WARN] $SOURCE -> $TARGET (PING FAILED)"

            fi

        fi

    done

done

# ==========================================
# Step 9 - Test All 9 SSH Connections
# ==========================================

section "STEP 9 - VERIFY ALL SSH CONNECTIONS"

printf '%-18s %-18s %-10s\n' \
    "SOURCE" "DESTINATION" "STATUS"

printf '%s\n' \
    "---------------------------------------------------"

# Control Node -> All VMs

for NODE in "${NODES[@]}"; do

    if ssh -o BatchMode=yes "$NODE" "true" \
        >>"$LOG" 2>&1; then

        printf '%-18s %-18s %-10s\n' \
            "Control Node" "$NODE" "SUCCESS"

        SUCCESS=$((SUCCESS + 1))

    else

        printf '%-18s %-18s %-10s\n' \
            "Control Node" "$NODE" "FAILED"

        FAILED=$((FAILED + 1))

    fi

done

# VM -> Other VMs

for SOURCE in "${NODES[@]}"; do

    for TARGET in "${NODES[@]}"; do

        if [[ "$SOURCE" != "$TARGET" ]]; then

            if remote "$SOURCE" \
                "ssh -o BatchMode=yes $TARGET true" \
                >>"$LOG" 2>&1; then

                printf '%-18s %-18s %-10s\n' \
                    "$SOURCE" "$TARGET" "SUCCESS"

                SUCCESS=$((SUCCESS + 1))

            else

                printf '%-18s %-18s %-10s\n' \
                    "$SOURCE" "$TARGET" "FAILED"

                FAILED=$((FAILED + 1))

            fi

        fi

    done

done

# ==========================================
# Final Summary
# ==========================================

section "SSH CONFIGURATION SUMMARY"

echo "Total SSH Connections : $((SUCCESS + FAILED))"
echo "Successful            : $SUCCESS"
echo "Failed                : $FAILED"
echo "Control Node Key      : $SSH_KEY"
echo "SSH Config            : $SSH_CONFIG"
echo "Log File              : $LOG"

if [[ "$FAILED" -eq 0 && "$SUCCESS" -eq 9 ]]; then

    echo ""

    ok "All 9 SSH connections passed."
    ok "Control node SSH is working."
    ok "Mutual SSH between VMs is working."
    ok "SSH short names are ready."

    section "SSH & NETWORK CONFIGURATION COMPLETED"

    echo "Ready for Part 6 - Configure Kubespray Inventory."

else

    section "SSH CONFIGURATION INCOMPLETE"

    echo "Some SSH connections failed."
    echo "Check the log file: $LOG"

    exit 1

fi

echo """

use command ssh : ssh machine-name 
example : ssh master-01
          ssh worker-01
          ssh worker-02

"""