#!/bin/bash
# 🦔 Installer tests: runs the real install.sh and uninstall.sh as root, on a throw-away copy of
# /etc, /usr and /var (overlay in a private mount namespace). The machine itself is never modified.
# Downloads the pinned age release. Usage: sudo bash tests/install.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[[ $EUID -eq 0 ]] || { echo "Needs root: sudo bash tests/install.sh" >&2; exit 1; }

if [[ -z "${HEDGII_TEST_SANDBOX:-}" ]]; then
    HEDGII_TEST_SANDBOX=$(mktemp -d); export HEDGII_TEST_SANDBOX
    rc=0; unshare --mount --propagation private bash "$0" || rc=$?
    rmdir "$HEDGII_TEST_SANDBOX"
    exit $rc
fi
TMP="$HEDGII_TEST_SANDBOX"
mount -t tmpfs tmpfs "$TMP"
for dir in etc usr var; do
    mkdir -p "$TMP/$dir.up" "$TMP/$dir.work"
    mount -t overlay overlay -o "lowerdir=/$dir,upperdir=$TMP/$dir.up,workdir=$TMP/$dir.work" "/$dir"
done
rm -rf /etc/hedgii /var/backups/hedgii    # the copies

fail=0
ok()   { echo "ok   - $*"; }
ko()   { echo "FAIL - $*"; fail=1; }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else ko "$name"; fi; }
refute() { local name="$1"; shift; if "$@"; then ko "$name"; else ok "$name"; fi; }

# Packages are already there, and no service is to be restarted
mkdir "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' | tee "$TMP/bin/apt-get" "$TMP/bin/systemctl" "$TMP/bin/service" > "$TMP/bin/clear"
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:/usr/local/sbin:/usr/local/bin:$PATH" TERM=dumb
CFG=/etc/hedgii/hedgii_config.json
install() { rc=0; (cd "$ROOT" && bash install.sh) > "$TMP/out" 2>&1 || rc=$?; }
uninstall() { rc=0; (cd "$ROOT" && printf 'yes\n%s\n' "$1" | bash uninstall.sh) > "$TMP/out" 2>&1 || rc=$?; }

# age isn't there yet for the keys below: installed by the script itself, in its own directory
bash "$ROOT/scripts/install-age.sh" --prefix "$TMP/age" > "$TMP/out" 2>&1 || { cat "$TMP/out"; exit 1; }
# /tmp mounted noexec, as on many hardened servers
mkdir "$TMP/noexec"; mount -t tmpfs -o noexec tmpfs "$TMP/noexec"
rc=0; TMPDIR="$TMP/noexec" bash "$ROOT/scripts/install-age.sh" --prefix "$TMP/age2" > "$TMP/out" 2>&1 || rc=$?
check "install-age with a noexec /tmp (got $rc)" test "$rc" -eq 0 -a -x "$TMP/age2/age" -a -x "$TMP/age2/age-keygen"
rc=0; bash "$ROOT/scripts/install-age.sh" --arch "$([[ $(uname -m) == x86_64 ]] && echo arm64 || echo amd64)" --prefix "$TMP/age3" > "$TMP/out" 2>&1 || rc=$?
check "install-age: binary of another architecture refused, nothing left (got $rc)" test "$rc" -ne 0 -a -z "$(ls -A "$TMP/age3")"
umask 077
for k in main spare; do "$TMP/age/age-keygen" -pq > "$TMP/$k.key" 2>/dev/null; "$TMP/age/age-keygen" -y "$TMP/$k.key" > "$TMP/$k.pub"; done
"$TMP/age/age-keygen" -pq=false 2>/dev/null | "$TMP/age/age-keygen" -y > "$TMP/classic.pub" 2>/dev/null
umask 022
secret=$(grep -v '^#' "$TMP/main.key")

# --- New installation, age ---
install < <(printf '%s\n' n 2 "" "$secret" "$(cat "$TMP/classic.pub")" "not a key" "$(cat "$TMP/main.pub")" "$(cat "$TMP/spare.pub")" "" 3 15 y)
check "age install exits 0 (got $rc)" test "$rc" -eq 0
check "age install: mode set" test "$(jq -r .settings.encryption "$CFG")" = age
check "age install: remote folder of its own" test "$(jq -r .settings.rclone_remote "$CFG")" = "onedrive:hedgii-backups/$(hostname | tr -c 'A-Za-z0-9\n-' '-')/"
check "age install: both public keys saved, nothing else" diff <(cat "$TMP/main.pub" "$TMP/spare.pub") /etc/hedgii/recipients.txt
check "age install: private key refused with an explanation" grep -q 'PRIVATE key' "$TMP/out"
refute "age install: private key saved nowhere" grep -rqF "$secret" /etc/hedgii /var/log/hedgii /var/backups
check "age install: no passphrase created" test ! -e /etc/hedgii/gpg_passphrase
check "age install: pinned age in /usr/local/bin" test "$(/usr/local/bin/age --version)" = "v$(sed -n 's/^AGE_VERSION="\(.*\)"/\1/p' "$ROOT/scripts/install-age.sh")"
check "age install: age-keygen too" cmp -s "$TMP/age/age-keygen" /usr/local/bin/age-keygen
check "age install: configuration still private" test "$(stat -c %a "$CFG")" = 600
check "age install: installed hedgii accepts the configuration" hedgii validate-config
check "age install: cron runs the backup" grep -q '^15 3 .*hedgii curl' /etc/cron.d/hedgii-backup

# Real backup with the installed command and paths, restored with the private key only
mkdir -p "$TMP/src" "$TMP/remote"; echo precious > "$TMP/src/file.txt"
printf '[test]\ntype = local\n' > /etc/hedgii/rclone.conf
jq --arg s "$TMP/src" --arg r "test:$TMP/remote/" '.backup_sources = [{source: $s, destination: "data", description: "x"}] | .custom_commands = [] | .settings.sync_method = "rclone" | .settings.rclone_remote = $r | .settings.staging_dir = "/var/tmp/hedgii"' "$CFG" > "$TMP/cfg" && cat "$TMP/cfg" > "$CFG"
rc=0; hedgii curl > "$TMP/out" 2>&1 || rc=$?
check "age install: backup exits 0 (got $rc)" test "$rc" -eq 0
rc=0; bash "$ROOT/scripts/decrypt.sh" --identity "$TMP/main.key" "$TMP"/remote/hedgii_backup_*.zip.age "$TMP/restored" >> "$TMP/out" 2>&1 || rc=$?
check "age install: backup restored (got $rc)" cmp "$TMP/src/file.txt" "$TMP/restored/data/file.txt"

# --- Second run on the same machine: nothing asked again, nothing changed ---
before=$(sha256sum "$CFG" /etc/hedgii/recipients.txt)
install < <(printf '%s\n' n 3 15 y)
check "age reinstall exits 0 (got $rc)" test "$rc" -eq 0
check "age reinstall keeps the configuration and the keys" test "$(sha256sum "$CFG" /etc/hedgii/recipients.txt)" = "$before"
# A refused configuration is said out loud
cp "$TMP/classic.pub" /etc/hedgii/recipients.txt
install < <(printf '%s\n' n 3 15 y)
check "install with a refused public key: loud error" grep -q 'backups will NOT run' "$TMP/out"
uninstall 1
check "uninstall exits 0 (got $rc)" test "$rc" -eq 0
check "uninstall: reminds about the private key" grep -q 'age private key' "$TMP/out"
check "uninstall: archives kept" bash -c 'compgen -G "/var/backups/hedgii/hedgii_backup_*.age" >/dev/null'

# --- Existing gpg installation, from before the age mode ---
rm -rf /etc/hedgii /var/backups/hedgii; mkdir -p /etc/hedgii
jq 'del(.settings.encryption, .settings.age_recipients_file)' "$ROOT/config/hedgii_config.json.example" > "$CFG"
echo "old passphrase" > /etc/hedgii/gpg_passphrase
rm -f /usr/local/bin/age /usr/local/bin/age-keygen
before=$(sha256sum "$CFG" /etc/hedgii/gpg_passphrase)
install < <(printf '%s\n' n 2 0 y)
check "gpg upgrade exits 0 (got $rc)" test "$rc" -eq 0
check "gpg upgrade: same configuration and passphrase" test "$(sha256sum "$CFG" /etc/hedgii/gpg_passphrase)" = "$before"
refute "gpg upgrade: no encryption question" grep -q 'should your backups be encrypted' "$TMP/out"
check "gpg upgrade: age not installed" test ! -e /usr/local/bin/age

# --- New installation, default answer: gpg ---
rm -rf /etc/hedgii
install < <(printf '%s\n' n "" "new passphrase" "new passphrase" 2 0 y)
check "default install exits 0 (got $rc)" test "$rc" -eq 0
check "default install: gpg mode" test "$(jq -r .settings.encryption "$CFG")" = gpg
check "default install: passphrase saved" test "$(cat /etc/hedgii/gpg_passphrase)" = "new passphrase"
check "default install: age not installed" test ! -e /usr/local/bin/age

[[ $fail -eq 0 ]] || { echo "---- last output ----"; tail -n 40 "$TMP/out"; }
exit $fail
