#!/bin/bash

# 🦔 Hedgii - Your Kawaii Backup Guardian
# The adorable yet secure backup solution with multi-sync support

set -euo pipefail
umask 077

STAGING_DIR=""
ENCRYPTED_FILE=""
AGE_PARTIAL=""      # age archive being written, not validated yet
unset AGE_IDENTITY  # if the caller exports it, bash would also export the key assigned below
set +a              # same thing for every variable with "bash -a"
AGE_IDENTITY=""     # age private key in use (control key, or the one given to verify): memory only
INTERRUPTIBLE=""    # set in the backup process of the age mode (see run_interruptible)
RUN_RECORD=""       # age mode: file that describes this run while it lives (see start_run_record)
RUN_TMP=""          # age mode: directory of the temporary files of this run, removed with staging
SYNC_COPY=""        # copy of the archive in the OneDrive sync folder
cleanup_on_exit() {
    if [[ -n "$INTERRUPTIBLE" ]]; then
        trap '' INT TERM HUP    # a second signal must not stop the cleanup (rm inherits this)
    fi
    AGE_IDENTITY=""
    if [[ -n "$AGE_PARTIAL" ]]; then
        rm -f "$AGE_PARTIAL"
    fi
    if [[ -n "$SYNC_COPY" ]]; then
        rm -f "$SYNC_COPY" "$SYNC_COPY.partial"
    fi
    if [[ -n "${STAGING_DIR:-}" ]]; then
        rm -rf "$STAGING_DIR" "$STAGING_DIR.lists" "$STAGING_DIR.tmp"
    fi
    if [[ -n "$RUN_RECORD" && ! -e "${STAGING_DIR:-/nonexistent}" ]]; then
        rm -f "$RUN_RECORD"
    fi
}
trap cleanup_on_exit EXIT

# Exit codes
EXIT_CONFIG_ERROR=1
EXIT_COLLECT_FAILED=2
EXIT_COMPRESS_FAILED=3
EXIT_UPLOAD_FAILED=4
EXIT_ALREADY_RUNNING=5
EXIT_VERIFY_FAILED=6
EXIT_NO_SPACE=7
EXIT_INCOMPLETE=8

# Single source of truth: the version file, next to the script in a checkout,
# or in /usr/local/share/hedgii once installed by install.sh
hedgii_version() {
    local dir f
    dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
    for f in "$dir/version" /usr/local/share/hedgii/version; do
        if [[ -r "$f" ]]; then
            tr -d '[:space:]' < "$f"
            return 0
        fi
    done
    echo "unknown"
}
HEDGII_VERSION=$(hedgii_version)

# Configuration
CONFIG_FILE="${HEDGII_CONFIG_FILE:-/etc/hedgii/hedgii_config.json}"
DATE=$(date +%Y%m%d_%H%M%S)
LOG_FILE="${HEDGII_LOG_FILE:-/var/log/hedgii/hedgii_$DATE.log}"

# Create log directory
mkdir -p "$(dirname "$LOG_FILE")"

# Colors for kawaii output
PINK='\033[1;35m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
RED='\033[1;31m'
BLUE='\033[1;34m'
NC='\033[0m'

# Kawaii logging function
# Kawaii logging function - ULTRA ROBUST VERSION
hedgii_log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # Message propre pour le fichier (sans couleurs)
    local clean_message="[$timestamp] 🦔 [$level] $message"

    # Message avec couleurs pour le terminal (seulement si c'est un terminal)
    if [[ -t 1 ]]; then
        case "$level" in
            "INFO")   echo -e "${GREEN}🦔 [INFO]${NC} $message" ;;
            "WARN")   echo -e "${YELLOW}⚠️  [WARN]${NC} $message" ;;
            "ERROR")  echo -e "${RED}💥 [ERROR]${NC} $message" ;;
            "KAWAII") echo -e "${PINK}✨ [HEDGII]${NC} $message" ;;
        esac
    else
        # Pas de couleurs si pas un terminal
        case "$level" in
            "INFO")   echo "🦔 [INFO] $message" ;;
            "WARN")   echo "⚠️  [WARN] $message" ;;
            "ERROR")  echo "💥 [ERROR] $message" ;;
            "KAWAII") echo "✨ [HEDGII] $message" ;;
        esac
    fi

    # Toujours écrire proprement dans le fichier log
    echo "$clean_message" >> "$LOG_FILE"
}

# ---- Encryption mode ----
# gpg: symmetric, the passphrase file both encrypts and decrypts (default, historical mode)
# age: post-quantum public keys (ML-KEM-768 + X25519). The private key never touches this machine.
AGE_MIN_VERSION="1.3.1"

# Prints gpg or age. Anything else is an error: never a silent fallback to another mode.
get_encryption() {
    local mode
    mode=$(jq -r 'if (.settings | type) == "object" and (.settings | has("encryption"))
        then (.settings.encryption | if type == "string" then . else tojson end) else "gpg" end' "$CONFIG_FILE" 2>/dev/null) || {
        hedgii_log "ERROR" "Cannot read $CONFIG_FILE (invalid JSON?)" >&2
        return 1
    }
    case "$mode" in
        gpg|age) echo "$mode" ;;
        *) hedgii_log "ERROR" "Unknown settings.encryption '$mode' (expected \"gpg\" or \"age\")" >&2; return 1 ;;
    esac
}

# require_age <binary...>: each one is installed and recent enough for post-quantum keys. Debian 13
# ships age 1.2.1, and age and age-keygen can come from two different installs: check them all.
require_age() {
    local bin version
    for bin in "$@"; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            hedgii_log "ERROR" "Missing dependency: $bin (>= $AGE_MIN_VERSION)"
            hedgii_log "INFO" "Install the pinned version: sudo bash scripts/install-age.sh (from the Hedgii checkout)"
            return 1
        fi
        version=$("$bin" --version 2>/dev/null | head -n1) || version=""
        if [[ ! "$version" =~ ^v?([0-9]+(\.[0-9]+)+) ]] \
            || [[ "$(printf '%s\n%s\n' "$AGE_MIN_VERSION" "${BASH_REMATCH[1]}" | sort -V | head -n1)" != "$AGE_MIN_VERSION" ]]; then
            hedgii_log "ERROR" "$(command -v "$bin") is version '${version:-unknown}', post-quantum keys need $AGE_MIN_VERSION or later"
            hedgii_log "INFO" "Install the pinned version: sudo bash scripts/install-age.sh (from the Hedgii checkout)"
            return 1
        fi
    done
}

# Read settings.age_recipients_file into AGE_RECIPIENTS. Only post-quantum public keys are accepted.
# Error messages never quote the file: a rejected line may be a secret.
AGE_RECIPIENTS=()
load_age_recipients() {
    local file line number=0 secrets known
    AGE_RECIPIENTS=()
    file=$(jq -r '.settings.age_recipients_file // "/etc/hedgii/recipients.txt"' "$CONFIG_FILE")
    if [[ ! -f "$file" || ! -r "$file" ]]; then
        hedgii_log "ERROR" "Public key file not found or unreadable: $file (settings.age_recipients_file)"
        return 1
    fi
    # NUL bytes are dropped first, to also see a key in a UTF-16 file. Counted (not grep -q) so that
    # pipefail can't turn a match into a failure.
    secrets=$(tr -d '\000' < "$file" | LC_ALL=C grep -iac 'AGE-SECRET-KEY') || secrets="${secrets:-error}"
    if [[ "$secrets" != 0 ]]; then
        hedgii_log "ERROR" "$file contains a PRIVATE key (AGE-SECRET-KEY): it must never be on this machine"
        hedgii_log "INFO" "Remove it, consider it compromised, generate a new pair elsewhere and only copy the public key (age1pq1...) here"
        return 1
    fi
    if ! tr -d '\000' < "$file" | cmp -s - "$file"; then
        hedgii_log "ERROR" "$file is not a plain text file (saved as UTF-16?)"
        return 1
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        number=$((number + 1))
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ ! "$line" =~ ^age1pq1[023456789acdefghjklmnpqrstuvwxyz]+$ ]]; then
            if [[ "$line" == age1* && "$line" != age1pq1* ]]; then
                hedgii_log "ERROR" "$file line $number: not a post-quantum public key (expected age1pq1..., made by age-keygen -pq)"
            else
                hedgii_log "ERROR" "$file line $number: not a valid post-quantum public key (age1pq1...)"
            fi
            return 1
        fi
        # Real encryption test: age checks the length and the checksum of the key
        if ! age -r "$line" </dev/null >/dev/null 2>&1; then
            hedgii_log "ERROR" "$file line $number: public key refused by age (mistyped or truncated)"
            return 1
        fi
        for known in ${AGE_RECIPIENTS[@]+"${AGE_RECIPIENTS[@]}"}; do
            [[ "$known" == "$line" ]] && continue 2
        done
        AGE_RECIPIENTS+=("$line")
    done < "$file"
    if [[ ${#AGE_RECIPIENTS[@]} -eq 0 ]]; then
        hedgii_log "ERROR" "No public key in $file"
        return 1
    fi
    # Whoever can write this file can make every future backup unreadable for its owner
    if [[ -n "$(find -L "$file" -maxdepth 0 -perm /022 -print 2>/dev/null)" ]]; then
        hedgii_log "WARN" "$file is writable by other users, fix it: chmod 644 $file"
    fi
}

# Short ids of the loaded public keys, to compare with: age-keygen -y KEY | tr -d '\n' | sha256sum
age_recipient_ids() {
    local recipient
    for recipient in "${AGE_RECIPIENTS[@]}"; do
        printf '%s' "$recipient" | sha256sum | cut -c1-16
    done | paste -sd ' ' -
}

# Decrypt an age file on stdout with AGE_IDENTITY. The key goes through a pipe written by a shell
# builtin: no file, no process argument, no environment variable, and no trace with bash -x.
age_decrypt() {
    local rc=0 xtrace=""
    [[ $- == *x* ]] && xtrace=1
    set +x
    age -d -i <(printf '%s\n' "$AGE_IDENTITY") -- "$1" || rc=$?
    [[ -z "$xtrace" ]] || set -x
    return $rc
}

# Create the control key: a single-use key added to the recipients of an archive, to prove right
# away that it decrypts. The private part stays in AGE_IDENTITY, the public part goes to
# AGE_CONTROL_RECIPIENT.
AGE_CONTROL_RECIPIENT=""
age_new_control_key() {
    local rc=0 xtrace=""
    [[ $- == *x* ]] && xtrace=1
    set +x
    ulimit -c 0 2>/dev/null || true    # no core dump: it would hold the key
    AGE_CONTROL_RECIPIENT=""
    AGE_IDENTITY=$(age-keygen -pq 2>/dev/null | grep '^AGE-SECRET-KEY-PQ-1') || rc=1
    if [[ $rc -eq 0 ]]; then
        AGE_CONTROL_RECIPIENT=$(printf '%s\n' "$AGE_IDENTITY" | age-keygen -y 2>/dev/null) || rc=1
    fi
    [[ "$AGE_CONTROL_RECIPIENT" == age1pq1* ]] || rc=1
    [[ $rc -eq 0 ]] || AGE_IDENTITY=""
    [[ -z "$xtrace" ]] || set -x
    return $rc
}

# Name of this machine for file names: letters, digits and "-" only
archive_host() {
    local host
    host=$(hostname 2>/dev/null || uname -n) || host=""
    host=$(printf '%s' "$host" | LC_ALL=C tr -c 'A-Za-z0-9-' '-' | cut -c1-63)
    echo "${host:-unknown}"
}

# Id of this machine and configuration: several ones may share backup_dir (even between machines, on a
# network disk), each has its own state files there
config_id() {
    echo "$(archive_host).$(printf '%s' "$(realpath -m "$CONFIG_FILE")" | sha256sum | cut -c1-8)"
}

# ---- Checksums of the age archives ----
# Without the private key, this is how the server recognizes its archives later (hedgii verify).
# One line per archive in sha256sum format, kept after retention removed the local copy.
checksums_file() {
    echo "$(get_backup_dir)/hedgii_checksums.$(config_id).sha256"
}

file_sha256() { # <file>, or stdin
    local sum
    sum=$(sha256sum < "${1:-/dev/stdin}") || return 1
    sum="${sum%% *}"
    [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || return 1
    echo "$sum"
}

# Written to a new file then renamed: a full disk can't damage the existing one
record_checksum() { # <archive name> <sha256>
    local file tmp
    file=$(checksums_file)
    tmp=$(mktemp "$file.XXXXXX") || return 1
    if { [[ ! -e "$file" ]] || cat "$file" > "$tmp"; } && printf '%s  %s\n' "$2" "$1" >> "$tmp" && mv -f "$tmp" "$file" && [[ -f "$file" ]]; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# Looked for in the files of every configuration: this one may have been renamed or moved
recorded_checksum() { # <archive name>
    local -a files=()
    local file
    for file in "$(get_backup_dir)"/hedgii_checksums.*.sha256; do
        [[ -f "$file" && -r "$file" ]] && files+=("$file")
    done
    [[ ${#files[@]} -gt 0 ]] || return 0
    NAME="$1" awk '$2 == ENVIRON["NAME"] { sum = $1 } END { print sum }' "${files[@]}"
}

# Check dependencies. $1 = "verify": in age mode, only what every archive type needs.
check_dependencies() {
    local encryption="gpg"
    if command -v jq >/dev/null 2>&1 && [[ -f "$CONFIG_FILE" ]]; then
        encryption=$(get_encryption) || exit $EXIT_CONFIG_ERROR
    fi
    local deps=("jq" "gpg" "rsync")
    if [[ "$encryption" == "age" ]]; then
        deps=("jq")
        [[ "${1:-}" == "verify" ]] || deps+=("rsync")
    fi
    # Direct mode decodes rsync's file list with perl (perl-base is essential on Debian)
    if [[ "$(jq -r '.settings.staging_mode // "copy"' "$CONFIG_FILE" 2>/dev/null)" == "direct" ]]; then
        deps+=("perl")
    fi
    local compression_format=$(jq -r '.settings.compression_format // "tar.gz"' "$CONFIG_FILE" 2>/dev/null || echo "tar.gz")

    # Ajouter zip aux dépendances si nécessaire
    if [[ "$compression_format" == "zip" ]]; then
        deps+=("zip")
    fi

    for dep in "${deps[@]}"; do
        if ! command -v "$dep" >/dev/null 2>&1; then
            hedgii_log "ERROR" "Missing dependency: $dep"
            
            # Message d'aide spécifique pour zip sur différents systèmes
            if [[ "$dep" == "zip" ]]; then
                hedgii_log "INFO" "Install zip with:"
                hedgii_log "INFO" "  Debian/Ubuntu: sudo apt install zip"
                hedgii_log "INFO" "  RHEL/CentOS: sudo yum install zip"
                hedgii_log "INFO" "  Arch: sudo pacman -S zip"
            fi
            
            exit $EXIT_CONFIG_ERROR
        fi
    done

    if [[ ! -f "$CONFIG_FILE" ]]; then
        hedgii_log "ERROR" "Config file not found: $CONFIG_FILE"
        hedgii_log "INFO" "Copy config/hedgii_config.json.example to $CONFIG_FILE"
        exit $EXIT_CONFIG_ERROR
    fi

    if [[ "$encryption" == "age" && "${1:-}" != "verify" ]]; then
        require_age age age-keygen || exit $EXIT_CONFIG_ERROR
    fi
}

# Detect available sync clients
detect_sync_clients() {
    local clients=()

    if command -v rclone >/dev/null 2>&1; then
        clients+=("rclone")
    fi

    if command -v onedrive >/dev/null 2>&1; then
        clients+=("onedrive")
    fi

    echo "${clients[@]}"
}

# Get sync method from config
get_sync_method() {
    local sync_method=$(jq -r '.settings.sync_method // "auto"' "$CONFIG_FILE")

    if [[ "$sync_method" == "auto" ]]; then
        # Auto-detect best available client
        local available_clients=($(detect_sync_clients))

        if [[ ${#available_clients[@]} -eq 0 ]]; then
            hedgii_log "ERROR" "No sync clients found (rclone or onedrive)"
            return 1
        fi

        # Prefer onedrive for OneDrive, rclone for others
        local cloud_provider=$(jq -r '.settings.cloud_provider // "onedrive"' "$CONFIG_FILE")

        if [[ "$cloud_provider" == "onedrive" ]] && [[ " ${available_clients[*]} " =~ " onedrive " ]]; then
            echo "onedrive"
        elif [[ " ${available_clients[*]} " =~ " rclone " ]]; then
            echo "rclone"
        else
            echo "${available_clients[0]}"
        fi
    else
        echo "$sync_method"
    fi
}

# --- rclone helpers (single deterministic config file for every call) ---
RCLONE_DEFAULT_CONFIG="/etc/hedgii/rclone.conf"
RCLONE_LEGACY_CONFIG="/root/.config/rclone/rclone.conf"

# Explicit settings.rclone_config wins. Without it, older installs keep working on
# root's own rclone config until it is migrated to /etc/hedgii/rclone.conf.
get_rclone_config() {
    local cfg
    cfg=$(jq -r '.settings.rclone_config // empty' "$CONFIG_FILE")
    if [[ -n "$cfg" ]]; then
        echo "$cfg"
    elif [[ ! -f "$RCLONE_DEFAULT_CONFIG" && -f "$RCLONE_LEGACY_CONFIG" ]]; then
        echo "$RCLONE_LEGACY_CONFIG"
    else
        echo "$RCLONE_DEFAULT_CONFIG"
    fi
}

get_rclone_timeout() {
    local t
    t=$(jq -r '.settings.rclone_timeout // 60' "$CONFIG_FILE")
    [[ "$t" =~ ^[0-9]+$ ]] || t=60
    echo "$t"
}

get_rclone_remote() {
    jq -r '.settings.rclone_remote // "onedrive:hedgii-backups/"' "$CONFIG_FILE"
}

# Run rclone with the configured config file
hedgii_rclone() {
    rclone --config "$(get_rclone_config)" "$@"
}

# Offer to migrate /root/.config/rclone/rclone.conf to the Hedgii config
migrate_rclone_config() {
    local cfg legacy="$RCLONE_LEGACY_CONFIG"
    cfg=$(jq -r '.settings.rclone_config // empty' "$CONFIG_FILE")
    cfg="${cfg:-$RCLONE_DEFAULT_CONFIG}"
    [[ -f "$cfg" ]] && return 0
    [[ -f "$legacy" ]] || return 0

    hedgii_log "WARN" "rclone config not found at $cfg, but $legacy exists"
    if [[ -t 0 ]]; then
        local answer
        read -r -p "Copy $legacy to $cfg? [Y/n] " answer
        if [[ ! "$answer" =~ ^[Nn] ]]; then
            mkdir -p "$(dirname "$cfg")"
            cp "$legacy" "$cfg"
            chown root:root "$cfg" 2>/dev/null || true
            chmod 600 "$cfg"
            hedgii_log "INFO" "✅ rclone config copied to $cfg"
            return 0
        fi
    else
        hedgii_log "INFO" "Run interactively to migrate: sudo cp $legacy $cfg && sudo chmod 600 $cfg"
    fi
    return 0
}

# Exact remote name match (no substring / regex matching)
rclone_remote_exists() {
    local remote_name="${1%%:*}" remotes
    # Not "| grep -q": it stops at the first match, and rclone, killed while writing the next remote, made
    # the whole pipe fail. Nor <<<, a temporary file with older bash: /tmp may be full.
    remotes=$'\n'$(hedgii_rclone listremotes 2>/dev/null)$'\n' || return 1
    [[ "$remotes" == *$'\n'"$remote_name:"$'\n'* ]]
}

# Detect expired tokens in rclone output and print the reconnect command
rclone_explain_failure() {
    local output="$1" remote="$2"
    local remote_name="${remote%%:*}"
    if echo "$output" | grep -Eqi 'invalid_grant|token expired|expired token|401|unauthorized'; then
        hedgii_log "ERROR" "🔑 The OAuth token for '$remote_name' is expired or revoked"
        hedgii_log "INFO" "Reconnect with: rclone config reconnect ${remote_name}: --config $(get_rclone_config)"
        hedgii_log "INFO" "Google Drive: apps left in 'Testing' mode expire every 7 days (see README)"
    fi
}

# Write probe: upload, read back, delete on the configured remote
rclone_write_test() {
    local remote="$1"
    local timeout_s probe_name probe_local probe_remote out rc=0 content
    timeout_s=$(get_rclone_timeout)
    [[ "$remote" == */ || "$remote" == *: ]] || remote="$remote/"
    probe_name=".hedgii-probe-$(date +%Y%m%d_%H%M%S)"
    probe_remote="${remote}${probe_name}"
    probe_local=$(mktemp)
    content="hedgii-probe-$$-$RANDOM"
    echo "$content" > "$probe_local"

    if ! out=$(timeout "$timeout_s" rclone --config "$(get_rclone_config)" copyto "$probe_local" "$probe_remote" 2>&1); then
        hedgii_log "ERROR" "❌ Cannot write to $remote: $out"
        rclone_explain_failure "$out" "$remote"
        rm -f "$probe_local"
        return 1
    fi

    if ! out=$(timeout "$timeout_s" rclone --config "$(get_rclone_config)" cat "$probe_remote" 2>&1) || [[ "$out" != "$content" ]]; then
        hedgii_log "ERROR" "❌ Probe file written but could not be read back from $remote: $out"
        rclone_explain_failure "$out" "$remote"
        rc=1
    fi

    timeout "$timeout_s" rclone --config "$(get_rclone_config)" deletefile "$probe_remote" >/dev/null 2>&1 \
        || hedgii_log "WARN" "Could not delete probe file $probe_remote"
    rm -f "$probe_local"
    return $rc
}

# Test the configured rclone remote (exact name + write access)
test_rclone_remote() {
    local remote cfg
    remote=$(get_rclone_remote)
    cfg=$(get_rclone_config)
    migrate_rclone_config

    if [[ ! -f "$cfg" ]]; then
        hedgii_log "ERROR" "rclone config not found: $cfg"
        hedgii_log "INFO" "Run: sudo hedgii setup-rclone"
        return 1
    fi
    if ! rclone_remote_exists "$remote"; then
        hedgii_log "ERROR" "rclone remote '${remote%%:*}' not found in $cfg"
        hedgii_log "INFO" "Available remotes: $(hedgii_rclone listremotes 2>/dev/null | tr '\n' ' ')"
        hedgii_log "INFO" "Run: sudo hedgii setup-rclone"
        return 1
    fi
    hedgii_log "INFO" "Testing write access on $remote (timeout $(get_rclone_timeout)s)..."
    if rclone_write_test "$remote"; then
        hedgii_log "INFO" "✅ rclone remote $remote is readable and writable"
        return 0
    fi
    return 1
}

# Guided rclone setup (headless friendly)
setup_rclone() {
    local cfg
    cfg=$(get_rclone_config)
    if ! command -v rclone >/dev/null 2>&1; then
        hedgii_log "ERROR" "rclone not installed"
        return 1
    fi
    migrate_rclone_config
    mkdir -p "$(dirname "$cfg")"

    hedgii_log "KAWAII" "🔧 rclone setup (config: $cfg)"
    echo ""
    echo "On a server WITHOUT a browser (headless):"
    echo "  1. In 'rclone config', answer 'n' to \"Use auto config?\""
    echo "  2. On a machine WITH a browser, run:  rclone authorize \"drive\"   (or \"onedrive\")"
    echo "  3. Paste the resulting token back into this terminal"
    echo "Name the remote like settings.rclone_remote (currently: $(get_rclone_remote))"
    echo ""

    rclone config --config "$cfg"
    if [[ -f "$cfg" ]]; then
        chown root:root "$cfg" 2>/dev/null || true
        chmod 600 "$cfg"
    fi
    test_rclone_remote
}

# Setup OneDrive client (abraunegg) - FIXED VERSION
setup_onedrive_client() {
    hedgii_log "KAWAII" "🔄 Setting up OneDrive client (abraunegg)..."

    local onedrive_config_dir="/etc/hedgii/onedrive"
    mkdir -p "$onedrive_config_dir"

    # Check if already configured
    if [[ -f "$onedrive_config_dir/config" ]]; then
        hedgii_log "INFO" "OneDrive client already configured"
        return 0
    fi

    hedgii_log "INFO" "Creating OneDrive configuration..."

    # Get backup directory from config
    local backup_subdir=$(jq -r '.settings.onedrive_backup_dir // "hedgii-backups"' "$CONFIG_FILE")

    cat > "$onedrive_config_dir/config" << EOF
# 🦔 Hedgii OneDrive Configuration - FIXED VERSION
# Compatible with OneDrive Client v2.5+ (abraunegg)
# Generated by Hedgii setup - $(date)

## Local directory to sync with OneDrive
sync_dir = "$onedrive_config_dir/sync"

## Skip file patterns - enhanced for better compatibility
skip_file = "~*|.~*|*.tmp|*.swp|*.partial"

## Log directory
log_dir = "/var/log/hedgii/"

## Only upload changes to OneDrive, do not download from cloud
upload_only = "true"

## Check for nomount
check_nomount = "false"

## Check for nosync
check_nosync = "false"

## Local first sync
local_first = "false"

## Download only mode
download_only = "false"

## Disable GUI notifications
disable_notifications = "true"

## Disable upload validation
disable_upload_validation = "false"

## Enable logging
enable_logging = "true"

## Monitor interval in seconds (default: 300)
monitor_interval = "300"

## Monitor log frequency - controls log message suppression
monitor_log_frequency = "12"

## Monitor fullscan frequency - DOIT RESTER STRING avec guillemets
monitor_fullscan_frequency = "12"

## Sync root files when using sync_list
sync_root_files = "false"

## Skip symbolic links
skip_symlinks = "true"

## Skip dotfiles (.files)
skip_dotfiles = "true"

## Dry run mode
dry_run = "false"

## Classification threshold for "big delete" operations
classify_as_big_delete = "1000"

## TOUTES LES OPTIONS DÉPRÉCIÉES SUPPRIMÉES:
# - min_notify_changes (dépréciée)
# - sync_business_shared_folders (dépréciée) 
# - force_http_2 (dépréciée)
# - single_directory (pas une option config, seulement CLI)
EOF

    # Create sync directory
    mkdir -p "$onedrive_config_dir/sync"

    # Create skip file for exclusions
    cat > "$onedrive_config_dir/skip_file" << 'EOF'
# Skip temporary files
*.tmp
*.temp
*.swp
*.partial
.DS_Store
Thumbs.db
~*
.~*
# Skip common temporary directories
.git/
node_modules/
.cache/
EOF

    chmod 600 "$onedrive_config_dir/config"
    hedgii_log "INFO" "OneDrive configuration created at $onedrive_config_dir"

    hedgii_log "WARN" "⚠️  Manual step required:"
    echo "   Run: sudo onedrive --confdir='$onedrive_config_dir' --auth-files"
    echo "   Then: sudo onedrive --confdir='$onedrive_config_dir' --sync --single-directory='$backup_subdir' --upload-only --dry-run"
    }

# Upload using OneDrive client
upload_with_onedrive() {
    local encrypted_file="$1"
    local onedrive_config_dir="/etc/hedgii/onedrive"
    local sync_dir="$onedrive_config_dir/sync"

    hedgii_log "INFO" "📤 Uploading with OneDrive client..."

    # Check if OneDrive is configured
    if [[ ! -f "$onedrive_config_dir/config" ]]; then
        hedgii_log "ERROR" "OneDrive client not configured"
        return 1
    fi

    # Copy file to sync directory
    local filename=$(basename "$encrypted_file")

    # Get the backup directory from config and create the full path
    local backup_subdir=$(jq -r '.settings.onedrive_backup_dir // "hedgii-backups"' "$CONFIG_FILE")
    local target_dir="$sync_dir/$backup_subdir"

    # Create target directory if it doesn't exist
    if ! mkdir -p "$target_dir"; then
        hedgii_log "ERROR" "Failed to create target directory: $target_dir"
        return 1
    fi

    local sync_file="$target_dir/$filename"
    # Always remove the sync-folder copy, whatever the outcome (cleanup_on_exit when interrupted). It
    # gets its name once complete: the client skips *.partial files.
    SYNC_COPY="$sync_file"
    trap 'rm -f "$sync_file" "$sync_file.partial"; SYNC_COPY=""; trap - RETURN' RETURN

    if cp "$encrypted_file" "$sync_file.partial" && mv -f "$sync_file.partial" "$sync_file"; then
        hedgii_log "INFO" "File copied to sync directory: $sync_file"
    else
        hedgii_log "ERROR" "Failed to copy file to sync directory"
        return 1
    fi

    # Perform sync with retry
    local max_attempts=3
    for attempt in $(seq 1 $max_attempts); do
        hedgii_log "INFO" "Sync attempt $attempt/$max_attempts..."

        if timeout 300 onedrive --confdir="$onedrive_config_dir" \
            --sync --single-directory="$(jq -r '.settings.onedrive_backup_dir // "hedgii-backups"' "$CONFIG_FILE")" \
            --upload-only --no-remote-delete; then

            hedgii_log "INFO" "✅ OneDrive sync completed successfully"

            # Clean up local sync file
            rm -f "$sync_file"
            return 0
        else
            hedgii_log "WARN" "Sync attempt $attempt failed"

            if [[ $attempt -lt $max_attempts ]]; then
                hedgii_log "INFO" "Retrying in 30 seconds..."
                sleep 30
            fi
        fi
    done

    hedgii_log "ERROR" "OneDrive sync failed after $max_attempts attempts"
    return 1
}

# Size in bytes of a file on the remote. Empty when it's missing or when the backend can't tell.
remote_file_size() {
    local remote size
    remote=$(get_rclone_remote)
    size=$(hedgii_rclone lsf --format s "${remote%/}/$1" 2>/dev/null | head -n1) || size=""
    [[ "$size" =~ ^[0-9]+$ ]] && echo "$size"
    return 0
}

# Fails when the remote copy of <local archive> is known to have another size: interrupted upload
# (rclone before 1.63 writes directly under the final name), full remote...
remote_copy_complete() {
    local archive="$1" remote_size="$2" local_size
    local_size=$(stat -c %s "$archive")
    [[ "$remote_size" =~ ^[0-9]+$ && "$remote_size" != "$local_size" ]] || return 0
    hedgii_log "WARN" "The remote copy of $(basename "$archive") is incomplete ($remote_size bytes instead of $local_size)"
    return 1
}

# Upload using rclone
upload_with_rclone() {
    local encrypted_file="$1"
    local rclone_remote=$(get_rclone_remote)

    hedgii_log "INFO" "📤 Uploading with rclone..."
    if [[ "$(get_rclone_config)" == "$RCLONE_LEGACY_CONFIG" ]]; then
        hedgii_log "WARN" "Using legacy rclone config $RCLONE_LEGACY_CONFIG; migrate with: sudo hedgii setup-rclone"
    fi

    # Check if rclone remote is configured (exact match)
    if ! rclone_remote_exists "$rclone_remote"; then
        hedgii_log "ERROR" "rclone remote not configured: $rclone_remote (config: $(get_rclone_config))"
        return 1
    fi

    # Upload with retry
    local max_attempts=3
    for attempt in $(seq 1 $max_attempts); do
        hedgii_log "INFO" "Upload attempt $attempt/$max_attempts..."

        local out
        if out=$(hedgii_rclone copy "$encrypted_file" "$rclone_remote" --transfers=1 2>&1); then
            hedgii_log "INFO" "✅ rclone upload completed successfully"

            # Verify upload
            local filename=$(basename "$encrypted_file")
            if hedgii_rclone ls "${rclone_remote%/}/$filename" >/dev/null 2>&1 \
                && remote_copy_complete "$encrypted_file" "$(remote_file_size "$filename")"; then
                hedgii_log "INFO" "Upload verified on remote"
                return 0
            else
                hedgii_log "WARN" "Upload verification failed"
            fi
        else
            hedgii_log "WARN" "Upload attempt $attempt failed: $out"
            rclone_explain_failure "$out" "$rclone_remote"
        fi

        if [[ $attempt -lt $max_attempts ]]; then
            hedgii_log "INFO" "Retrying in 30 seconds..."
            sleep 30
        fi
    done

    hedgii_log "ERROR" "rclone upload failed after $max_attempts attempts"
    return 1
}

# Smart upload function that chooses the best method
smart_upload_to_cloud() {
    local encrypted_file="$1"
    local sync_method
    if ! sync_method=$(get_sync_method); then
        hedgii_log "ERROR" "Could not determine sync method: ${sync_method:-see previous error}"
        return 1
    fi

    hedgii_log "KAWAII" "🌥️ Using sync method: $sync_method"

    case "$sync_method" in
        "onedrive")
            if command -v onedrive >/dev/null 2>&1; then
                upload_with_onedrive "$encrypted_file"
            else
                hedgii_log "ERROR" "OneDrive client not installed"
                return 1
            fi
            ;;
        "rclone")
            if command -v rclone >/dev/null 2>&1; then
                upload_with_rclone "$encrypted_file"
            else
                hedgii_log "ERROR" "rclone not installed"
                return 1
            fi
            ;;
        *)
            hedgii_log "ERROR" "Unknown sync method: $sync_method"
            return 1
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Extra destinations: a second copy, sent less often, that this server can't delete (S3 bucket with
# Object Lock). Hedgii only ever writes there: it never reads or lists, deletes nothing, and leaves no
# test file. (rclone may ask to drop its own upload when it fails, which the key of the bucket refuses.)
# ---------------------------------------------------------------------------
FAILED_DESTINATIONS=()
HELD_ARCHIVE=""     # archive of this run that a destination did not get: local retention keeps it

# Says why a list of extra destinations that is in the file is not the one in use: without it, a server
# would do without its second copy and not know it. When a key is written twice, jq keeps the last one.
# Only names count, and those that start with "_" are notes, or settings put aside.
ignored_destinations() {
    local about='def about: map(strings) | any(.[]; test("extra.*dest"; "i")) and all(.[]; startswith("_") | not);'
    grep -qi 'extra.*dest' "$CONFIG_FILE" || return 0
    if [[ "$(jq -c --stream "$about"'select(length == 2) | .[0] | select(about)' "$CONFIG_FILE" | sort)" \
        != "$(jq -c "$about"'tostream | select(length == 2) | .[0] | select(about)' "$CONFIG_FILE" | sort)" ]]; then
        echo "a setting or a block is written twice in $CONFIG_FILE, only the last one counts"
        return 0
    fi
    jq -r "$about"'[paths | select(about) | select(.[-1] | strings | test("extra.*dest"; "i")) | select(. != ["settings", "extra_destinations"]) | map(tostring) | join(".")]
        | select(. != []) | "unknown setting \(join(", ")): it must be settings.extra_destinations"' "$CONFIG_FILE"
}

# A setting that is not a list counts for one, that load_destination refuses
listed_destinations() {
    jq '.settings.extra_destinations // [] | if type == "array" then length else 1 end' "$CONFIG_FILE"
}

# One more when ignored_destinations has something to say
extra_destinations_count() {
    local count
    count=$(listed_destinations) || return 1
    [[ -z "$(ignored_destinations)" ]] || count=$((count + 1))
    echo "$count"
}

# Reads destination number <index> into DEST_*. Fails and says why when its configuration is wrong.
load_destination() { # <index>
    local problem
    DEST_NAME=$(jq -r --argjson i "$1" '.settings.extra_destinations | arrays | .[$i] | objects | .name | strings
        | select(test("\\A[A-Za-z0-9_-]+\\z"))' "$CONFIG_FILE") || DEST_NAME=""
    DEST_NAME="${DEST_NAME:-extra_destinations[$1]}"
    if [[ $1 -ge $(listed_destinations) ]]; then
        hedgii_log "ERROR" "Extra destination $DEST_NAME: $(ignored_destinations)"
        return 1
    fi
    problem=$(jq -r --argjson i "$1" '
        def folder: gsub("/+"; "/") | rtrimstr("/");
        (.settings.rclone_remote // "onedrive:hedgii-backups/") as $main
        | .settings.extra_destinations as $all
        | if ($all | type) != "array" then "must be a list: [{...}]" else $all[$i]
        | if type != "object" then "must be an object: {...}"
          elif (.name | type) != "string" or (.name | test("\\A[A-Za-z0-9][A-Za-z0-9_-]{0,39}\\z") | not)
            then "name must be made of letters, digits, - and _ (40 at most)"
          elif .name as $n | [$all[] | objects | select(.name == $n)] | length > 1 then "the name \(.name) is used twice"
          elif keys - ["append_only", "every_days", "name", "rclone_remote", "storage_class"] != []
            then "unknown option: \(keys - ["append_only", "every_days", "name", "rclone_remote", "storage_class"] | join(", "))"
          elif (.every_days | type) != "number" or .every_days < 1 or .every_days > 3650 or .every_days != (.every_days | floor)
            then "every_days must be a whole number of days, 1 or more"
          elif .append_only != true
            then "append_only must be true: an ordinary second destination, that Hedgii would also purge and verify, is not supported"
          elif (.rclone_remote | type) != "string" or (.rclone_remote | test("\\A[A-Za-z0-9_][^:\\n]*:[^\\n]*\\z") | not)
            then "rclone_remote must look like remote:bucket/folder/"
          elif (.rclone_remote | folder) == ($main | folder)
            then "rclone_remote is the folder of the main destination, whose old archives are deleted"
          elif .storage_class != null and ((.storage_class | type) != "string" or (.storage_class | test("\\A[A-Z][A-Z0-9_]*\\z") | not))
            then "storage_class must look like GLACIER"
          else "" end end' "$CONFIG_FILE") || problem="cannot be read"
    if [[ -n "$problem" ]]; then
        hedgii_log "ERROR" "Extra destination $DEST_NAME: $problem"
        return 1
    fi
    { IFS= read -r DEST_REMOTE; read -r DEST_DAYS; read -r DEST_CLASS; } < <(
        jq -r --argjson i "$1" '.settings.extra_destinations[$i] | .rclone_remote, (.every_days | floor), (.storage_class // "")' "$CONFIG_FILE")
}

destination_usable() {
    if ! command -v rclone >/dev/null 2>&1; then
        hedgii_log "ERROR" "Extra destination $DEST_NAME: rclone is not installed"
        return 1
    fi
    if ! rclone_remote_exists "$DEST_REMOTE"; then
        hedgii_log "ERROR" "Extra destination $DEST_NAME: rclone remote '${DEST_REMOTE%%:*}' not found in $(get_rclone_config)"
        return 1
    fi
}

# State files, one per configuration and destination: "<date> <size> <archive>" of the last send and where it
# went, and the name of the archive that is due and not sent yet
sent_file() { echo "$(get_backup_dir)/hedgii_sent.$(config_id).$DEST_NAME"; }
waiting_file() { echo "$(get_backup_dir)/hedgii_waiting.$(config_id).$DEST_NAME"; }

# Whole days, without the time: a run that starts a minute earlier than last week's is not early
day_number() { # <date>
    local seconds
    [[ "$1" =~ ^[0-9]{4}-?[0-9]{2}-?[0-9]{2}$ ]] || return 1
    seconds=$(date -u -d "$1" +%s 2>/dev/null) || return 1
    echo $((seconds / 86400))
}

# Reads the last send to DEST_NAME: DEST_SENT (empty: unknown), DEST_SIZE, DEST_ARCHIVE, and DEST_LEFT, the
# number of days until the next one. Unknown, in the future or to another place: due, a duplicate is better
# than a hole.
read_last_send() {
    local file last today remote=""
    file=$(sent_file)
    DEST_SENT="" DEST_SIZE="" DEST_ARCHIVE="" DEST_LEFT=0
    [[ -f "$file" && -r "$file" ]] || return 0
    { read -r DEST_SENT DEST_SIZE DEST_ARCHIVE && IFS= read -r remote; } < "$file" || true
    today=$(day_number "${DATE%%_*}")
    if [[ "$remote" != "$DEST_REMOTE" ]] || ! last=$(day_number "$DEST_SENT") || [[ $last -gt $today ]]; then
        DEST_SENT=""
        return 0
    fi
    DEST_LEFT=$((last + DEST_DAYS - today))
}

record_send() { # <archive>
    local file tmp
    file=$(sent_file)
    tmp=$(mktemp "$file.XXXXXX") || return 1
    if printf '%s\n' "$(date -d "${DATE%%_*}" +%F) $(stat -c %s "$1") $(basename "$1")" "$DEST_REMOTE" > "$tmp" && mv -fT "$tmp" "$file"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

send_to_destination() { # <archive>
    local attempt out target="$DEST_REMOTE"
    destination_usable || return 1
    [[ "$target" == */ || "$target" == *: ]] || target+="/"
    # The key of a locked bucket can only write. Without the first four options rclone also reads or
    # lists, and fails (403), sometimes after a complete upload: each attempt then leaves a locked copy.
    local -a options=(--s3-no-check-bucket --s3-no-head --no-check-dest --multi-thread-streams 0 --retries 1)
    [[ -z "$DEST_CLASS" ]] || options+=(--s3-storage-class "$DEST_CLASS")
    for attempt in 1 2 3; do
        hedgii_log "INFO" "📤 Sending to $DEST_NAME, attempt $attempt/3..."
        out=$(hedgii_rclone copyto "$1" "$target$(basename "$1")" "${options[@]}" 2>&1) && return 0
        hedgii_log "WARN" "Attempt $attempt to $DEST_NAME failed: $out"
        [[ $attempt -eq 3 ]] || sleep 30
    done
    return 1
}

# Sends <archive> to every extra destination that is due. FAILED_DESTINATIONS gets the names of those
# that did not receive it.
send_to_extra_destinations() { # <archive>
    local count i file name size
    name=$(basename "$1")
    size=$(stat -c %s "$1")
    count=$(extra_destinations_count) || return 1
    # A destination removed from the configuration no longer holds an archive back
    for file in "$(get_backup_dir)/hedgii_waiting.$(config_id)."*; do
        [[ -e "$file" ]] || continue
        jq -e --arg name "${file##*.}" '.settings.extra_destinations // [] | type != "array" or any(.[] | objects; .name == $name)' \
            "$CONFIG_FILE" >/dev/null || rm -f "$file"
    done
    for ((i = 0; i < count; i++)); do
        if ! load_destination "$i"; then
            FAILED_DESTINATIONS+=("$DEST_NAME")
            # An incomplete archive does not take the place of a complete one
            if [[ ${#INCOMPLETE[@]} -eq 0 ]]; then
                HELD_ARCHIVE="$name"
                echo "$name" > "$(waiting_file)" || true
            fi
            continue
        fi
        read_last_send
        if [[ $DEST_LEFT -gt 0 ]]; then
            rm -f "$(waiting_file)"    # left by a mistake in the configuration, corrected since
            hedgii_log "INFO" "Extra destination $DEST_NAME: next send in $DEST_LEFT day(s)"
            continue
        fi
        if [[ ${#INCOMPLETE[@]} -gt 0 ]]; then
            hedgii_log "WARN" "Extra destination $DEST_NAME: nothing sent, this backup is incomplete. It will get the next complete one"
            continue
        fi
        # Before the send: "hedgii prune" must know even if this run stops here
        echo "$name" > "$(waiting_file)" || hedgii_log "WARN" "Cannot write $(waiting_file)"
        if send_to_destination "$1"; then
            hedgii_log "INFO" "✅ Sent to $DEST_NAME, next send in $DEST_DAYS day(s)"
            record_send "$1" || hedgii_log "ERROR" "Cannot write $(sent_file): the next backup will be sent to $DEST_NAME again"
            rm -f "$(waiting_file)"
            if [[ "$DEST_SIZE" =~ ^[1-9][0-9]{0,15}$ && $((size * 2)) -lt $DEST_SIZE ]]; then
                hedgii_log "ERROR" "Extra destination $DEST_NAME: this archive is much smaller than the previous one ($(human_size "$size") instead of $(human_size "$DEST_SIZE")). It was sent, but check that nothing is missing from the backup"
            fi
        else
            FAILED_DESTINATIONS+=("$DEST_NAME")
            HELD_ARCHIVE="$name"
            hedgii_log "ERROR" "Extra destination $DEST_NAME: $name could not be sent. It is kept here until a newer one gets there"
        fi
    done
    return 0
}

# Is this local archive still waited for by an extra destination, of any configuration that shares backup_dir?
is_waited_for() { # <archive name>
    [[ "$1" == "$HELD_ARCHIVE" ]] || grep -qxF -- "$1" "$(get_backup_dir)"/hedgii_waiting.* 2>/dev/null
}

show_extra_destinations() {
    local count i line
    count=$(extra_destinations_count)
    for ((i = 0; i < count; i++)); do
        load_destination "$i" || continue
        destination_usable || true
        read_last_send
        line="Extra destination $DEST_NAME ($DEST_REMOTE): "
        if [[ -n "$DEST_SENT" ]]; then
            line+="last sent $DEST_SENT ($DEST_ARCHIVE)"
        else
            line+="never sent"
        fi
        if [[ $DEST_LEFT -gt 0 ]]; then
            hedgii_log "INFO" "$line, next send in $DEST_LEFT day(s)"
        elif [[ $DEST_LEFT -ge -1 ]]; then
            hedgii_log "INFO" "$line, due at the next backup"
        else
            hedgii_log "WARN" "$line, $((-DEST_LEFT)) days late"
        fi
        [[ ! -s "$(waiting_file)" ]] || hedgii_log "WARN" "Extra destination $DEST_NAME: the last send did not succeed, $(head -n1 "$(waiting_file)") is kept here"
    done
}

# Test sync clients
test_sync_clients() {
    hedgii_log "KAWAII" "🧪 Testing sync clients..."

    local available_clients=($(detect_sync_clients))

    if [[ ${#available_clients[@]} -eq 0 ]]; then
        hedgii_log "ERROR" "No sync clients available"
        return 1
    fi

    hedgii_log "INFO" "Available sync clients: ${available_clients[*]}"

    local rclone_failed=0
    # Test each available client
    for client in "${available_clients[@]}"; do
        case "$client" in
            "rclone")
                hedgii_log "INFO" "Testing rclone..."
                if rclone version >/dev/null 2>&1; then
                    if ! test_rclone_remote; then
                        rclone_failed=1
                    fi
                else
                    hedgii_log "WARN" "⚠️ rclone has issues"
                    rclone_failed=1
                fi
                ;;
            "onedrive")
                hedgii_log "INFO" "Testing OneDrive client..."
                if onedrive --version >/dev/null 2>&1; then
                    hedgii_log "INFO" "✅ OneDrive client working"

                    local config_dir="/etc/hedgii/onedrive"
                    if [[ -f "$config_dir/config" ]]; then
                        hedgii_log "INFO" "✅ OneDrive configured"
                    else
                        hedgii_log "WARN" "⚠️ OneDrive not configured"
                    fi
                else
                    hedgii_log "WARN" "⚠️ OneDrive client has issues"
                fi
                ;;
        esac
    done

    local count i
    count=$(extra_destinations_count)
    for ((i = 0; i < count; i++)); do
        if load_destination "$i" && destination_usable; then
            hedgii_log "INFO" "Extra destination $DEST_NAME: not tested, a test file would stay locked there. The first backup is the test"
        else
            rclone_failed=1
        fi
    done

    return $rclone_failed
}

# Exclusive lock: only one hedgii run at a time (exit code 5 if already running)
HEDGII_LOCK_FILE="${HEDGII_LOCK_FILE:-/var/lock/hedgii.lock}"
acquire_lock() {
    if ! command -v flock >/dev/null 2>&1; then
        hedgii_log "ERROR" "flock not found (util-linux), cannot guarantee a single run"
        exit $EXIT_CONFIG_ERROR
    fi
    if ! exec 9>"$HEDGII_LOCK_FILE"; then
        hedgii_log "ERROR" "Cannot open lock file $HEDGII_LOCK_FILE"
        exit $EXIT_CONFIG_ERROR
    fi
    if ! flock -n 9; then
        hedgii_log "ERROR" "Another Hedgii run is already in progress (lock: $HEDGII_LOCK_FILE)"
        exit $EXIT_ALREADY_RUNNING
    fi
}

# Create a private (0700) staging directory unique to this run (never shared between runs)
cleanup_staging() {
    local staging_base=$(jq -r '.settings.staging_dir // "/tmp/hedgii_staging"' "$CONFIG_FILE")

    local staging_dir
    mkdir -p "$(dirname "$staging_base")"
    staging_dir=$(mktemp -d "${staging_base%/}.XXXXXX") || return 1
    chmod 700 "$staging_dir"
    # Direct mode keeps its file lists next to it. Created right now, without -p: staging is often in
    # /tmp, where another user could prepare this directory (links to files of root, false lists).
    if [[ "$(get_staging_mode)" == "direct" ]] && ! mkdir -m 700 "$staging_dir.lists"; then
        hedgii_log "ERROR" "Cannot create $staging_dir.lists" >&2
        rm -rf "$staging_dir"
        return 1
    fi
    hedgii_log "INFO" "Created clean staging directory: $staging_dir" >&2

    echo "$staging_dir"
}

# Temporary file of the current run: may hold secrets (custom commands), so removed even when stopped
run_mktemp() {
    mktemp -p "${RUN_TMP:-${TMPDIR:-/tmp}}" "$@"
}

# age mode: a run that was killed (kill -9, power cut) leaves clear data in its staging directory, and
# a partial archive. Each run writes their paths in backup_dir/hedgii_run.HOST.XXXXXX, locked as long
# as one of its processes lives, for the next one to remove exactly these. The main lock is not
# enough: two configurations may use two locks (HEDGII_LOCK_FILE) and share these directories.
start_run_record() {
    local prefix
    prefix="$(get_backup_dir)/hedgii_run.$(archive_host)"
    mkdir -p "$(get_backup_dir)"
    clean_dead_runs "$prefix"
    if ! RUN_RECORD=$(mktemp "$prefix.XXXXXX") || ! exec 8>>"$RUN_RECORD" || ! flock -w 10 8 2>/dev/null; then
        hedgii_log "WARN" "Cannot write or lock $prefix.*: if this run is killed, its staging directory will stay"
    fi
}

clean_dead_runs() { # <prefix of the records>
    local record staging partial
    for record in "$1".??????; do
        [[ -f "$record" && -O "$record" ]] || continue
        (
            flock -n 7 2>/dev/null || exit 0    # alive (or no usable lock here: leave everything)
            { IFS= read -r staging; IFS= read -r partial; } < "$record" || true
            if [[ -z "$staging" ]]; then
                # Killed before writing it, or being created right now
                [[ -z "$(find "$record" -mmin +60)" ]] || rm -f "$record"
                exit 0
            fi
            hedgii_log "WARN" "Removing what a killed run left: $staging"
            if [[ "$staging" == *.?????? && -d "$staging" && ! -L "$staging" && -O "$staging" ]]; then
                rm -rf "$staging" "$staging.lists" "$staging.tmp"
            fi
            if [[ "$partial" == *.age.partial.?????? ]]; then
                rm -f "$partial"
            fi
            rm -f "$record"
        ) 7>> "$record"    # opened for writing: NFS refuses an exclusive lock otherwise
    done
}

# List effective exclusions (global + per-source when an index is given)
get_effective_exclusions() {
    local source_index="${1:-}"
    jq -r '(.exclusions // [])[]' "$CONFIG_FILE"
    if [[ -n "$source_index" ]]; then
        jq -r ".backup_sources[$source_index].exclude // [] | .[]" "$CONFIG_FILE"
    fi
}

# rsync --exclude arguments for a source (global + per-source), into the RSYNC_EXCLUDES array
build_rsync_excludes() {
    RSYNC_EXCLUDES=()
    local pattern
    while IFS= read -r pattern; do
        [[ -n "$pattern" ]] && RSYNC_EXCLUDES+=("--exclude=$pattern")
    done < <(get_effective_exclusions "${1:-}")
    return 0
}

# Dry run of a directory source with its exclusions: prints the total size in bytes.
# With $3, also writes the itemized list ("%i|%n" lines) there. -8 keeps non-ASCII bytes as
# they are; control characters (newline...) are still written as \#ooo, decoded by the caller.
source_dry_run() {
    local source="$1" index="$2" list_file="${3:-/dev/null}" empty out rc=0
    build_rsync_excludes "$index"
    empty=$(run_mktemp -d) && [[ -d "$empty" ]] || return 4    # never compared with "/"
    out=$(LC_ALL=C rsync -a -8 --dry-run --stats --out-format='%i|%n' \
        ${RSYNC_EXCLUDES[@]+"${RSYNC_EXCLUDES[@]}"} "$source/" "$empty/" 2>>"$LOG_FILE") || rc=$?
    rmdir "$empty"
    # 24: a file vanished while rsync was listing (live data), the list holds all the others.
    # 23: some directories can't be read, the list holds the rest: used, but reported by returning 3.
    [[ $rc -eq 0 || $rc -eq 23 || $rc -eq 24 ]] || return 1
    # LC_ALL=C and -a: recent rsync escapes single bytes of UTF-8 names (\#ooo), leaving invalid UTF-8.
    # In a UTF-8 locale, grep would take these lines for binary data and drop them without failing.
    # (No here-string: bash may put it in a temporary file, and fail like an empty list on a full disk.)
    printf '%s\n' "$out" | LC_ALL=C grep -aE '^.{11}\|' > "$list_file" || true
    if [[ "$list_file" != /dev/null ]]; then
        # Really all there? A list cut short means files missing from the backup.
        [[ "$(wc -l < "$list_file")" == "$(printf '%s\n' "$out" | LC_ALL=C grep -acE '^.{11}\|')" ]] || return 4
    fi
    printf '%s\n' "$out" | sed -n 's/^Total file size: \([0-9,.]*\) bytes.*/\1/p' | tr -d ',.'
    [[ $rc -ne 23 ]] || return 3
}

get_staging_mode() {
    local mode
    mode=$(jq -r '.settings.staging_mode // "copy"' "$CONFIG_FILE")
    case "$mode" in
        copy|direct) echo "$mode" ;;
        *) hedgii_log "WARN" "Unknown staging_mode '$mode', using copy" >&2; echo "copy" ;;
    esac
}

human_size() {
    numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "${1}B"
}

# Fails if <dir> has less than <bytes> x settings.min_free_space_ratio available
require_free_space() {
    local label="$1" dir="$2" bytes="$3" ratio need avail
    ratio=$(jq -r '.settings.min_free_space_ratio // 1.2' "$CONFIG_FILE")
    need=$(awk -v b="$bytes" -v r="$ratio" 'BEGIN { printf "%.0f", b * r }')
    avail=$(df -P -B1 "$dir" | awk 'NR == 2 { print $4 }')
    # Compared in awk (floating point): a large ratio can push "need" past bash's 64-bit integers,
    # where [[ -lt ]] silently wraps around
    if awk -v a="$avail" -v n="$need" 'BEGIN { exit !(a < n) }'; then
        hedgii_log "ERROR" "Not enough free space for $label in $dir: need $(human_size "$need") ($(human_size "$bytes") x $ratio), available $(human_size "$avail")"
        return 1
    fi
    hedgii_log "INFO" "Free space for $label in $dir: $(human_size "$avail") available, $(human_size "$need") needed"
}

# Before collecting anything: estimate the size of the sources (after exclusions) and check that
# staging (copy mode) and backup_dir can hold it. Custom command outputs can't be known in
# advance: they are covered by the second check in check_space_before_archive.
preflight_free_space() {
    local staging_dir="$1" ratio
    ratio=$(jq -r '.settings.min_free_space_ratio // 1.2' "$CONFIG_FILE")
    if awk -v r="$ratio" 'BEGIN { exit !(r <= 0) }'; then
        return 0
    fi

    local total=0 count i source bytes
    count=$(jq '.backup_sources | length' "$CONFIG_FILE")
    for ((i = 0; i < count; i++)); do
        source=$(jq -r ".backup_sources[$i].source" "$CONFIG_FILE")
        if [[ -d "$source" ]]; then
            bytes=$(source_dry_run "$source" "$i") || true
        elif [[ -f "$source" ]]; then
            bytes=$(stat -c %s "$source")
        else
            bytes=0
        fi
        total=$((total + ${bytes:-0}))
    done
    hedgii_log "INFO" "📏 Estimated size of the sources: $(human_size "$total")"

    local backup_dir
    backup_dir=$(get_backup_dir)
    mkdir -p "$backup_dir"
    # The archive is assumed incompressible (worst case)
    if [[ "$(get_staging_mode)" == "copy" ]]; then
        if [[ "$(stat -c %d "$staging_dir")" == "$(stat -c %d "$backup_dir")" ]]; then
            require_free_space "staging copy + archive" "$backup_dir" $((total * 2))
        else
            require_free_space "staging copy" "$staging_dir" "$total" \
                && require_free_space "archive" "$backup_dir" "$total"
        fi
    else
        require_free_space "archive" "$backup_dir" "$total"
    fi
}

# Second check once everything is collected, with the real staging size
check_space_before_archive() {
    local staging_dir="$1" ratio staged
    ratio=$(jq -r '.settings.min_free_space_ratio // 1.2' "$CONFIG_FILE")
    if awk -v r="$ratio" 'BEGIN { exit !(r <= 0) }'; then
        return 0
    fi
    staged=$(du -sb "$staging_dir" | cut -f1)
    require_free_space "archive" "$(get_backup_dir)" $((staged + DIRECT_BYTES))
}

# staging_mode "direct": the source is not copied. A symlink in staging points to it and the
# rsync-filtered file list is kept in <staging>.lists/, so the archive reads files in place with
# the same exclusions as a copy.
DIRECT_BYTES=0
DIRECT_FILES=0
staging_full() {
    hedgii_log "ERROR" "Cannot write the file lists in $1.lists (disk full?): stopping, the backup would lack files. Direct mode needs about 200 bytes per file there: see settings.staging_dir"
    exit $EXIT_NO_SPACE
}

stage_direct_source() {
    local source="$1" dest_relative="$2" staging_dir="$3" source_index="$4"
    local lists_dir="$staging_dir.lists" items bytes list_rc=0
    items=$(mktemp "$lists_dir/items.XXXXXX") || staging_full "$staging_dir"
    bytes=$(source_dry_run "$source" "$source_index" "$items") || list_rc=$?
    [[ $list_rc -ne 4 ]] || staging_full "$staging_dir"
    [[ $list_rc -eq 0 || $list_rc -eq 3 ]] || return 1
    ln -s "$(realpath "$source")" "$staging_dir/$dest_relative"
    # When the destination already exists (a command wrote there, another source inside), the link
    # lands elsewhere and none of the files of this source would be found
    if [[ ! "$staging_dir/$dest_relative" -ef "$source" ]]; then
        hedgii_log "ERROR" "  Destination '$dest_relative' is already used by a command or another source: not possible in direct mode, give $source its own destination"
        return 1
    fi

    # NUL-separated list of "./<dest>/<name>": decodes rsync's \#ooo escapes, skips sockets,
    # FIFOs and devices (tar can't archive them usefully), and counts regular files for the report.
    # zip -@ reads one name per line: with zip, names containing a newline or a carriage return can't
    # be archived.
    local drop_newlines=0 counts files dropped
    [[ "$(jq -r '.settings.compression_format // "tar.gz"' "$CONFIG_FILE")" == "zip" ]] && drop_newlines=1
    counts=$(perl -e '
        my ($dest, $drop_nl, $out) = @ARGV;
        open(my $fh, ">", $out) or die "$out: $!";
        my ($files, $dropped) = (0, 0);
        while (my $line = <STDIN>) {
            chomp $line;
            my ($item, $name) = split /\|/, $line, 2;
            next unless defined $name && $name ne "./";
            my $type = substr($item, 1, 1);
            next if $type eq "S" || $type eq "D";
            $name =~ s/\\#([0-7]{3})/chr(oct($1))/ge;
            if ($drop_nl && $name =~ /[\r\n]/) { $dropped++; next; }
            $files++ if $type eq "f";
            print $fh "./$dest/$name\0";
        }
        close($fh) or die "$out: $!";    # a full disk may only show up here
        print "$files $dropped\n";
    ' -- "$dest_relative" "$drop_newlines" "$lists_dir/$source_index.list" < "$items" 2>>"$LOG_FILE") || staging_full "$staging_dir"
    read -r files dropped <<<"$counts"
    if [[ "$dropped" -gt 0 ]]; then
        hedgii_log "ERROR" "  $dropped file name(s) with a newline or a carriage return skipped in $source: ZIP can't store them in direct mode, use tar.gz or copy mode"
    fi
    DIRECT_FILES=$((DIRECT_FILES + files))
    DIRECT_BYTES=$((DIRECT_BYTES + ${bytes:-0}))
    rm -f "$items"
    if [[ $list_rc -ne 0 ]]; then
        hedgii_log "ERROR" "  Some directories of $source can't be read (see log): the rest is backed up"
        return 1
    fi
}

# Where a source or a command output goes in staging, into SAFE_DESTINATION. Not always where the
# configuration says:
# - through a symbolic link (web/uploads, when the source of "web" holds a link "uploads") or "..", the
#   data would be missing from the archive, and written into the live files;
# - in direct mode, a source can't be linked where something already is.
# The data is then saved in another folder of the archive, and it is said loudly.
SAFE_DESTINATION=""
RELOCATED=()
choose_destination() { # <staging dir> <destination> <other place> <what> [non-empty: must not exist yet]
    local staging_dir="$1" destination="$2" what="$4" must_be_free="${5:-}" root target reason=""
    while [[ "$destination" == ?*/ ]]; do destination="${destination%/}"; done    # "web/" is "web"
    SAFE_DESTINATION="$destination"
    root=$(realpath -m "$staging_dir")
    target=$(realpath -m -s "$root/$destination")    # -s: ".." applied, links not followed
    if [[ "$target" != "$root" && "$target" != "$root/"* ]]; then
        reason="is outside of the backup"
    elif [[ "$(realpath -m "$root/$destination")" != "$target" ]]; then
        reason="goes through a symbolic link of another source"
    elif [[ -n "$must_be_free" && -e "$target" ]]; then
        reason="is already used by a command or another source"
    fi
    [[ -n "$reason" ]] || return 0
    SAFE_DESTINATION="hedgii_relocated/$3"
    RELOCATED+=("$what: in $SAFE_DESTINATION instead of $destination")
    hedgii_log "ERROR" "Destination '$destination' $reason: $what is saved in '$SAFE_DESTINATION'. Give it a destination of its own"
}

# Copy resource intelligently
copy_resource() {
    local source="$1"
    local dest_relative="$2"
    local description="$3"
    local staging_dir="$4"
    local source_index="${5:-}"

    hedgii_log "INFO" "Processing: $description"
    hedgii_log "INFO" "  Source: $source → $dest_relative"

    if [[ ! -e "$source" ]]; then
        hedgii_log "WARN" "Source not found: $source"
        return 1
    fi

    # A file sent to "configs/", or to the directory of another source, goes into it with its name.
    # Its place must be free: it could be a file of the same name, or a link to production.
    local linked=""
    if [[ ! -d "$source" && ( "$dest_relative" == */ || -d "$staging_dir/$dest_relative" ) ]]; then
        dest_relative+="/$(basename "$source")"
        linked=1
    fi
    [[ -d "$source" && "$(get_staging_mode)" == "direct" ]] && linked=1
    choose_destination "$staging_dir" "$dest_relative" "source_$source_index/$(basename "$source")" "$source" "$linked"
    dest_relative="$SAFE_DESTINATION"
    local dest_full="$staging_dir/$dest_relative"
    mkdir -p "$(dirname "$dest_full")"

    if [[ -d "$source" && "$(get_staging_mode)" == "direct" ]]; then
        stage_direct_source "$source" "$dest_relative" "$staging_dir" "$source_index"
    elif [[ -d "$source" ]]; then
        build_rsync_excludes "$source_index"
        local rsync_err rsync_rc=0 vanished
        rsync_err=$(run_mktemp)
        rsync -av ${RSYNC_EXCLUDES[@]+"${RSYNC_EXCLUDES[@]}"} "$source/" "$dest_full/" 2>"$rsync_err" || rsync_rc=$?
        cat "$rsync_err" >&2
        cat "$rsync_err" >> "$LOG_FILE"
        vanished=$(grep -c 'file has vanished' "$rsync_err" || true)
        rm -f "$rsync_err"
        # 24 = "some files vanished before they could be transferred": live data (rotated logs,
        # temp files), everything else was copied
        if [[ $rsync_rc -eq 24 ]]; then
            hedgii_log "WARN" "  ${vanished:-?} file(s) vanished during the copy of $source, left out of the backup"
            rsync_rc=0
        fi
        [[ $rsync_rc -eq 0 ]]
    else
        cp "$source" "$dest_full"
    fi

    if [[ $? -eq 0 ]]; then
        hedgii_log "INFO" "  ✓ Copy successful"
        return 0
    else
        hedgii_log "ERROR" "  ✗ Copy failed"
        return 1
    fi
}

# Execute command with timeout and proper error handling
execute_command_with_timeout() {
    local command="$1"
    local working_dir="$2"
    local timeout="$3"
    local output_file="$4"
    local require_output="${5:-false}"
    local stderr_file="${6:-}"
    local matters="${7:-$require_output}"

    # When the output matters, a failure hidden by a pipe counts (mysqldump | gzip). Not for the others:
    # "... | head" makes the first command fail.
    local pipefail=""
    [[ "$matters" != "true" ]] || pipefail="set -o pipefail"

    # Create a temporary script for the command
    local temp_script temp_stderr
    temp_script=$(run_mktemp)
    temp_stderr=$(run_mktemp)
    cat > "$temp_script" << EOF
#!/bin/bash
$pipefail
cd "$working_dir"
$command
EOF
    chmod +x "$temp_script"

    # Execute with timeout: stdout goes to output file, stderr is captured separately
    # "|| exit_code=$?" keeps set -e from aborting if this is ever called outside an if
    local exit_code=0
    timeout "$timeout" bash "$temp_script" > "$output_file" 2> "$temp_stderr" || exit_code=$?
    rm -f "$temp_script"

    if [[ -s "$temp_stderr" ]]; then
        if [[ $exit_code -eq 0 ]]; then
            hedgii_log "WARN" "  Command wrote to stderr (last 20 lines):"
        else
            hedgii_log "ERROR" "  Command stderr (last 20 lines):"
        fi
        while IFS= read -r line; do
            hedgii_log "INFO" "    $line"
        done < <(tail -n 20 "$temp_stderr")
    fi

    if [[ -n "$stderr_file" ]]; then
        mkdir -p "$(dirname "$stderr_file")"
        cp "$temp_stderr" "$stderr_file"
    fi
    rm -f "$temp_stderr"

    if [[ $exit_code -eq 0 ]]; then
        if [[ -f "$output_file" && -s "$output_file" ]]; then
            local file_size=$(stat -c%s "$output_file")
            hedgii_log "INFO" "  Output size: $(numfmt --to=iec --suffix=B $file_size)"
            return 0
        elif [[ "$require_output" == "true" ]]; then
            hedgii_log "ERROR" "  Command succeeded but produced empty output (require_output is enabled)"
            return 1
        else
            hedgii_log "WARN" "  Command succeeded but no output generated"
            return 0
        fi
    else
        if [[ $exit_code -eq 124 ]]; then
            hedgii_log "ERROR" "  Command timed out after ${timeout}s"
        else
            hedgii_log "ERROR" "  Command failed with exit code $exit_code"
        fi

        return 1
    fi
}

# Execute custom commands before backup
execute_custom_commands() {
    local staging_dir="$1"
    local custom_commands=$(jq -r '.custom_commands // []' "$CONFIG_FILE")

    if [[ "$custom_commands" == "[]" ]]; then
        hedgii_log "INFO" "No custom commands configured"
        return 0
    fi

    local commands_count=$(jq '.custom_commands | length' "$CONFIG_FILE")
    hedgii_log "KAWAII" "🦔 Running $commands_count custom commands to gather special data! ✨"

    local success_count=0
    local failed_count=0

    for i in $(seq 0 $((commands_count - 1))); do
        local command=$(jq -r ".custom_commands[$i].command" "$CONFIG_FILE")
        local description=$(jq -r ".custom_commands[$i].description" "$CONFIG_FILE")
        local output_file=$(jq -r ".custom_commands[$i].output_file" "$CONFIG_FILE")
        local timeout=$(jq -r ".custom_commands[$i].timeout // 300" "$CONFIG_FILE")
        local working_dir=$(jq -r ".custom_commands[$i].working_dir // \"/tmp\"" "$CONFIG_FILE")
        # Not "// true": jq's // treats an explicit false as missing
        local continue_on_error=$(jq -r ".custom_commands[$i] | if has(\"continue_on_error\") then .continue_on_error else true end" "$CONFIG_FILE")

        local default_require="false"
        case "$output_file" in
            *.sql|*.dump|*.archive) default_require="true" ;;
        esac
        local require_output=$(jq -r --arg d "$default_require" ".custom_commands[$i] | if has(\"require_output\") then .require_output else \$d end" "$CONFIG_FILE")
        # Does the backup lack something when this command fails? Yes for dumps and archives, compressed
        # or not. For the types added here, an empty output is not a failure of the command, as before.
        local matters="$require_output"
        if [[ "$(jq -r ".custom_commands[$i] | has(\"require_output\")" "$CONFIG_FILE")" != "true" ]]; then
            case "${output_file,,}" in
                *.sql|*.dump|*.archive|*.rdb|*.bson|*.ldif|*.sqlite|*.sqlite3|*.db) matters="true" ;;
                *.tar|*.tgz|*.zip|*.7z|*.gz|*.zst|*.xz|*.bz2|*.lz4) matters="true" ;;
            esac
        fi
        # An output that may be empty, from a command whose failures still count
        local may_be_empty
        may_be_empty=$(jq -r ".custom_commands[$i].allow_empty // false" "$CONFIG_FILE")
        [[ "$may_be_empty" != "true" ]] || require_output="false"
        local stderr_file=$(jq -r ".custom_commands[$i].stderr_file // empty" "$CONFIG_FILE")
        [[ -n "$stderr_file" ]] && stderr_file="$staging_dir/$stderr_file"

        hedgii_log "INFO" "🔧 Executing: $description"
        hedgii_log "INFO" "  Command: $command"
        hedgii_log "INFO" "  Output: $output_file"
        choose_destination "$staging_dir" "$output_file" "command_$i/$(basename "$output_file")" "$description"
        output_file="$SAFE_DESTINATION"

        # Create output directory in staging
        local output_path="$staging_dir/$(dirname "$output_file")"
        mkdir -p "$output_path"

        # Full output file path
        local full_output_path="$staging_dir/$output_file"

        # Execute command with timeout
        if execute_command_with_timeout "$command" "$working_dir" "$timeout" "$full_output_path" "$require_output" "$stderr_file" "$matters"; then
            hedgii_log "INFO" "  ✓ Command successful"
            success_count=$((success_count + 1))
            if [[ "$matters" == "true" && ! -s "$full_output_path" && "$may_be_empty" != "true" ]]; then
                INCOMPLETE+=("empty output: $description (if it's normal: \"allow_empty\": true on this command)")
            fi
        else
            hedgii_log "ERROR" "  ✗ Command failed"
            failed_count=$((failed_count + 1))
            # Database dumps by default (see require_output). Other commands may fail without consequence.
            [[ "$matters" != "true" ]] || INCOMPLETE+=("failed command: $description")

            if [[ "$continue_on_error" == "false" ]]; then
                hedgii_log "ERROR" "Stopping execution due to failed command"
                return 1
            fi
        fi

        echo "" # Spacing for readability
    done

    hedgii_log "INFO" "Custom commands completed: $success_count success, $failed_count failed"
    return 0
}

# What this backup lacks. It is made and sent anyway, but it must not push out the older archives,
# maybe the only complete ones: retention is suspended, by hand too, until a complete backup.
INCOMPLETE=()
suspension_file() { # one per configuration: they can share backup_dir
    echo "$(get_backup_dir)/hedgii_retention_suspended.$(config_id)"
}

# Prints why retention is suspended, by any configuration that uses this backup_dir. Fails when it isn't.
retention_suspended() {
    local file found=1
    for file in "$(get_backup_dir)"/hedgii_retention_suspended.*; do
        [[ -e "$file" ]] || continue
        found=0
        echo "$(head -n1 "$file" 2>/dev/null) [$file]"
    done
    return $found
}

# Usually a disk that is not mounted: its mount point is still there, empty. Directories don't count
# (lost+found). backup_sources[].allow_empty says that it's normal.
source_unexpectedly_empty() { # <source index> <path>
    [[ -d "$2" && -z "$(find "$2/" -mindepth 1 ! -type d -print -quit 2>/dev/null)" ]] || return 1
    [[ "$(jq -r ".backup_sources[$1].allow_empty // false" "$CONFIG_FILE")" != "true" ]]
}

# The source has files, but none was taken: exclusions that match everything
nothing_taken() { # <source index> <path> <staging dir>
    [[ -d "$2" && "$(jq -r ".backup_sources[$1].allow_empty // false" "$CONFIG_FILE")" != "true" ]] || return 1
    if [[ -f "$3.lists/$1.list" ]]; then
        [[ "$(LC_ALL=C grep -zavc '/$' "$3.lists/$1.list")" -eq 0 ]]    # names of directories end with "/"
    else
        [[ -z "$(find "$3/$SAFE_DESTINATION/" -mindepth 1 ! -type d -print -quit 2>/dev/null)" ]]
    fi
}

# Enhanced process_sources function to include custom commands
process_sources_with_commands() {
    local staging_dir="$1"

    hedgii_log "KAWAII" "🦔 Hedgii is gathering all your precious data! (｡◕‿◕｡)"

    # Execute custom commands first
    if ! execute_custom_commands "$staging_dir"; then
        hedgii_log "ERROR" "Custom commands failed, aborting backup"
        return 1
    fi

    # Then process regular file sources
    local total_sources=$(jq '.backup_sources | length' "$CONFIG_FILE")
    local success_count=0

    for i in $(seq 0 $((total_sources - 1))); do
        local source=$(jq -r ".backup_sources[$i].source" "$CONFIG_FILE")
        local destination=$(jq -r ".backup_sources[$i].destination" "$CONFIG_FILE")
        local description=$(jq -r ".backup_sources[$i].description" "$CONFIG_FILE")

        if ! copy_resource "$source" "$destination" "$description" "$staging_dir" "$i"; then
            INCOMPLETE+=("source missing or not copied entirely: $source")
        elif source_unexpectedly_empty "$i" "$source"; then
            hedgii_log "WARN" "Source is empty: $source (disk not mounted? If it's normal: \"allow_empty\": true)"
            INCOMPLETE+=("empty source: $source")
        elif nothing_taken "$i" "$source" "$staging_dir"; then
            hedgii_log "WARN" "Every file of $source is excluded (if it's normal: \"allow_empty\": true)"
            INCOMPLETE+=("source entirely excluded: $source")
        else
            success_count=$((success_count + 1))
        fi
    done

    hedgii_log "INFO" "Data collection complete: $success_count/$total_sources file sources successful"
    return 0
}

# Generate a comprehensive backup report
generate_backup_report() {
    local staging_dir="$1"
    local report_file="$staging_dir/hedgii_backup_report.txt"

    # age mode only: which private keys can restore this archive
    local encryption_section=""
    if [[ ${#AGE_RECIPIENTS[@]} -gt 0 ]]; then
        encryption_section=$'\n🔐 ENCRYPTION:\n'"age (post-quantum), public key id: $(age_recipient_ids)"$'\n'
    fi
    local relocated_section=""
    if [[ ${#RELOCATED[@]} -gt 0 ]]; then
        relocated_section=$'\n📦 SAVED ELSEWHERE THAN CONFIGURED (see the ERROR lines of the log):\n'"$(printf -- '- %s\n' "${RELOCATED[@]}")"$'\n'
    fi

    # Read by decrypt.sh and verify. (Files that turn out to be unreadable while archiving are not known
    # yet: only the log has them.)
    local incomplete_section="" conclusion="Your data is safe and sound! ✨"
    if [[ ${#INCOMPLETE[@]} -gt 0 ]]; then
        incomplete_section=$'\n⚠️ INCOMPLETE BACKUP, missing when it was made:\n'"$(printf -- '- %s\n' "${INCOMPLETE[@]}")"$'\n'
        conclusion="This backup is INCOMPLETE, see above. An older one may hold what it lacks."
    fi

    hedgii_log "INFO" "Generating kawaii backup report..."

    cat > "$report_file" << EOF
🦔 ===== HEDGII BACKUP REPORT ===== 🦔
Generated: $(date)
Server: $(hostname)
User: $(whoami)
Hedgii Version: $HEDGII_VERSION
${incomplete_section}
🎯 BACKUP SUMMARY:
Staging mode: $(get_staging_mode)
Total files: $(( $(find "$staging_dir" -type f | wc -l) + DIRECT_FILES ))
Total directories: $(find "$staging_dir" -type d | wc -l)
Total size: $(human_size $(( $(du -sb "$staging_dir" | cut -f1) + DIRECT_BYTES )))

📁 BACKUP CONTENTS:
$(find "$staging_dir" -type f -print0 | head -z -n 20 | xargs -0 -r -n1 ls -lh)
${relocated_section}
🔧 CUSTOM COMMANDS EXECUTED:
$(jq -r '.custom_commands[]? | "- " + .description + " → " + .output_file' "$CONFIG_FILE" 2>/dev/null || echo "No custom commands")

🔄 SYNC METHOD:
$(get_sync_method)
${encryption_section}
📋 CONFIGURATION USED:
$(cat "$CONFIG_FILE" | jq '.')

🦔 Hedgii says: ${conclusion}
EOF

    hedgii_log "INFO" "Report generated: hedgii_backup_report.txt"
}

# Encryption side of the archive pipeline: stdin → <output file>
encrypt_stream() {
    local encryption="$1" output="$2" passphrase_file="$3" recipient
    if [[ "$encryption" == "age" ]]; then
        local -a args=(-r "$AGE_CONTROL_RECIPIENT")
        for recipient in "${AGE_RECIPIENTS[@]}"; do
            args+=(-r "$recipient")
        done
        age "${args[@]}" -o "$output"
    else
        gpg --symmetric --cipher-algo AES256 --batch --yes \
            --passphrase-file "$passphrase_file" \
            --output "$output"
    fi
}

# Another name for an archive when its own is taken: hedgii_backup_DATE_HOST_<n>.<extension> ("_"
# can't be in HOST, so HOST_2 is never another machine)
numbered_archive() { # <path> <n>
    local file="${1##*/}"
    echo "${1%/*}/${file%%.*}_$2.${file#*.}"
}

# Last step of an age backup: decrypt the whole archive with the control key, record its checksum,
# and only then give it its final name. The server can't look inside the archive after that, so for
# TAR.GZ the content is listed in the same pass (ZIP can't be read as a stream).
validate_age_archive() {
    local partial="$1" final="$2" sum
    local -a status=()
    # Before the decryption: if the file changes after its control, the checksum tells it
    if ! sum=$(file_sha256 "$partial"); then
        hedgii_log "ERROR" "Cannot compute the checksum of the archive" >&2
        return 1
    fi
    if [[ "$final" == *.tar.gz.age ]]; then
        { age_decrypt "$partial" 2>>"$LOG_FILE" | tar -tzf - >/dev/null 2>>"$LOG_FILE"
          status=("${PIPESTATUS[@]}"); } || true
    else
        { age_decrypt "$partial" 2>>"$LOG_FILE" | cat >/dev/null
          status=("${PIPESTATUS[@]}"); } || true
    fi
    AGE_IDENTITY=""
    if [[ "${status[0]:-1}" -ne 0 ]]; then
        hedgii_log "ERROR" "Control failed: the archive does not decrypt entirely (age exit code ${status[0]:-?})" >&2
        return 1
    fi
    if [[ "${status[1]:-1}" -ne 0 ]]; then
        hedgii_log "ERROR" "Control failed: the decrypted archive is damaged ($(basename "$final"))" >&2
        return 1
    fi
    # Flushed to disk before being announced as safe: some write errors only show up here
    if ! sync "$partial" 2>>"$LOG_FILE"; then
        hedgii_log "ERROR" "Cannot flush the archive to disk" >&2
        return 1
    fi
    # A signal must not leave a final name without its checksum. Not lost: the parent process repeats it.
    [[ -z "$INTERRUPTIBLE" ]] || trap '' INT TERM HUP
    # Never over an existing archive: another configuration may have started within the same second
    local wanted="$final" n=1
    while :; do
        mv -n "$partial" "$final" 2>>"$LOG_FILE" || true
        [[ -e "$partial" ]] || break
        n=$((n + 1))
        if [[ ! -e "$final" || $n -gt 20 ]]; then
            hedgii_log "ERROR" "Cannot rename the archive to $final" >&2
            return 1
        fi
        final=$(numbered_archive "$wanted" "$n")
    done
    if ! record_checksum "$(basename "$final")" "$sum"; then
        hedgii_log "ERROR" "Cannot record the checksum of the archive in $(checksums_file)" >&2
        rm -f "$final"
        return 1
    fi
    AGE_PARTIAL=""
    ENCRYPTED_FILE="$final"
    [[ -z "$INTERRUPTIBLE" ]] || exit_on_signals
    hedgii_log "INFO" "Control passed: archive decrypted entirely with a single-use key, now destroyed (sha256 $sum)" >&2
}

# Encrypt the staging directory with format choice - CORRECTED VERSION
encrypt_staging() {
    local staging_dir="$1"
    local backup_dir=$(jq -r '.settings.backup_dir // "/var/backups/hedgii"' "$CONFIG_FILE")
    local passphrase_file=$(jq -r '.settings.encrypt_passphrase_file' "$CONFIG_FILE")
    local compression_format=$(jq -r '.settings.compression_format // "tar.gz"' "$CONFIG_FILE")
    local encryption
    encryption=$(get_encryption) || return 1

    mkdir -p "$backup_dir"

    local archive_extension
    case "$compression_format" in
        "zip") archive_extension="zip" ;;
        *) archive_extension="tar.gz" ;;
    esac

    ENCRYPTED_FILE=""
    # With the machine: two servers can start within the same second and share a remote folder
    local encrypted_file="$backup_dir/hedgii_backup_${DATE}_$(archive_host).${archive_extension}.${encryption}"
    local output_file="$encrypted_file"
    if [[ "$encryption" == "age" ]]; then
        # Until validate_age_archive renames it, the archive is not a backup
        # (its own name: another configuration may be writing an archive of the same second)
        if ! output_file=$(mktemp "$encrypted_file.partial.XXXXXX"); then
            hedgii_log "ERROR" "Encryption failed: cannot write in $backup_dir" >&2
            return 1
        fi
        AGE_PARTIAL="$output_file"
        [[ -z "$RUN_RECORD" ]] || echo "$output_file" >> "$RUN_RECORD" || true
        # Loaded at the start of the run. Without them (settings changed since), the archive would
        # only be readable with the control key, about to be destroyed.
        if [[ ${#AGE_RECIPIENTS[@]} -eq 0 ]]; then
            hedgii_log "ERROR" "Encryption failed: no public key loaded (settings.encryption changed during the run?)" >&2
            return 1
        fi
        if ! age_new_control_key; then
            hedgii_log "ERROR" "Encryption failed: age-keygen could not create the control key" >&2
            return 1
        fi
    else
        # Take the name (created empty) unless another configuration, started within the same second, has it
        local wanted="$encrypted_file" n=1
        until (set -o noclobber; : > "$encrypted_file") 2>/dev/null; do
            n=$((n + 1))
            if [[ ! -e "$encrypted_file" || $n -gt 20 ]]; then
                hedgii_log "ERROR" "Encryption failed: cannot write $encrypted_file" >&2
                return 1
            fi
            encrypted_file=$(numbered_archive "$wanted" "$n")
        done
        output_file="$encrypted_file"
    fi

    hedgii_log "INFO" "Curling up into a protective ball... 🦔" >&2
    hedgii_log "INFO" "Output file: $(basename "$encrypted_file")" >&2

    # Direct mode: archive an explicit file list (staging content without the source symlinks,
    # plus the filtered lists of the sources) instead of recursing into staging
    local file_list=""
    if [[ -d "$staging_dir.lists" ]]; then
        file_list="$staging_dir.lists/archive.files"   # not *.list: read by the glob below
        # NUL-separated, "./" prefix: same member names as the recursive tar of copy mode
        if ! { (cd "$staging_dir" && find . -mindepth 1 ! -type l -print0) \
            && find "$staging_dir.lists" -maxdepth 1 -name '*.list' -exec cat {} +; } > "$file_list"; then
            hedgii_log "ERROR" "Cannot write the list of files to archive in $staging_dir.lists (disk full?)" >&2
            rm -f "$output_file"
            return 1
        fi
    fi

    local archiver archiver_err
    local -a status=()
    if ! archiver_err=$(run_mktemp); then
        # Without it the archiver doesn't even start, and an empty archive would look fine
        hedgii_log "ERROR" "Cannot create a temporary file (disk full?), nothing archived" >&2
        rm -f "$output_file"
        return 1
    fi
    # PIPESTATUS tells which side failed. The { } || true keeps set -e from exiting before it is read.
    if [[ "$archive_extension" == "zip" ]]; then
        archiver="zip"
        hedgii_log "INFO" "🦔 Creating ZIP archive for Windows compatibility..." >&2
        { if [[ -n "$file_list" ]]; then
            # No -q here: with it, zip drops a listed file that vanished without a word (exit 0).
            # Its "adding:" progress lines are filtered out of the log below.
            (cd "$staging_dir" && tr '\0' '\n' < "$file_list" | zip - -@ 2>>"$archiver_err")
          else
            (cd "$staging_dir" && zip -q -r - . 2>>"$archiver_err")
          fi | encrypt_stream "$encryption" "$output_file" "$passphrase_file" 2>>"$LOG_FILE"
          status=("${PIPESTATUS[@]}"); } || true
    else
        archiver="tar"
        hedgii_log "INFO" "🦔 Creating TAR.GZ archive..." >&2
        # LC_ALL=C: the messages of tar are counted below, and it translates them in other locales
        { if [[ -n "$file_list" ]]; then
            # Direct mode reads live files listed earlier: one that vanished since (rotated log)
            # or can't be read is reported and left out instead of failing the archive
            LC_ALL=C tar -czf - -C "$staging_dir" --no-recursion --null --verbatim-files-from --ignore-failed-read \
                -T "$file_list" 2>>"$archiver_err"
          else
            LC_ALL=C tar -czf - -C "$staging_dir" . 2>>"$archiver_err"
          fi | encrypt_stream "$encryption" "$output_file" "$passphrase_file" 2>>"$LOG_FILE"
          status=("${PIPESTATUS[@]}"); } || true
    fi

    local archive_rc="${status[0]:-1}" encrypt_rc="${status[1]:-1}" skipped
    skipped=$(grep -cE 'Cannot (stat|open|read)|File removed before we read it|name not matched|could not open for reading' \
        "$archiver_err" || true)
    # A file that vanished since the listing is normal (live data). One that is there but can't be read
    # is missing from the backup.
    local unreadable
    # zip writes the reason, then the name on the next line. tar writes both on one line.
    unreadable=$(LC_ALL=C awk '
        /could not open for reading/ && previous !~ /No such file or directory/ { n++ }
        /Cannot (stat|open|read)|Read error/ && !/No such file or directory/ { n++ }
        { previous = $0 }
        END { print n + 0 }' "$archiver_err")
    LC_ALL=C grep -av '^ *adding: ' "$archiver_err" >> "$LOG_FILE" || true
    rm -f "$archiver_err"
    # zip exits 18 when some listed files could not be read: the archive holds all the others
    if [[ "$archiver" == "zip" && "$archive_rc" -eq 18 && "$skipped" -gt 0 && -n "$file_list" ]]; then
        archive_rc=0
    fi
    if [[ "$skipped" -gt 0 && "$archive_rc" -eq 0 ]]; then
        hedgii_log "WARN" "$skipped file(s) vanished or unreadable while archiving, left out of the archive (see log)" >&2
    fi
    # Direct mode: a disk that went away during the run looks like many vanished files
    if [[ "$skipped" -gt 0 && -n "$file_list" ]]; then
        local i source
        for ((i = 0; i < $(jq '.backup_sources | length' "$CONFIG_FILE"); i++)); do
            source=$(jq -r ".backup_sources[$i].source" "$CONFIG_FILE")
            [[ -f "$staging_dir.lists/$i.list" ]] || continue
            if [[ ! -e "$source" ]] || source_unexpectedly_empty "$i" "$source"; then
                INCOMPLETE+=("source lost during the backup: $source")
            fi
        done
    fi
    if [[ "$unreadable" -gt 0 ]]; then
        INCOMPLETE+=("$unreadable unreadable file(s), named in the log")
    fi
    # tar exits 1 when a file changed while it was read (live data in direct mode): the archive
    # is complete and valid, the file is just not a consistent snapshot
    if [[ "$archiver" == "tar" && "$archive_rc" -eq 1 ]]; then
        hedgii_log "WARN" "Some files changed while they were archived (tar exit code 1), see log" >&2
        archive_rc=0
    fi
    # gpg/age first: when it dies, the archiver fails too on the broken pipe. The reverse doesn't
    # happen (it just sees the end of a truncated stream), so a failed archiver means its own error.
    if [[ "$encrypt_rc" -ne 0 ]]; then
        hedgii_log "ERROR" "Encryption failed ($encryption exit code $encrypt_rc), see log for details" >&2
        rm -f "$output_file"
        return 1
    fi
    if [[ "$archive_rc" -ne 0 ]]; then
        hedgii_log "ERROR" "Archive creation failed ($archiver exit code $archive_rc), see log for details" >&2
        rm -f "$output_file"
        return 1
    fi

    if [[ "$encryption" == "age" ]]; then
        if ! validate_age_archive "$output_file" "$encrypted_file"; then
            rm -f "$output_file"
            return 1
        fi
        hedgii_log "INFO" "Encryption successful: $ENCRYPTED_FILE" >&2
        return 0
    fi

    # Full decryption to /dev/null: checks the MDC over the whole file and proves the passphrase works
    # (--list-packets alone needs the passphrase for symmetric files and fails in batch mode)
    if [[ ! -s "$encrypted_file" ]] || ! gpg --batch --quiet --passphrase-file "$passphrase_file" \
        --decrypt "$encrypted_file" >/dev/null 2>>"$LOG_FILE"; then
        hedgii_log "ERROR" "Encrypted file is missing, empty or not a valid GPG file" >&2
        rm -f "$encrypted_file"
        return 1
    fi

    hedgii_log "INFO" "Encryption successful: $encrypted_file" >&2
    ENCRYPTED_FILE="$encrypted_file"
    return 0
}

# ---- Retention / pruning ----
UPLOADED_SUFFIX=".uploaded"

get_backup_dir() {
    jq -r '.settings.backup_dir // "/var/backups/hedgii"' "$CONFIG_FILE"
}

get_retention() {
    # $1 = key, $2 = default
    jq -r --arg k "$1" --arg d "$2" '.retention[$k] // ($d | tonumber)' "$CONFIG_FILE"
}

mark_uploaded() {
    touch "$1$UPLOADED_SUFFIX"
}

# List archives in backup_dir, newest first, .gpg and .age together
list_archives() {
    local backup_dir="$1"
    [[ -d "$backup_dir" ]] || return 0
    find "$backup_dir" -maxdepth 1 -type f \( -name 'hedgii_backup_*.gpg' -o -name 'hedgii_backup_*.age' \) -printf '%T@ %p\n' \
        | sort -rn | cut -d' ' -f2-
}

# Warn about archives that were never successfully uploaded
warn_unsent_archives() {
    local backup_dir="$1" f
    while IFS= read -r f; do
        [[ -z "$f" ]] && continue
        if [[ ! -f "$f$UPLOADED_SUFFIX" ]]; then
            hedgii_log "WARN" "Archive never uploaded (kept): $f"
        fi
    done < <(list_archives "$backup_dir")
}

# Mark unmarked local archives that already exist on the rclone remote (archives made before
# markers existed, or whose post-upload check failed). Not possible with the OneDrive client.
reconcile_uploaded_markers() {
    local backup_dir="$1" f remote_list
    [[ "$(get_sync_method 2>/dev/null)" == "rclone" ]] || return 0
    local -a unmarked=()
    while IFS= read -r f; do
        [[ -n "$f" && ! -f "$f$UPLOADED_SUFFIX" ]] && unmarked+=("$f")
    done < <(list_archives "$backup_dir")
    [[ ${#unmarked[@]} -gt 0 ]] || return 0

    # "size;name" lines. The size matters: once marked, the local copy can be deleted by retention.
    remote_list=$(hedgii_rclone lsf "$(get_rclone_remote)" --files-only --include 'hedgii_backup_*' --format sp --separator ';' 2>/dev/null) || return 0
    local entry
    for f in "${unmarked[@]}"; do
        entry=$(grep -F ";$(basename "$f")" <<<"$remote_list" | grep -Ex "[^;]*;$(basename "$f" | sed 's/[.]/\\./g')") || continue
        if remote_copy_complete "$f" "${entry%%;*}"; then
            mark_uploaded "$f"
            hedgii_log "INFO" "Found on remote, marked as uploaded: $(basename "$f")"
        else
            hedgii_log "WARN" "Kept here, upload it again: rclone copy $f $(get_rclone_remote)"
        fi
    done
}

# age mode: the .gpg archives left are the only ones that restore if the new private key turns out
# to be wrong or lost. Say it before retention removes them.
warn_gpg_leftovers() {
    [[ "$(get_encryption 2>/dev/null)" == "age" ]] || return 0
    local count
    count=$(list_archives "$(get_backup_dir)" | grep -c '\.gpg$' || true)
    [[ "$count" -gt 0 ]] || return 0
    hedgii_log "WARN" "$count .gpg archive(s) left from the gpg mode: retention will delete them like the others. Restore an .age archive with your private key first (or raise retention.local_keep_days), and keep the old passphrase offline until the last one is gone"
}

# Apply local retention policy. $1 = "dry-run" to only list.
prune_local() {
    local mode="${1:-}"
    local backup_dir keep_last keep_days
    backup_dir=$(get_backup_dir)
    [[ "$mode" == "dry-run" ]] || reconcile_uploaded_markers "$backup_dir"
    keep_last=$(get_retention local_keep_last 3)
    keep_days=$(get_retention local_keep_days 7)

    local count=0 removed=0 f now age_days
    now=$(date +%s)
    while IFS= read -r f; do
        [[ -z "$f" ]] && continue
        # Never delete archives that were not verified as uploaded
        [[ -f "$f$UPLOADED_SUFFIX" ]] || continue
        count=$((count + 1))
        [[ $count -le $keep_last ]] && continue
        age_days=$(( (now - $(stat -c %Y "$f")) / 86400 ))
        [[ $age_days -lt $keep_days ]] && continue
        if is_waited_for "$(basename "$f")"; then
            hedgii_log "INFO" "Kept, an extra destination did not get it: $f"
            continue
        fi
        if [[ "$mode" == "dry-run" ]]; then
            hedgii_log "INFO" "[dry-run] Would delete: $f"
        else
            rm -f "$f" "$f$UPLOADED_SUFFIX"
            hedgii_log "INFO" "Deleted old local backup: $f"
        fi
        removed=$((removed + 1))
    done < <(list_archives "$backup_dir")

    hedgii_log "INFO" "Local retention (keep_last=$keep_last, keep_days=$keep_days): $removed archive(s) $([[ "$mode" == "dry-run" ]] && echo "would be " )deleted"
    warn_unsent_archives "$backup_dir"
}

# Apply optional remote retention. $1 = "dry-run" to only simulate.
prune_remote() {
    local mode="${1:-}"
    local days
    days=$(get_retention remote_keep_days 0)
    [[ "$days" -gt 0 ]] 2>/dev/null || return 0

    case "$(get_sync_method)" in
        "rclone")
            local remote
            remote=$(jq -r '.settings.rclone_remote // "onedrive:hedgii-backups/"' "$CONFIG_FILE")
            # Leading "/": this folder only. rclone delete is recursive, and the subfolders may belong to
            # other servers.
            local args=(--min-age "${days}d" --include '/hedgii_backup_*')
            [[ "$mode" == "dry-run" ]] && args+=(--dry-run)
            hedgii_log "INFO" "Remote retention: deleting backups older than ${days} days on $remote"
            hedgii_rclone delete "$remote" "${args[@]}" || hedgii_log "WARN" "Remote retention failed"
            ;;
        *)
            hedgii_log "WARN" "remote_keep_days is not supported with the OneDrive client; ignoring"
            ;;
    esac
}

hedgii_prune() {
    local mode="" force=""
    case "${1:-}" in
        "") ;;
        "--dry-run") mode="dry-run" ;;
        "--force") force=1 ;;
        *) hedgii_log "ERROR" "Usage: hedgii prune [--dry-run|--force]"; exit 1 ;;
    esac
    local suspended
    if suspended=$(retention_suspended); then
        hedgii_log "WARN" "The last backup is incomplete: $suspended"
        if [[ -z "$mode" && -z "$force" ]]; then
            hedgii_log "ERROR" "Nothing deleted: older archives may be the only complete ones. Make a complete backup first, or run hedgii prune --force (--dry-run to see what it would delete)"
            exit $EXIT_INCOMPLETE
        fi
    fi
    prune_local "$mode"
    prune_remote "$mode"
}

hedgii_peek() {
    local backup_dir count=0 sent=0 f
    backup_dir=$(get_backup_dir)
    hedgii_log "INFO" "Hedgii status: Ready to protect! 🦔"
    if [[ ! -d "$backup_dir" ]]; then
        echo "No local backups found"
        return 0
    fi
    while IFS= read -r f; do
        [[ -z "$f" ]] && continue
        count=$((count + 1))
        [[ -f "$f$UPLOADED_SUFFIX" ]] && sent=$((sent + 1))
    done < <(list_archives "$backup_dir")
    hedgii_log "INFO" "📦 $count archive(s) in $backup_dir ($sent uploaded, $((count - sent)) not uploaded), using $(du -sh "$backup_dir" | cut -f1)"
    ls -la "$backup_dir" 2>/dev/null || true
    warn_unsent_archives "$backup_dir"
    local suspended
    if suspended=$(retention_suspended); then
        hedgii_log "WARN" "Retention suspended since the last backup was incomplete: $suspended"
    fi
}

# ---------------------------------------------------------------------------
# Notifications (Discord, Telegram, ping URL / dead man's switch)
# Failures here are logged as WARN and never fail the backup.
# ---------------------------------------------------------------------------

notif_cfg() {
    jq -r "$1 // empty" "$CONFIG_FILE" 2>/dev/null || true
}

# Read a secret from a file (must not be group/world accessible)
notif_read_secret() {
    local file="$1"
    [[ -n "$file" && -r "$file" ]] || return 1
    local perms
    perms=$(stat -c '%a' "$file" 2>/dev/null || echo "")
    if [[ -n "$perms" && "${perms: -2}" != "00" ]]; then
        hedgii_log "WARN" "Secret file $file has permissions $perms (expected 600)"
    fi
    tr -d '\r\n' < "$file"
}

# Should we notify for this level (failure|warning|success)?
notif_enabled_for() {
    local level="$1"
    jq -e --arg l "$level" '(.notifications.on // ["failure","warning"]) | index($l) != null' \
        "$CONFIG_FILE" >/dev/null 2>&1
}

notif_http_post() {
    # $1=url, rest = curl args
    local url="$1"; shift
    curl -fsS -m 20 --retry 2 -o /dev/null "$@" "$url" 2>/dev/null
}

# Public: ping_url [start|fail|success]
notif_ping() {
    local kind="$1" url
    url=$(notif_cfg '.notifications.ping_url')
    [[ -n "$url" ]] || return 0
    command -v curl >/dev/null 2>&1 || return 0
    url="${url%/}"
    case "$kind" in
        start) url="$url/start" ;;
        fail)  url="$url/fail" ;;
    esac
    if ! notif_http_post "$url"; then
        hedgii_log "WARN" "Ping ($kind) failed"
    fi
    return 0
}

# Public: notify_message <message>  -> sends to Discord and Telegram
# Returns number of channels that failed (0 = all good / none configured)
notif_send() {
    local message="$1" failed=0
    command -v curl >/dev/null 2>&1 || { hedgii_log "WARN" "curl missing, notifications disabled"; return 0; }

    local webhook
    webhook=$(notif_cfg '.notifications.discord_webhook_file')
    if [[ -n "$webhook" ]]; then
        webhook=$(notif_read_secret "$webhook" || true)
    else
        webhook=$(notif_cfg '.notifications.discord_webhook')
    fi
    if [[ -n "$webhook" ]]; then
        local payload
        payload=$(jq -n --arg c "${message:0:1900}" '{content: $c}')
        if notif_http_post "$webhook" -H 'Content-Type: application/json' -d "$payload"; then
            NOTIF_SENT+=("discord")
        else
            hedgii_log "WARN" "Discord notification failed"; failed=$((failed+1))
        fi
    fi

    local tg_file tg_chat
    tg_file=$(notif_cfg '.notifications.telegram.bot_token_file')
    tg_chat=$(notif_cfg '.notifications.telegram.chat_id')
    if [[ -n "$tg_file" && -n "$tg_chat" ]]; then
        local token
        token=$(notif_read_secret "$tg_file" || true)
        if [[ -z "$token" ]]; then
            hedgii_log "WARN" "Telegram token file unreadable or empty: $tg_file"; failed=$((failed+1))
        else
            # Token passed through a curl config on stdin to keep it out of the process list
            if printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$token" \
                | curl -fsS -m 20 --retry 2 -o /dev/null -K - \
                    --data-urlencode "chat_id=$tg_chat" \
                    --data-urlencode "text=${message:0:4000}" 2>/dev/null; then
                NOTIF_SENT+=("telegram")
            else
                hedgii_log "WARN" "Telegram notification failed"; failed=$((failed+1))
            fi
        fi
    fi
    return $failed
}

# Public: notify_backup_result <level> <exit_code> <start_epoch> <archive> <destination>
notif_backup_result() {
    local level="$1" code="$2" start="$3" archive="$4" dest="$5"
    notif_enabled_for "$level" || return 0
    local duration=$(( $(date +%s) - start )) size="n/a" icon="✅"
    [[ -n "$archive" && -f "$archive" ]] && size=$(du -h "$archive" | cut -f1)
    [[ "$level" == "failure" ]] && icon="❌"
    [[ "$level" == "warning" ]] && icon="⚠️"
    local errors=""
    errors=$(grep -E '\[(ERROR|WARN)\]' "$LOG_FILE" 2>/dev/null | tail -n 5 || true)
    local msg
    msg="$icon Hedgii backup ${level} on $(hostname)
Duration: ${duration}s
Archive size: ${size}
Destination: ${dest:-n/a}
Exit code: ${code}"
    [[ -n "$errors" ]] && msg+=$'\n'"Last errors:"$'\n'"$errors"
    NOTIF_SENT=()
    notif_send "$msg" || true
    return 0
}

# hedgii test-notify
hedgii_test_notify() {
    NOTIF_SENT=()
    local configured=0
    jq -e '.notifications' "$CONFIG_FILE" >/dev/null 2>&1 || {
        hedgii_log "WARN" "No notifications block in $CONFIG_FILE"; return 1; }
    local rc=0
    notif_send "🦔 Hedgii test notification from $(hostname) at $(date '+%Y-%m-%d %H:%M:%S')" || rc=$?
    if [[ -n "$(notif_cfg '.notifications.ping_url')" ]]; then
        configured=1
        notif_ping success
    fi
    if [[ ${#NOTIF_SENT[@]} -eq 0 && $configured -eq 0 && $rc -eq 0 ]]; then
        hedgii_log "WARN" "No notification channel configured"
        return 1
    fi
    [[ ${#NOTIF_SENT[@]} -gt 0 ]] && hedgii_log "INFO" "Test message sent to: ${NOTIF_SENT[*]}"
    [[ $rc -eq 0 ]] || return 1
    return 0
}

incomplete_reasons() {
    local all
    all=$(printf '%s; ' "${INCOMPLETE[@]}")
    echo "${all%; }"
}

# Main backup function with multi-sync support
hedgii_curl_run() {
    hedgii_log "KAWAII" "🦔 Hedgii is ready to protect your data with enhanced sync powers! ✨"

    local start_time=$SECONDS

    acquire_lock
    check_dependencies
    if [[ "$(get_encryption)" == "age" ]]; then
        load_age_recipients || exit $EXIT_CONFIG_ERROR
        hedgii_log "INFO" "🔐 age encryption for ${#AGE_RECIPIENTS[@]} public key(s), id: $(age_recipient_ids)"
        start_run_record
        warn_gpg_leftovers
    fi

    local staging_dir
    # A signal between the creation of the directory and the trap that removes it would leave it
    # behind. Not lost: the parent process repeats it (run_interruptible).
    [[ -z "$INTERRUPTIBLE" ]] || trap '' INT TERM HUP
    staging_dir=$(cleanup_staging) || exit $EXIT_CONFIG_ERROR
    # Removed by cleanup_on_exit on every exit path. The trap is set again here because
    # hedgii_curl runs this function in a subshell, and subshells don't inherit EXIT traps.
    STAGING_DIR="$staging_dir"
    trap cleanup_on_exit EXIT
    if [[ -n "$INTERRUPTIBLE" ]]; then
        [[ -z "$RUN_RECORD" ]] || echo "$staging_dir" >> "$RUN_RECORD" || true
        mkdir -m 700 "$staging_dir.tmp"
        RUN_TMP="$staging_dir.tmp"
        exit_on_signals
    fi

    if ! preflight_free_space "$staging_dir"; then
        exit $EXIT_NO_SPACE
    fi

    # Use enhanced processing with custom commands
    if ! process_sources_with_commands "$staging_dir"; then
        hedgii_log "ERROR" "Data collection failed!"
        exit $EXIT_COLLECT_FAILED
    fi

    if [[ $(jq '(.backup_sources // [] | length) + (.custom_commands // [] | length)' "$CONFIG_FILE") -eq 0 ]]; then
        INCOMPLETE+=("nothing was collected, backup_sources and custom_commands are empty or misspelled in $CONFIG_FILE")
    fi

    # Generate comprehensive report
    generate_backup_report "$staging_dir"

    if ! check_space_before_archive "$staging_dir"; then
        exit $EXIT_NO_SPACE
    fi

    if ! encrypt_staging "$staging_dir" || [[ ! -f "$ENCRYPTED_FILE" ]]; then
        hedgii_log "ERROR" "Compression/encryption failed - no valid archive produced"
        exit $EXIT_COMPRESS_FAILED
    fi
    local encrypted_file="$ENCRYPTED_FILE"
    if [[ ${#INCOMPLETE[@]} -gt 0 ]]; then
        # Before the upload: "hedgii prune" must know even if this run stops here
        printf '%s\n' "$(date '+%Y-%m-%d %H:%M:%S') ($CONFIG_FILE): $(incomplete_reasons)" > "$(suspension_file)" \
            || hedgii_log "WARN" "Cannot write $(suspension_file): don't run hedgii prune before a complete backup"
    fi

    local size destination duration
    size=$(du -h "$encrypted_file" | cut -f1)
    destination=$(get_sync_method 2>/dev/null) || destination="unknown"

    local uploaded=""
    if smart_upload_to_cloud "$encrypted_file"; then
        uploaded=1
        mark_uploaded "$encrypted_file"
    fi
    # Whatever happened to the main copy
    local not_sent
    send_to_extra_destinations "$encrypted_file" || FAILED_DESTINATIONS+=("extra_destinations")
    not_sent=$(IFS=,; echo "${FAILED_DESTINATIONS[*]:-}")    # ":-": bash 4.3 calls an empty list unset
    if [[ ${#FAILED_DESTINATIONS[@]} -gt 0 ]]; then
        hedgii_log "ERROR" "This backup was NOT sent to: $not_sent"
    fi

    if [[ -n "$uploaded" ]]; then
        if [[ ${#INCOMPLETE[@]} -gt 0 ]]; then
            reconcile_uploaded_markers "$(get_backup_dir)" || true
            warn_unsent_archives "$(get_backup_dir)"
            hedgii_log "WARN" "Retention suspended: no older backup is deleted until a complete one is made. Before removing a source from the configuration, copy elsewhere an archive that still holds its data: retention will then delete them like the others"
            hedgii_log "ERROR" "Backup sent but INCOMPLETE: $(incomplete_reasons)"
            duration=$((SECONDS - start_time))
            hedgii_log "INFO" "SUMMARY status=incomplete duration=${duration}s size=$size destination=$destination file=$(basename "$encrypted_file")"
            exit $EXIT_INCOMPLETE
        fi
        rm -f "$(suspension_file)"
        local suspended
        if suspended=$(retention_suspended); then
            reconcile_uploaded_markers "$(get_backup_dir)" || true
            warn_unsent_archives "$(get_backup_dir)"
            hedgii_log "WARN" "This backup is complete, but retention stays suspended by another configuration that shares $(get_backup_dir): $suspended. If that configuration no longer exists, delete this file"
        else
            prune_local || true
            prune_remote || true
        fi
        duration=$((SECONDS - start_time))
        if [[ ${#FAILED_DESTINATIONS[@]} -gt 0 ]]; then
            hedgii_log "ERROR" "SUMMARY status=upload_failed duration=${duration}s size=$size destination=$not_sent file=$(basename "$encrypted_file")"
            exit $EXIT_UPLOAD_FAILED
        fi
        hedgii_log "KAWAII" "🎉 Backup completed successfully! Your data is safe! (≧◡≦)"
        hedgii_log "INFO" "SUMMARY status=success duration=${duration}s size=$size destination=$destination file=$(basename "$encrypted_file")"
    else
        warn_unsent_archives "$(get_backup_dir)"
        duration=$((SECONDS - start_time))
        [[ ${#INCOMPLETE[@]} -eq 0 ]] || hedgii_log "ERROR" "This backup is INCOMPLETE too: $(incomplete_reasons)"
        hedgii_log "ERROR" "Upload failed, keeping local backup"
        hedgii_log "ERROR" "SUMMARY status=upload_failed duration=${duration}s size=$size destination=$destination${not_sent:+,$not_sent} file=$encrypted_file"
        exit $EXIT_UPLOAD_FAILED
    fi
}

# ---------------------------------------------------------------------------
# verify: prove that a backup can actually be restored
# ---------------------------------------------------------------------------

# Free disk space verify needs in <work_dir>: the download (remote) plus, for ZIP only, the
# decrypted copy (unzip needs a seekable file). TAR.GZ is checked as a stream, without a copy.
verify_require_space() {
    local work_dir="$1" archive_name="$2" archive_bytes="$3" source="$4" ratio need=0
    ratio=$(jq -r '.settings.min_free_space_ratio // 1.2' "$CONFIG_FILE")
    if awk -v r="$ratio" 'BEGIN { exit !(r <= 0) }'; then
        return 0
    fi
    [[ "$source" == "remote" ]] && need=$((need + archive_bytes))
    [[ "$archive_name" == *.zip.gpg || "$archive_name" == *.zip.age ]] && need=$((need + archive_bytes))
    [[ "$need" -gt 0 ]] || return 0
    require_free_space "verify" "$work_dir" "$need" >&2
}

# The remote archive that verify checks when no name is given. Several servers may share the folder:
# - gpg mode: the newest .gpg of this machine (or without a host in its name, as they used to be)
# - age mode: the last one recorded by this machine. It must be there: others being fine proves
#   nothing. Before the first age backup, the newest one.
# - with a private key (trusted machine): the newest of all
default_remote_archive() { # <non-empty when a private key is given>
    local file name=""
    if [[ -z "$1" ]]; then
        if [[ "$(get_encryption)" != "age" ]]; then
            local host
            host=$(archive_host)
            if name=$(newest_remote_archive "hedgii_backup_????????_??????{_$host,_${host}_[0-9],_${host}_[0-9][0-9],}.{zip,tar.gz}.gpg" quiet); then
                echo "$name"
                return 0
            fi
            hedgii_log "ERROR" "No archive of this machine ($host) on $(get_rclone_remote). If it was renamed since its last backup: hedgii verify --archive NAME" >&2
            return 1
        fi
        file=$(checksums_file)
        [[ ! -r "$file" ]] || name=$(tail -n1 "$file" | awk '{ print $2 }')
        [[ -z "$name" ]] || { echo "$name"; return 0; }
    fi
    newest_remote_archive 'hedgii_backup_*.{gpg,age}'
}

# Names embed the timestamp, so the last one in lexical order is the newest
newest_remote_archive() { # <pattern> [non-empty: no message when there is none]
    local remote name
    remote=$(get_rclone_remote)
    name=$(hedgii_rclone lsf "$remote" --files-only --include "$1" 2>>"$LOG_FILE" | sort | tail -n1) || name=""
    if [[ -z "$name" ]]; then
        [[ -n "${2:-}" ]] || hedgii_log "ERROR" "No archive found on $remote" >&2
        return 1
    fi
    echo "$name"
}

# age archive, no private key at hand: compare it with the checksum recorded when it was created and
# fully decrypted. A remote archive is read as a stream, nothing is written to disk.
verify_age_checksum() {
    local source="$1" name="$2" expected actual
    expected=$(recorded_checksum "$name")
    if [[ -z "$expected" ]]; then
        hedgii_log "ERROR" "No checksum recorded here for $name: not created by this machine, or $(checksums_file) was lost"
        hedgii_log "INFO" "Check it from a trusted machine: hedgii verify --identity PRIVATE_KEY_FILE --archive $name"
        return 1
    fi
    hedgii_log "INFO" "🔎 Comparing $name ($source) with its recorded checksum..."
    if [[ "$source" == "remote" ]]; then
        local remote; remote=$(get_rclone_remote)
        # pipefail: a read error is not mistaken for a short file
        actual=$(hedgii_rclone cat "${remote%/}/$name" 2>>"$LOG_FILE" | file_sha256) || actual=""
    else
        actual=$(file_sha256 "$(get_backup_dir)/$name" 2>>"$LOG_FILE") || actual=""
    fi
    if [[ -z "$actual" ]]; then
        hedgii_log "ERROR" "$name is missing or can't be read entirely ($source)"
        return 1
    fi
    if [[ "$actual" != "$expected" ]]; then
        hedgii_log "ERROR" "Checksum mismatch: $name ($source) is truncated or altered (expected $expected, got $actual)"
        return 1
    fi
    hedgii_log "INFO" "✅ Archive intact: same checksum as when it was created and fully decrypted"
    if [[ -s "$(suspension_file)" ]]; then
        hedgii_log "WARN" "But the last backup was INCOMPLETE when it was made: $(head -n1 "$(suspension_file)")"
        VERIFY_NOTE=", but the last backup was INCOMPLETE: $(head -n1 "$(suspension_file)")"
    fi
    hedgii_log "INFO" "Not decrypted now (no private key here): from time to time, run hedgii verify --identity from a trusted machine"
}

# Load a private key file for verify --identity into AGE_IDENTITY. A key protected by a passphrase
# is unlocked once, in memory (age asks for the passphrase on the terminal).
load_age_identity() {
    local file="$1" rc=0 xtrace="" content=""
    if [[ -d "$file" || ! -r "$file" ]]; then
        hedgii_log "ERROR" "Private key file not found or unreadable: $file"
        return 1
    fi
    [[ $- == *x* ]] && xtrace=1
    set +x
    if [[ -f "$file" ]] && head -n1 "$file" | LC_ALL=C grep -qa '^age-encryption\.org/'; then
        AGE_IDENTITY=$(age -d -- "$file") || rc=1
    else
        # Read once: it may be a pipe, <(password-manager show key), to keep the key off the disk
        content=$(cat "$file") || rc=1
        if [[ "$content" == "-----BEGIN AGE ENCRYPTED FILE-----"* ]]; then
            AGE_IDENTITY=$(age -d <(printf '%s\n' "$content")) || rc=1
        else
            AGE_IDENTITY="$content"
        fi
    fi
    [[ -n "$AGE_IDENTITY" ]] || rc=1
    [[ -z "$xtrace" ]] || set -x
    [[ $rc -eq 0 ]] || hedgii_log "ERROR" "Cannot read the private key in $file"
    return $rc
}

# Decrypt an archive on stdout, whatever its type
decrypt_archive() {
    local archive="$1" passphrase_file
    if [[ "$archive" == *.age ]]; then
        age_decrypt "$archive"
    else
        passphrase_file=$(jq -r '.settings.encrypt_passphrase_file' "$CONFIG_FILE")
        gpg --batch --quiet --passphrase-file "$passphrase_file" --decrypt "$archive"
    fi
}

# Download (remote) or pick (local) the archive to check. Prints its path on stdout.
# Returns 1 when there is nothing to verify or the download fails, 2 when disk space is too low.
verify_fetch_archive() {
    local source="$1" name="$2" work_dir="$3"
    local backup_dir
    backup_dir=$(get_backup_dir)

    if [[ "$source" == "remote" ]]; then
        local remote
        remote=$(get_rclone_remote)
        if [[ -z "$name" ]]; then
            name=$(default_remote_archive "$AGE_IDENTITY") || return 1
        fi
        local bytes
        bytes=$(hedgii_rclone lsf --format s "${remote%/}/$name" 2>>"$LOG_FILE" | head -n1) || bytes=""
        [[ "$bytes" =~ ^[0-9]+$ ]] || { hedgii_log "ERROR" "Archive not found on the remote: ${remote%/}/$name" >&2; return 1; }
        verify_require_space "$work_dir" "$name" "$bytes" remote || return 2
        hedgii_log "INFO" "📥 Downloading $name ($(human_size "$bytes")) from $remote..." >&2
        if ! hedgii_rclone copyto "${remote%/}/$name" "$work_dir/$name" 2>>"$LOG_FILE"; then
            hedgii_log "ERROR" "Download failed: ${remote%/}/$name" >&2
            return 1
        fi
        echo "$work_dir/$name"
    else
        local archive
        if [[ -n "$name" ]]; then
            archive="$backup_dir/$name"
        else
            archive=$(list_archives "$backup_dir" | head -n1)
        fi
        [[ -n "$archive" && -f "$archive" ]] || { hedgii_log "ERROR" "No local archive found${name:+: $name}" >&2; return 1; }
        verify_require_space "$work_dir" "$(basename "$archive")" "$(stat -c %s "$archive")" local || return 2
        echo "$archive"
    fi
}

# What the report of an archive says is missing from it, one item per line
report_missing() { # <report file>
    sed -n '/^⚠️ INCOMPLETE BACKUP/,/^$/s/^- //p' "$1" | sed 's/[[:cntrl:]]//g'
}

# Decrypt, test the archive and compare its content with the embedded report
verify_archive() {
    local archive="$1" work_dir="$2"
    local listing expected actual report_file="$work_dir/report.txt" tool="gpg" secret="passphrase"
    if [[ "$archive" == *.age ]]; then
        tool="age"
        secret="private key"
    fi
    if ! command -v "$tool" >/dev/null 2>&1; then
        hedgii_log "ERROR" "$tool is required to decrypt $(basename "$archive")"
        return 1
    fi

    hedgii_log "INFO" "🔓 Decrypting and checking $(basename "$archive")..."
    case "$archive" in
        *.zip.gpg|*.zip.age)
            command -v unzip >/dev/null 2>&1 || { hedgii_log "ERROR" "unzip is required to verify ZIP backups"; return 1; }
            # unzip needs a seekable file: the decrypted copy is written (space checked beforehand)
            if ! decrypt_archive "$archive" > "$work_dir/archive" 2>>"$LOG_FILE"; then
                hedgii_log "ERROR" "Decryption failed (wrong $secret, truncated or corrupted archive)"
                return 1
            fi
            if ! unzip -tq "$work_dir/archive" >>"$LOG_FILE" 2>&1; then
                hedgii_log "ERROR" "ZIP integrity test failed"
                return 1
            fi
            listing=$(unzip -Z1 "$work_dir/archive" | LC_ALL=C grep -av '/$' || true)
            unzip -p "$work_dir/archive" hedgii_backup_report.txt > "$report_file" 2>/dev/null || true
            rm -f "$work_dir/archive"
            ;;
        *.tar.gz.gpg|*.tar.gz.age)
            # Streamed: no decrypted copy on disk. Two passes (listing, then the report) cost a
            # second decryption but never more disk than the encrypted archive itself.
            local -a status=()
            { decrypt_archive "$archive" 2>>"$LOG_FILE" \
                | tar -tvzf - > "$work_dir/listing" 2>>"$LOG_FILE"
              status=("${PIPESTATUS[@]}"); } || true
            # Decryption first: when it fails, tar's input is broken too
            if [[ "${status[0]:-1}" -ne 0 ]]; then
                hedgii_log "ERROR" "Decryption failed ($tool exit code ${status[0]:-?}: wrong $secret, truncated or corrupted archive)"
                return 1
            fi
            if [[ "${status[1]:-1}" -ne 0 ]]; then
                hedgii_log "ERROR" "TAR.GZ integrity test failed (tar exit code ${status[1]:-?})"
                return 1
            fi
            # Regular files and hard links: in direct mode tar stores the second name of a
            # hard-linked file (Maildir messages in two folders...) as an "h" entry
            listing=$(LC_ALL=C grep -a '^[-h]' "$work_dir/listing" || true)
            decrypt_archive "$archive" 2>>"$LOG_FILE" \
                | tar -xzf - -O ./hedgii_backup_report.txt > "$report_file" 2>/dev/null || true
            ;;
        *)
            hedgii_log "ERROR" "Unknown archive format: $(basename "$archive")"
            return 1
            ;;
    esac

    if [[ ! -s "$report_file" ]]; then
        hedgii_log "ERROR" "hedgii_backup_report.txt missing from the archive"
        return 1
    fi
    expected=$(sed -n 's/^Total files: *\([0-9][0-9]*\).*/\1/p' "$report_file" | head -n1)
    actual=$(printf '%s\n' "$listing" | LC_ALL=C grep -ac . || true)
    # Fewer files than reported means data is missing. More is possible (zip follows symlinks).
    # In direct mode the report is written before the archive, from a listing of live files: some
    # can vanish before tar reads them (the backup log has a WARN for those), so it's a warning.
    if [[ -n "$expected" && "$actual" -lt "$expected" ]]; then
        if grep -q '^Staging mode: direct' "$report_file"; then
            hedgii_log "WARN" "Archive holds $actual files, report says $expected: $((expected - actual)) file(s) vanished while the direct-mode backup ran (see its log)"
        else
            hedgii_log "ERROR" "Archive holds $actual files, report says $expected"
            return 1
        fi
    fi
    hedgii_log "INFO" "✅ Archive OK: $actual files (report: ${expected:-?})"
    local missing
    missing=$(report_missing "$report_file" | paste -sd ';' - | sed 's/;/; /g')
    if [[ -n "$missing" ]]; then
        hedgii_log "WARN" "But this backup was INCOMPLETE when it was made: $missing"
        VERIFY_NOTE=", but was INCOMPLETE when it was made: $missing"
    fi
}

VERIFY_NOTE=""
hedgii_verify() {
    local source="remote" name="" identity=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --remote) source="remote"; shift ;;
            --local) source="local"; shift ;;
            --archive) name="${2:-}"; shift 2 || true ;;
            --archive=*) name="${1#*=}"; shift ;;
            --identity|--identity=*)
                if [[ "$1" == *=* ]]; then identity="${1#*=}"; shift; else identity="${2:-}"; shift 2 || shift; fi
                [[ -n "$identity" ]] || { hedgii_log "ERROR" "--identity needs a private key file"; exit $EXIT_CONFIG_ERROR; } ;;
            *) hedgii_log "ERROR" "Usage: hedgii verify [--remote|--local] [--archive <name>] [--identity <private key file>]"; exit $EXIT_CONFIG_ERROR ;;
        esac
    done

    acquire_lock
    check_dependencies verify
    if [[ -n "$identity" ]]; then
        require_age age || exit $EXIT_CONFIG_ERROR
        load_age_identity "$identity" || exit $EXIT_CONFIG_ERROR
        if [[ -s "$(checksums_file)" ]]; then
            hedgii_log "WARN" "This machine creates age backups: its private key should not be here. Run verify --identity from a trusted machine, and remove $identity"
        fi
    fi
    if [[ "$source" == "remote" && "$(get_sync_method 2>/dev/null)" != "rclone" ]]; then
        hedgii_log "WARN" "Remote verify needs rclone (the OneDrive client is upload-only), checking the local archive instead"
        source="local"
    fi

    local staging_base work_dir
    staging_base=$(jq -r '.settings.staging_dir // "/tmp/hedgii_staging"' "$CONFIG_FILE")
    mkdir -p "$(dirname "$staging_base")"
    # Same filesystem as staging (already sized for the data), private, removed on every exit path
    work_dir=$(mktemp -d "${staging_base%/}.verify.XXXXXX") || exit $EXIT_CONFIG_ERROR
    STAGING_DIR="$work_dir"

    hedgii_log "KAWAII" "🔍 Verifying the latest $source backup..."
    local archive="" rc=0 fetch_rc=0 checksum_only=""
    if [[ -z "$name" ]]; then
        if [[ "$source" == "remote" ]]; then
            name=$(default_remote_archive "$identity") || fetch_rc=$?
        else
            name=$(list_archives "$(get_backup_dir)" | head -n1) || true
            name="${name##*/}"
        fi
    fi
    if [[ $fetch_rc -eq 0 && "$name" == *.age && -z "$identity" ]]; then
        checksum_only=1
        archive="$name"
    elif [[ $fetch_rc -eq 0 ]]; then
        archive=$(verify_fetch_archive "$source" "$name" "$work_dir") || fetch_rc=$?
    fi
    if [[ -n "$checksum_only" ]]; then
        verify_age_checksum "$source" "$name" || rc=$EXIT_VERIFY_FAILED
    elif [[ $fetch_rc -eq 2 ]]; then
        rc=$EXIT_NO_SPACE
        archive=""
    elif [[ $fetch_rc -ne 0 ]]; then
        rc=$EXIT_VERIFY_FAILED
        archive=""
    elif ! verify_archive "$archive" "$work_dir"; then
        rc=$EXIT_VERIFY_FAILED
    fi

    local level="success" icon="✅" result="restorable"
    [[ -z "$checksum_only" ]] || result="intact (same checksum as when it was created, not decrypted)"
    if [[ $rc -eq $EXIT_NO_SPACE ]]; then
        level="failure"; icon="❌"; result="not checked: not enough free disk space"
    elif [[ $rc -ne 0 ]]; then
        level="failure"; icon="❌"; result="NOT restorable"
        [[ -z "$checksum_only" ]] || result="NOT verified: altered, unreadable or unknown archive (see the log)"
    fi
    hedgii_log "INFO" "SUMMARY verify=$level source=$source archive=$(basename "${archive:-none}")"
    if notif_enabled_for "$level"; then
        NOTIF_SENT=()
        notif_send "$icon Hedgii verify on $(hostname): $(basename "${archive:-no archive}") ($source) is $result$VERIFY_NOTE" || true
    fi
    return $rc
}

# All the descendants of a process, as "pid:start time" (a pid alone could be reused meanwhile)
descendants() {
    local stat line fields start
    local -A children=()
    for stat in /proc/[0-9]*/stat; do
        { read -r line < "$stat"; } 2>/dev/null || continue
        read -ra fields <<<"${line##*) }"    # after "pid (name) ": state, ppid... start time
        stat="${stat#/proc/}"
        children[${fields[1]}]+=" ${stat%/stat}:${fields[19]}"
    done
    local -a queue=("$1")
    while [[ ${#queue[@]} -gt 0 ]]; do
        read -ra fields <<<"${children[${queue[0]%%:*}]:-}"
        queue=("${queue[@]:1}" ${fields[@]+"${fields[@]}"})
        for start in ${fields[@]+"${fields[@]}"}; do echo "$start"; done
    done
}

# Still the same process, and not a zombie
is_running() { # <pid:start time>
    local line fields
    { read -r line < "/proc/${1%%:*}/stat"; } 2>/dev/null || return 1
    read -ra fields <<<"${line##*) }"
    [[ "${fields[19]}" == "${1##*:}" && "${fields[0]}" != "Z" ]]
}

parent_pid() { # <pid>
    local line fields
    { read -r line < "/proc/$1/stat"; } 2>/dev/null || return 0
    read -ra fields <<<"${line##*) }"
    echo "${fields[1]}"
}

exit_on_signals() {
    trap 'trap "" INT TERM HUP; exit 130' INT
    trap 'trap "" INT TERM HUP; exit 143' TERM
    trap 'trap "" INT TERM HUP; exit 129' HUP
}

# Run the backup in a child process that a signal really stops (age mode). Killing only the main
# process would otherwise let the child encrypt, upload and prune on its own, with its key in
# memory. Bash runs traps between commands: tar, age... are stopped too, for the child to see it.
# What ignores SIGTERM is killed after 10 seconds, except the cleanup: it would keep the lock.
# As a background process, the child reads stdin from /dev/null, like under cron.
STOP_CODE=""
run_interruptible() {
    local child rc=1 process inner deadline="" left
    local -A seen=() cleaning=()
    STOP_CODE=""
    trap 'STOP_CODE=130' INT
    trap 'STOP_CODE=143' TERM
    trap 'STOP_CODE=129' HUP
    (
        INTERRUPTIBLE=1
        exit_on_signals
        set -e
        hedgii_curl_run
    ) &
    child=$!
    while [[ -z "$STOP_CODE" ]]; do
        wait "$child"    # also returns when a signal arrives
        rc=$?
        kill -0 "$child" 2>/dev/null || break
    done
    if [[ -n "$STOP_CODE" ]]; then
        deadline=$((SECONDS + 10))
        while :; do
            left=""
            while IFS= read -r process; do seen[$process]=1; done < <(descendants "$child")
            if kill -TERM "$child" 2>/dev/null; then left=1; fi
            # The backup process itself deleting its staging: never cut short, whatever the time it
            # takes, or clear data would stay on disk
            cleaning=()
            for process in "${!seen[@]}"; do
                if [[ "$(cat "/proc/${process%%:*}/comm" 2>/dev/null)" == "rm" && "$(parent_pid "${process%%:*}")" == "$child" ]]; then
                    cleaning[$process]=1
                    while IFS= read -r inner; do cleaning[$inner]=1; done < <(descendants "${process%%:*}")
                fi
            done
            for process in "${!seen[@]}"; do
                is_running "$process" || continue
                left=1
                [[ -z "${cleaning[$process]:-}" ]] || continue
                if [[ $SECONDS -lt $deadline ]]; then
                    kill -TERM "${process%%:*}" 2>/dev/null || true
                else
                    kill -KILL "${process%%:*}" 2>/dev/null || true
                fi
            done
            [[ -n "$left" ]] || break
            sleep 0.5 || true
        done
        rc=$STOP_CODE
        hedgii_log "ERROR" "Backup interrupted by a signal (exit code $STOP_CODE)"
    fi
    trap - INT TERM HUP
    return $rc
}

# Backup wrapper: ping + notifications around the actual run
hedgii_curl() {
    local start_epoch
    start_epoch=$(date +%s)
    notif_ping start

    # Not "( ... ) || rc=$?": inside an || list bash ignores set -e for the whole subshell,
    # so a failing command in the backup would no longer stop it
    local rc
    set +e
    if [[ "$(get_encryption 2>/dev/null)" == "age" ]]; then
        run_interruptible
    else
        ( set -e; hedgii_curl_run )
    fi
    rc=$?
    set -e

    local backup_dir archive dest
    backup_dir=$(jq -r '.settings.backup_dir // "/var/backups/hedgii"' "$CONFIG_FILE" 2>/dev/null || echo "")
    archive=$(ls -1 "$backup_dir"/hedgii_backup_"${DATE}"_*.{gpg,age} 2>/dev/null | head -n1 || true)
    dest=$(jq -r '.settings.rclone_remote // .settings.onedrive_backup_dir // empty' "$CONFIG_FILE" 2>/dev/null || true)

    if [[ $rc -eq $EXIT_INCOMPLETE ]]; then
        notif_ping fail
        notif_backup_result warning "$rc" "$start_epoch" "$archive" "$dest"
    elif [[ $rc -ne 0 ]]; then
        notif_ping fail
        notif_backup_result failure "$rc" "$start_epoch" "$archive" "$dest"
    else
        notif_ping success
        # A successful run that logged errors (failed non-blocking command...), lost files that
        # vanished while it ran, or left an archive behind is reported as a warning. Plain WARN
        # lines don't count: tools like mysqldump write harmless warnings to stderr on every run.
        if grep -qE '\[ERROR\]|Archive never uploaded|vanished' "$LOG_FILE" 2>/dev/null; then
            notif_backup_result warning 0 "$start_epoch" "$archive" "$dest"
        else
            notif_backup_result success 0 "$start_epoch" "$archive" "$dest"
        fi
    fi
    return $rc
}

# Interactive sync method selection
select_sync_method() {
    hedgii_log "KAWAII" "🤔 Which sync method would you like to use?"

    local available_clients=($(detect_sync_clients))

    if [[ ${#available_clients[@]} -eq 0 ]]; then
        hedgii_log "ERROR" "No sync clients available. Install rclone or onedrive first."
        return 1
    fi

    echo ""
    echo "Available options:"
    echo "  1) Auto-detect (recommended)"

    local option_number=2
    for client in "${available_clients[@]}"; do
        case "$client" in
            "rclone")   echo "  $option_number) rclone (supports multiple clouds)" ;;
            "onedrive") echo "  $option_number) OneDrive client (OneDrive optimized)" ;;
        esac
        option_number=$((option_number + 1))
    done

    echo ""
    read -p "🦔 Choose option (1-$((option_number-1))): " choice

    case "$choice" in
        1) echo "auto" ;;
        2) echo "${available_clients[0]}" ;;
        3) echo "${available_clients[1]}" ;;
        *) echo "auto" ;;
    esac
}

# Enhanced setup wizard
setup_sync_wizard() {
    hedgii_log "KAWAII" "🧙 Welcome to the Hedgii Sync Setup Wizard!"
    echo ""

    # Detect available clients
    local available_clients=($(detect_sync_clients))

    if [[ ${#available_clients[@]} -eq 0 ]]; then
        hedgii_log "WARN" "No sync clients detected. Please install rclone or onedrive first."
        return 1
    fi

    # Show available clients
    hedgii_log "INFO" "Available sync clients: ${available_clients[*]}"

    # Let user choose
    local sync_method=$(select_sync_method)
    hedgii_log "INFO" "Selected sync method: $sync_method"

    # Update configuration
    local temp_config=$(mktemp)
    jq --arg method "$sync_method" '.settings.sync_method = $method' "$CONFIG_FILE" > "$temp_config"
    mv "$temp_config" "$CONFIG_FILE"

    # Setup chosen method
    case "$sync_method" in
        "onedrive"|"auto")
            if [[ " ${available_clients[*]} " =~ " onedrive " ]]; then
                setup_onedrive_client
            fi
            ;;
    esac

    # Setup rclone if chosen or available
    if [[ "$sync_method" == "rclone" ]] || [[ "$sync_method" == "auto" && " ${available_clients[*]} " =~ " rclone " ]]; then
        setup_rclone || hedgii_log "WARN" "rclone setup incomplete, re-run: sudo hedgii setup-rclone"
    fi

    hedgii_log "KAWAII" "✨ Sync setup completed!"
}


# Edit configuration with nano
hedgii_edit_config() {
    hedgii_log "KAWAII" "🦔 Opening configuration for editing! ✨"

    # Check if config file exists
    if [[ ! -f "$CONFIG_FILE" ]]; then
        hedgii_log "ERROR" "Configuration file not found: $CONFIG_FILE"
        hedgii_log "INFO" "Run the installer or create the config file first"
        exit 1
    fi

    # Backup current config
    local backup_file="$CONFIG_FILE.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$CONFIG_FILE" "$backup_file"
    hedgii_log "INFO" "Config backed up to: $backup_file"

    # Open nano
    hedgii_log "INFO" "Opening nano editor..."
    echo ""
    echo "💡 Tips for editing:"
    echo "   - Use Ctrl+X to save and exit"
    echo "   - Use Ctrl+G for help"
    echo "   - Configuration will be validated after editing"
    echo ""
    read -p "Press Enter to continue..."

    # Launch nano
    if nano "$CONFIG_FILE"; then
        hedgii_log "INFO" "Editor closed, validating configuration..."

        # Validate JSON after editing
        if jq empty "$CONFIG_FILE" 2>/dev/null; then
            hedgii_log "INFO" "✓ Configuration is valid!"
            hedgii_log "KAWAII" "🎉 Configuration updated successfully! (≧◡≦)"
        else
            hedgii_log "ERROR" "✗ Configuration JSON is invalid!"
            echo ""
            read -p "Do you want to fix it now? (y/n): " fix_choice
            if [[ "$fix_choice" =~ ^[Yy] ]]; then
                hedgii_edit_config  # Recursive call to re-edit
            else
                hedgii_log "WARN" "Restoring backup..."
                cp "$backup_file" "$CONFIG_FILE"
                hedgii_log "INFO" "Original configuration restored"
            fi
        fi
    else
        hedgii_log "WARN" "Editor was cancelled, no changes made"
    fi
}

# Show compression format info
show_compression_info() {
    local compression_format=$(jq -r '.settings.compression_format // "tar.gz"' "$CONFIG_FILE")
    
    hedgii_log "INFO" "📦 Current compression format: $compression_format"
    
    case "$compression_format" in
        "zip")
            hedgii_log "INFO" "   ✓ Windows-friendly ZIP format"
            hedgii_log "INFO" "   ✓ Better Windows integration"
            hedgii_log "INFO" "   ✓ Native Windows support"
            ;;
        "tar.gz")
            hedgii_log "INFO" "   ✓ Unix-standard TAR.GZ format"
            hedgii_log "INFO" "   ✓ Better compression ratio"
            hedgii_log "INFO" "   ✓ Preserves Unix permissions"
            ;;
    esac
    
    hedgii_log "INFO" "💡 Change format in config: compression_format"
}

# Change GPG passphrase
hedgii_change_passphrase() {
    local encryption
    encryption=$(get_encryption) || exit $EXIT_CONFIG_ERROR
    if [[ "$encryption" == "age" ]]; then
        hedgii_log "ERROR" "No passphrase to change: this machine encrypts with age public keys"
        hedgii_log "INFO" "To change keys, generate a new pair on a trusted machine and replace the public key in $(jq -r '.settings.age_recipients_file // "/etc/hedgii/recipients.txt"' "$CONFIG_FILE"). Old archives still need the old private key"
        exit $EXIT_CONFIG_ERROR
    fi

    hedgii_log "KAWAII" "🔐 Changing your GPG passphrase! Let's make it even more secure! ✨"

    local passphrase_file=$(jq -r '.settings.encrypt_passphrase_file // "/etc/hedgii/gpg_passphrase"' "$CONFIG_FILE")

    # Check if running as root
    if [[ $EUID -ne 0 ]]; then
        hedgii_log "ERROR" "This command must be run as root (use sudo)"
        exit 1
    fi

    # Check if passphrase file exists
    if [[ ! -f "$passphrase_file" ]]; then
        hedgii_log "ERROR" "Passphrase file not found: $passphrase_file"
        hedgii_log "INFO" "Run the installer to set up the initial passphrase"
        exit 1
    fi

    # Backup current passphrase
    local backup_passphrase_file="$passphrase_file.backup.$(date +%Y%m%d_%H%M%S)"
    cp "$passphrase_file" "$backup_passphrase_file"
    chmod 600 "$backup_passphrase_file"
    hedgii_log "INFO" "Old passphrase backed up to: $backup_passphrase_file"

    echo ""
    hedgii_log "WARN" "🚨 IMPORTANT SECURITY NOTICE 🚨"
    echo "   • Your old backups will still use the OLD passphrase"
    echo "   • Keep the old passphrase safe until you no longer need old backups"
    echo "   • Future backups will use the NEW passphrase"
    echo "   • Test the new passphrase immediately after changing it"
    echo ""

    read -p "🤔 Do you want to continue? (y/n): " confirm
    if [[ ! "$confirm" =~ ^[Yy] ]]; then
        hedgii_log "INFO" "Passphrase change cancelled"
        rm -f "$backup_passphrase_file"
        exit 0
    fi

    echo ""
    local new_passphrase=""
    local confirm_passphrase=""

    while [[ -z "$new_passphrase" || "$new_passphrase" != "$confirm_passphrase" ]]; do
        echo -n "🔑 Enter NEW GPG passphrase: "
        read -s new_passphrase
        echo

        if [[ -z "$new_passphrase" ]]; then
            hedgii_log "WARN" "Passphrase cannot be empty"
            continue
        fi

        if [[ ${#new_passphrase} -lt 8 ]]; then
            hedgii_log "WARN" "Passphrase should be at least 8 characters long"
            continue
        fi

        echo -n "🔑 Confirm NEW GPG passphrase: "
        read -s confirm_passphrase
        echo

        if [[ "$new_passphrase" != "$confirm_passphrase" ]]; then
            hedgii_log "WARN" "Passphrases don't match, try again"
        fi
    done

    # Update passphrase file
    echo "$new_passphrase" > "$passphrase_file"
    chmod 600 "$passphrase_file"

    hedgii_log "INFO" "✓ New passphrase saved securely"

    # Test the new passphrase with a quick encryption/decryption
    hedgii_log "INFO" "🧪 Testing new passphrase..."
    local test_file="/tmp/hedgii_test_$$.txt"
    local test_encrypted="/tmp/hedgii_test_$$.gpg"

    echo "Hedgii test data $(date)" > "$test_file"

    if gpg --symmetric --cipher-algo AES256 --batch --yes \
        --passphrase-file "$passphrase_file" \
        --output "$test_encrypted" "$test_file" 2>/dev/null; then

        if gpg --decrypt --batch --yes \
            --passphrase-file "$passphrase_file" \
            "$test_encrypted" >/dev/null 2>&1; then

            hedgii_log "INFO" "✅ New passphrase test successful!"
            hedgii_log "KAWAII" "🎉 Passphrase changed successfully! Your backups are now even more secure! (≧◡≦)"
        else
            hedgii_log "ERROR" "❌ Decryption test failed!"
            hedgii_log "WARN" "Restoring old passphrase..."
            cp "$backup_passphrase_file" "$passphrase_file"
            chmod 600 "$passphrase_file"
            hedgii_log "INFO" "Old passphrase restored"
        fi
    else
        hedgii_log "ERROR" "❌ Encryption test failed!"
        hedgii_log "WARN" "Restoring old passphrase..."
        cp "$backup_passphrase_file" "$passphrase_file"
        chmod 600 "$passphrase_file"
        hedgii_log "INFO" "Old passphrase restored"
    fi

    # Cleanup test files
    rm -f "$test_file" "$test_encrypted"

    echo ""
    hedgii_log "INFO" "📋 Next steps:"
    echo "   1. Test a backup: hedgii curl"
    echo "   2. Verify you can decrypt: hedgii test-commands"
    echo "   3. Keep the old passphrase backup safe: $backup_passphrase_file"
    echo ""
    hedgii_log "KAWAII" "Remember: A secure hedgehog is a happy hedgehog! 🦔🔐"
}

cmd_test_commands() {
    hedgii_log "KAWAII" "🦔 Testing custom commands without full backup..."
    acquire_lock
    # STAGING_DIR is deliberately not set: the results stay on disk for inspection
    local staging_dir
    staging_dir=$(cleanup_staging)
    execute_custom_commands "$staging_dir"
    hedgii_log "INFO" "Check results in: $staging_dir"
}

# Everything a backup needs from the encryption settings
validate_encryption() {
    local encryption
    encryption=$(get_encryption) || return 1
    if [[ "$encryption" == "gpg" ]]; then
        hedgii_log "INFO" "🔐 Encryption: gpg (the passphrase file of this machine encrypts and decrypts)"
        # A mistyped or misplaced key means gpg, which is probably not what was wanted
        if jq -e '(.settings // {} | has("encryption") | not) and (has("encryption") or (.settings // {} | has("age_recipients_file")))' "$CONFIG_FILE" >/dev/null; then
            hedgii_log "WARN" "age seems to be wanted, but settings.encryption is not set: archives are encrypted with gpg"
        fi
        return 0
    fi
    require_age age age-keygen || return 1
    load_age_recipients || return 1
    hedgii_log "INFO" "🔐 Encryption: age encryption for ${#AGE_RECIPIENTS[@]} public key(s), id: $(age_recipient_ids)"
    if [[ ${#AGE_RECIPIENTS[@]} -eq 1 ]]; then
        hedgii_log "WARN" "Only one public key: if its private key is lost, every backup is lost. Add the public key of a spare pair"
    fi
    warn_gpg_leftovers
}

validate_extra_destinations() {
    local count i rc=0
    count=$(extra_destinations_count)
    for ((i = 0; i < count; i++)); do
        if load_destination "$i" && destination_usable; then
            hedgii_log "INFO" "📤 Extra destination $DEST_NAME: $DEST_REMOTE, every $DEST_DAYS day(s)${DEST_CLASS:+, $DEST_CLASS}"
        else
            rc=1
        fi
    done
    if [[ $count -gt 0 && "$(get_encryption)" == "gpg" ]]; then
        hedgii_log "WARN" "gpg mode: whoever takes this server also has the passphrase of these copies, and nobody can withdraw them before the end of their lock. The age mode avoids it"
    fi
    return $rc
}

cmd_validate_config() {
    hedgii_log "INFO" "🔍 Validating configuration..."
    if jq empty "$CONFIG_FILE" 2>/dev/null; then
        hedgii_log "INFO" "✓ Configuration JSON is valid"
        local custom_count source_count
        custom_count=$(jq '.custom_commands | length' "$CONFIG_FILE")
        source_count=$(jq '.backup_sources | length' "$CONFIG_FILE")
        hedgii_log "INFO" "📊 Found $custom_count custom commands, $source_count file sources"
        if [[ $((custom_count + source_count)) -eq 0 ]]; then
            hedgii_log "WARN" "Nothing to back up: backup_sources and custom_commands are empty, or misspelled"
        fi
        hedgii_log "INFO" "🚫 Effective global exclusions:"
        local excl idx src_excl
        excl=$(jq -r '(.exclusions // [])[] | "   - " + .' "$CONFIG_FILE")
        echo "${excl:-   (none)}"
        for ((idx=0; idx<source_count; idx++)); do
            src_excl=$(jq -r ".backup_sources[$idx].exclude // [] | .[]" "$CONFIG_FILE" | paste -sd, -)
            if [[ -n "$src_excl" ]]; then
                echo "   • $(jq -r ".backup_sources[$idx].source" "$CONFIG_FILE"): $src_excl"
            fi
        done
        for ((idx=0; idx<source_count; idx++)); do
            local src_path
            src_path=$(jq -r ".backup_sources[$idx].source" "$CONFIG_FILE")
            if [[ ! -e "$src_path" ]]; then
                hedgii_log "WARN" "Source not found: $src_path (backups will be incomplete and retention suspended: fix it or remove it)"
            elif source_unexpectedly_empty "$idx" "$src_path"; then
                hedgii_log "WARN" "Source is empty: $src_path (disk not mounted? If it's normal, add \"allow_empty\": true to this source)"
            fi
        done
        validate_encryption || return 1
        validate_extra_destinations || return 1
    else
        hedgii_log "ERROR" "✗ Configuration JSON is invalid"
        return 1
    fi
}

cmd_sync_status() {
    hedgii_log "INFO" "📊 Sync clients status:"
    local available_clients=($(detect_sync_clients))
    local sync_method
    sync_method=$(get_sync_method 2>/dev/null) || sync_method="none"

    hedgii_log "INFO" "Available clients: ${available_clients[*]:-}"
    hedgii_log "INFO" "Current method: $sync_method"

    local client remotes
    for client in "${available_clients[@]:-}"; do
        case "$client" in
            "rclone")
                remotes=$(hedgii_rclone listremotes 2>/dev/null | wc -l)
                hedgii_log "INFO" "rclone: $remotes remotes configured"
                ;;
            "onedrive")
                if [[ -f "/etc/hedgii/onedrive/config" ]]; then
                    hedgii_log "INFO" "OneDrive: configured"
                else
                    hedgii_log "INFO" "OneDrive: not configured"
                fi
                ;;
        esac
    done
    show_extra_destinations
}

# Command handling with enhanced multi-sync support
case "${1:-curl}" in
    "curl")
        hedgii_curl
        ;;
    "peek")
        hedgii_peek
        ;;
    "prune")
        hedgii_prune "${2:-}"
        ;;
    "guard")
        hedgii_log "INFO" "Hedgii is guarding your data 24/7! 🛡️"
        ;;
    "test-commands")
        cmd_test_commands
        ;;
    "validate-config")
        cmd_validate_config
        ;;
    "test-sync")
        hedgii_log "KAWAII" "🧪 Testing sync clients..."
        test_sync_clients || exit 1
        ;;
    "setup-rclone")
        setup_rclone || exit 1
        ;;
    "setup-sync")
        hedgii_log "KAWAII" "🔧 Setting up sync configuration..."
        setup_sync_wizard
        ;;
    "setup-onedrive")
        hedgii_log "KAWAII" "🔄 Setting up OneDrive client..."
        setup_onedrive_client
        ;;
    "sync-status")
        cmd_sync_status
        ;;
    "edit-config")
        hedgii_edit_config
        ;;
    "change-passphrase")
        hedgii_change_passphrase
        ;;
    "compression-info")
        show_compression_info
        ;;
    "verify")
        shift
        hedgii_verify "$@"
        ;;
    "test-notify")
        hedgii_log "KAWAII" "📣 Testing notifications..."
        hedgii_test_notify
        ;;
    "version"|"--version"|"-v")
        echo "Hedgii $HEDGII_VERSION"
        ;;
    *)
        echo "🦔 Hedgii $HEDGII_VERSION - Commands:"
        echo "  curl              - Backup your data with enhanced sync (default)"
        echo "  peek              - Check backup status"
        echo "  prune [--dry-run|--force] - Apply retention policy to local/remote backups"
        echo "  verify [--remote|--local] [--archive NAME] [--identity PRIVATE_KEY_FILE]"
        echo "                    - Download, decrypt and test the latest backup"
        echo "                      (age: without the private key, compare checksums only)"
        echo "  guard             - View protection status"
        echo "  test-commands     - Test custom commands without full backup"
        echo "  validate-config   - Validate configuration file"
        echo "  edit-config       - Edit configuration with nano"
        echo "  change-passphrase - Change GPG encryption passphrase (gpg mode)"
        echo "  compression-info  - Show current compression format information"
        echo "  version           - Show the Hedgii version"
        echo "  test-notify       - Send a test message on each configured notification channel"
        echo ""
        echo "🔄 Sync Commands:"
        echo "  test-sync         - Test available sync clients"
        echo "  setup-sync        - Interactive sync setup wizard"
        echo "  setup-rclone      - Guided rclone setup + write test"
        echo "  setup-onedrive    - Setup OneDrive client specifically"
        echo "  sync-status       - Show sync clients status"
        ;;
esac
