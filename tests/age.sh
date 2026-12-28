#!/bin/bash
# 🦔 Failure and safety tests of the age mode (#35). The nominal round trips are in integration.sh.
# No secrets: every key is generated here and dies with the temp dir. Root (or passwordless sudo)
# is only used to mount a tiny tmpfs for the full disk test.
# Usage: tests/age.sh [section...]   (default: all of them, see SECTIONS)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SECTIONS=(config dependencies keys control disk upload interrupt parallel verify retention incomplete_age incomplete_gpg gpg names restore tools)

for dep in age age-keygen cmp diff flock gpg jq perl python3 rclone rsync tar unzip zip; do
    command -v "$dep" >/dev/null 2>&1 || { echo "Missing dependency: $dep" >&2; exit 1; }
done
REAL_AGE=$(command -v age)
REAL_KEYGEN=$(command -v age-keygen)

# Sections share nothing: each one runs in its own process and temp dir, all at the same time
if [[ $# -ne 1 ]]; then
    [[ $# -gt 0 ]] && SECTIONS=("$@")
    logs=$(mktemp -d); trap 'rm -rf "$logs"' EXIT
    pids=()
    for section in "${SECTIONS[@]}"; do
        bash "$0" "$section" > "$logs/$section" 2>&1 &
        pids+=($!)
    done
    rc=0
    for i in "${!SECTIONS[@]}"; do
        wait "${pids[$i]}" || rc=1
        echo "## ${SECTIONS[$i]}"; cat "$logs/${SECTIONS[$i]}"
    done
    exit $rc
fi
SECTION="$1"

TMP="$(mktemp -d)"
MOUNTED=""
cleanup() {
    [[ -z "$MOUNTED" ]] || $SUDO umount "$MOUNTED" 2>/dev/null || true
    [[ -n "${KEEP_TMP:-}" ]] || rm -rf "$TMP"
}
trap cleanup EXIT
SUDO=""

fail=0
count=0
ok()   { echo "ok   - $*"; count=$((count + 1)); }
ko()   { echo "FAIL - $*"; fail=1; }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else ko "$name"; fi; }
refute() { local name="$1"; shift; if "$@"; then ko "$name"; else ok "$name"; fi; }

SRC="$TMP/src"; REMOTE="$TMP/remote"; BACKUPS="$TMP/backups"; KEYS="$TMP/keys"
mkdir -p "$SRC/dir" "$REMOTE" "$BACKUPS" "$KEYS"
echo "precious" > "$SRC/dir/file.txt"
echo "hedgii-test-passphrase" > "$TMP/passphrase"; chmod 600 "$TMP/passphrase"
printf '[test]\ntype = local\n' > "$TMP/rclone.conf"
umask 077
age-keygen -pq > "$KEYS/main.key" 2>/dev/null;        age-keygen -y "$KEYS/main.key" > "$KEYS/main.pub"
age-keygen -pq > "$KEYS/spare.key" 2>/dev/null;       age-keygen -y "$KEYS/spare.key" > "$KEYS/spare.pub"
age-keygen -pq > "$KEYS/other.key" 2>/dev/null
age-keygen -pq=false > "$KEYS/classic.key" 2>/dev/null; age-keygen -y "$KEYS/classic.key" > "$KEYS/classic.pub" 2>/dev/null
umask 022
cat "$KEYS/main.pub" "$KEYS/spare.pub" > "$TMP/recipients.txt"

export HEDGII_CONFIG_FILE="$TMP/config.json"
export HEDGII_LOG_FILE="$TMP/hedgii.log"
LEDGER="$BACKUPS/hedgii_checksums.$(hostname | tr -c 'A-Za-z0-9\n-' '-').$(realpath -m "$HEDGII_CONFIG_FILE" | tr -d '\n' | sha256sum | cut -c1-8).sha256"   # checksums of the age archives
export HEDGII_LOCK_FILE="$TMP/hedgii.lock"

# write_config <format> [extra jq filter]: age mode by default
write_config() {
    jq -n --arg src "$SRC" --arg tmp "$TMP" --arg fmt "$1" --arg remote "test:$REMOTE/" '{
        backup_sources: [{source: $src, destination: "data", description: "Source"}],
        custom_commands: [{command: ("echo ran >> " + $tmp + "/collected; echo dump-data"), description: "Fake dump",
            output_file: "databases/dump.sql", timeout: 60, continue_on_error: false}],
        settings: {
            encryption: "age", age_recipients_file: ($tmp + "/recipients.txt"),
            staging_dir: ($tmp + "/staging"), backup_dir: ($tmp + "/backups"), compression_format: $fmt,
            sync_method: "rclone", rclone_remote: $remote, rclone_config: ($tmp + "/rclone.conf")
        }
    } | '"${2:-.}" > "$HEDGII_CONFIG_FILE"
}
GPG_SETTINGS='del(.settings.encryption, .settings.age_recipients_file) | .settings.encrypt_passphrase_file = ($tmp + "/passphrase")'

hedgii() { bash "$ROOT/hedgii.sh" "$@" >>"$TMP/run.out" 2>&1; }
run_rc() { rc=0; "$@" >>"$TMP/run.out" 2>&1 || rc=$?; }
archives() { find "$BACKUPS" -maxdepth 1 -type f -name 'hedgii_backup_*' ! -name '*.uploaded' ! -name '*.partial' -printf '%f\n' | sort; }
newest() { find "$BACKUPS" -maxdepth 1 -name "hedgii_backup_*.${1:-age}" -printf '%T@ %p\n' | sort -rn | head -1 | cut -d' ' -f2-; }
no_staging() { [[ -z "$(find "$TMP" -maxdepth 1 -name 'staging*' -print -quit)" ]]; }
logged() { grep -qE -- "$1" "$TMP/run.out"; }

# Old uploaded backups that retention would delete right after a successful run: a failed run must
# leave them alone. "snapshot" records the state to compare with "unchanged".
old_backups() {
    local f
    for f in hedgii_backup_20200101_000000.tar.gz.gpg hedgii_backup_20200102_000000.zip.age hedgii_backup_20200103_000000.tar.gz.age; do
        echo "old $f" > "$BACKUPS/$f"; touch -d '2020-01-05' "$BACKUPS/$f"; touch "$BACKUPS/$f.uploaded"
        echo "old $f" > "$REMOTE/$f"; touch -d '2020-01-05' "$REMOTE/$f"
    done
}
AGGRESSIVE='.retention = {local_keep_last: 0, local_keep_days: 0, remote_keep_days: 1}'
state() { (cd "$TMP" && find backups remote -type f -exec sha256sum {} + | sort -k2); }
snapshot() { state > "$TMP/snapshot"; }
unchanged() { diff "$TMP/snapshot" <(state) >>"$TMP/run.out"; }

# --- A recipients file or a mode that can't be trusted stops the run before anything is collected ---
section_config() {
    old_backups
    refused() { # <label> <recipients content> [message]
        write_config tar.gz "$AGGRESSIVE"
        printf '%s' "$2" > "$TMP/recipients.txt"
        : > "$TMP/run.out"; : > "$TMP/collected"; snapshot
        run_rc hedgii validate-config; check "$1: validate-config exits 1 (got $rc)" test "$rc" -eq 1
        run_rc hedgii curl;            check "$1: curl exits 1 (got $rc)" test "$rc" -eq 1
        check "$1: nothing collected, old backups untouched" bash -c '[[ ! -s "$1" ]]' _ "$TMP/collected"
        check "$1: old backups untouched" unchanged
        [[ -z "${3:-}" ]] || check "$1: the message says why" logged "$3"
        refute "$1: the content of the file is not logged" bash -c 'grep -vE "^(#.*)?$" "$1" | cut -c1-40 | grep -qFf - "$2" "$3"' _ "$TMP/recipients.txt" "$TMP/run.out" "$HEDGII_LOG_FILE"
    }
    refused "empty recipients" "" "[Nn]o public key"
    refused "comments only" $'# my key goes here\n\n' "[Nn]o public key"
    refused "classic public key" "$(cat "$KEYS/classic.pub")" "post-quantum"
    refused "post-quantum + classic keys" "$(cat "$KEYS/main.pub" "$KEYS/classic.pub")" "line 2.*post-quantum"
    refused "SSH public key" "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM1WpnEswJLPzvXJDiswowy48U+G+G1kmgwUE2eaRHZG me" "line 1"
    refused "private key instead of the public one" "$(cat "$KEYS/main.key")" "PRIVATE"
    refused "classic private key" "$(cat "$KEYS/classic.key")" "PRIVATE"
    refused "private key pasted after the public key" "$(cat "$KEYS/main.pub"; grep -v '^#' "$KEYS/main.key")" "PRIVATE"
    refused "private key in a comment" "$(cat "$KEYS/main.pub"; grep -v '^#' "$KEYS/main.key" | sed 's/^/# /')" "PRIVATE"
    refused "lower-case private key" "$(cat "$KEYS/main.pub"; grep -v '^#' "$KEYS/main.key" | tr '[:upper:]' '[:lower:]')" "PRIVATE"
    local pub; pub=$(cat "$KEYS/main.pub")
    refused "mistyped public key" "${pub:0:100}$([[ "${pub:100:1}" == q ]] && echo p || echo q)${pub:101}" "line 1"
    refused "truncated public key" "${pub:0:900}" "line 1"
    refused "two keys on one line" "$pub $(cat "$KEYS/spare.pub")" "line 1"

    write_config tar.gz
    iconv -f UTF-8 -t UTF-16 "$KEYS/main.pub" > "$TMP/recipients.txt"
    run_rc hedgii validate-config; check "UTF-16 file (PowerShell redirect) exits 1 (got $rc)" test "$rc" -eq 1
    iconv -f UTF-8 -t UTF-16 "$KEYS/main.key" > "$TMP/recipients.txt"; : > "$TMP/run.out"
    run_rc hedgii validate-config; check "UTF-16 private key exits 1 (got $rc)" test "$rc" -eq 1
    check "UTF-16 private key: recognized as a private key" logged PRIVATE
    rm -f "$TMP/recipients.txt"
    run_rc hedgii validate-config; check "missing recipients file: validate-config exits 1 (got $rc)" test "$rc" -eq 1
    : > "$TMP/collected"
    run_rc hedgii curl; check "missing recipients file: curl exits 1 (got $rc)" test "$rc" -eq 1
    check "missing recipients file: nothing collected" test ! -s "$TMP/collected"
    mkdir "$TMP/recipients.txt"
    run_rc hedgii validate-config; check "a directory as recipients file exits 1 (got $rc)" test "$rc" -eq 1
    rmdir "$TMP/recipients.txt"

    # Never a silent fallback to gpg
    cat "$KEYS/main.pub" "$KEYS/spare.pub" > "$TMP/recipients.txt"
    local mode
    for mode in '"AGE"' '"aes"' '""' 'null' 'true' '["age"]'; do
        write_config tar.gz ".settings.encryption = $mode | .settings.encrypt_passphrase_file = (\$tmp + \"/passphrase\")"
        snapshot
        run_rc hedgii validate-config; check "encryption = $mode: validate-config exits 1 (got $rc)" test "$rc" -eq 1
        run_rc hedgii curl; check "encryption = $mode: curl exits 1 (got $rc)" test "$rc" -eq 1
        check "encryption = $mode: no archive" unchanged
    done

    # A mistyped setting leaves the gpg mode: say it
    for mode in '.settings.encrypton = "age" | del(.settings.encryption)' '.encryption = "age" | del(.settings.encryption, .settings.age_recipients_file)'; do
        write_config tar.gz "$mode | .settings.encrypt_passphrase_file = (\$tmp + \"/passphrase\")"; : > "$TMP/run.out"
        run_rc hedgii validate-config
        check "misplaced setting: validate-config shows the gpg mode" logged 'Encryption: gpg'
        check "misplaced setting: WARN" logged 'WARN.*settings\.encryption'
    done
    write_config tar.gz; : > "$TMP/run.out"; run_rc hedgii validate-config
    refute "right setting: no WARN about it" logged 'WARN.*settings\.encryption'
    # Harmless variations are accepted
    write_config tar.gz
    { printf '# main\r\n\r\n  %s \r\n' "$(cat "$KEYS/main.pub")"; printf '\t%s' "$(cat "$KEYS/spare.pub")"; } > "$TMP/recipients.txt"
    : > "$TMP/run.out"
    run_rc hedgii validate-config; check "CRLF, comments, spaces, no final newline: accepted (got $rc)" test "$rc" -eq 0
    check "validate-config counts 2 keys" logged '2 public key'
    run_rc hedgii curl; check "CRLF recipients: curl exits 0 (got $rc)" test "$rc" -eq 0
    check "CRLF recipients: the last key (no newline) can decrypt" bash -c 'age -d -i "$1" "$2" | tar -tzf - >/dev/null' _ "$KEYS/spare.key" "$(newest)"
    cp "$KEYS/main.pub" "$TMP/recipients.txt"; : > "$TMP/run.out"
    run_rc hedgii validate-config; check "single key: accepted (got $rc)" test "$rc" -eq 0
    check "single key: a spare key is advised" logged 'WARN.*[Oo]nly one'
    chmod 666 "$TMP/recipients.txt"; : > "$TMP/run.out"
    run_rc hedgii validate-config
    check "recipients file writable by others: WARN" logged 'WARN.*writable'
}

# --- age missing or too old ---
section_dependencies() {
    local tools="$TMP/tools" fake="$TMP/fake" v
    old_backups; write_config tar.gz "$AGGRESSIVE"; snapshot
    mkdir -p "$tools" "$fake"
    # The same PATH without age: directories that hold it are replaced by links to their other tools.
    # "without <tool...>" sets NO_PATH.
    without() {
        local dir f tool copy skip; local -a dirs; IFS=: read -ra dirs <<<"$PATH"
        NO_PATH=""
        for dir in "${dirs[@]}"; do
            skip=""; for tool in "$@"; do [[ ! -e "$dir/$tool" ]] || skip=1; done
            if [[ -n "$skip" ]]; then
                copy=$(mktemp -d "$tools/XXXXXX")
                for f in "$dir"/*; do [[ " $* " == *" ${f##*/} "* ]] || ln -s "$f" "$copy/"; done
                dir="$copy"
            fi
            NO_PATH+="${NO_PATH:+:}$dir"
        done
    }
    : > "$TMP/collected"
    without age age-keygen
    run_rc env PATH="$NO_PATH" bash "$ROOT/hedgii.sh" curl
    check "age missing: curl exits 1 (got $rc)" test "$rc" -eq 1
    check "age missing: named in the message" logged 'Missing dependency: age'
    run_rc env PATH="$NO_PATH" bash "$ROOT/hedgii.sh" validate-config
    check "age missing: validate-config exits 1 (got $rc)" test "$rc" -eq 1
    without age-keygen
    run_rc env PATH="$NO_PATH" bash "$ROOT/hedgii.sh" curl
    check "age-keygen missing: curl exits 1 (got $rc)" test "$rc" -eq 1
    check "age-keygen missing: named in the message" logged 'Missing dependency: age-keygen'

    fake_version() { # <binary> <real> <version line>
        printf '#!/bin/sh\n[ "$1" = --version ] && { echo "%s"; exit 0; }\nexec "%s" "$@"\n' "$3" "$2" > "$fake/$1"
        chmod +x "$fake/$1"
    }
    for v in "1.1.1" "v1.2.1" "1.2.1-1+b5" "v1.3.0" "0.9" "(devel)" ""; do
        fake_version age "$REAL_AGE" "$v"; rm -f "$fake/age-keygen"
        run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
        check "age '$v': curl exits 1 (got $rc)" test "$rc" -eq 1
        fake_version age-keygen "$REAL_KEYGEN" "$v"; rm -f "$fake/age"
        run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
        check "age-keygen '$v': curl exits 1 (got $rc)" test "$rc" -eq 1
    done
    check "too old: nothing collected" test ! -s "$TMP/collected"
    check "too old: old backups untouched" unchanged
    check "too old: the message gives the minimum" logged '1\.1\.1.*1\.3\.1'
    write_config tar.gz
    for v in "v1.3.1" "1.10.0" "v2.0.0"; do
        fake_version age "$REAL_AGE" "$v"; fake_version age-keygen "$REAL_KEYGEN" "$v"
        run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" validate-config
        check "age '$v': accepted (got $rc)" test "$rc" -eq 0
    done
    # The other way round: age mode doesn't need gpg, gpg mode doesn't need age
    without gpg
    run_rc env PATH="$NO_PATH" bash "$ROOT/hedgii.sh" curl
    check "age mode without gpg installed: curl exits 0 (got $rc)" test "$rc" -eq 0
}

# --- No private key ever reaches the disk, the logs, or the process list ---
section_keys() {
    local spy="$TMP/spy"
    mkdir -p "$spy/bin" "$spy/found"
    # Records every generated key, outside of the places searched below
    printf '#!/bin/sh\nout=$("%s" "$@") || exit $?\nprintf "%%s\\n" "$out" | grep -o "AGE-SECRET-KEY-[A-Z0-9-]*" >> "%s/generated"\nprintf "%%s\\n" "$out"\n' \
        "$REAL_KEYGEN" "$spy" > "$spy/bin/age-keygen"
    # While age runs (encryption, then control), looks for these keys on disk and in /proc
    cat > "$spy/bin/age" <<EOF
#!/bin/bash
if [[ "\$1" != --version && -s "$spy/generated" ]]; then
    grep -rlFf "$spy/generated" "$TMP" /dev/shm /tmp/hedgii* --exclude-dir=spy >> "$spy/found/disk" 2>/dev/null
    for p in /proc/[0-9]*; do
        tr '\\0' '\\n' < "\$p/cmdline" 2>/dev/null | grep -qFf "$spy/generated" && echo "\$p" >> "$spy/found/cmdline"
        tr '\\0' '\\n' < "\$p/environ" 2>/dev/null | grep -qFf "$spy/generated" && echo "\$p" >> "$spy/found/environ"
    done
    echo "\$1" >> "$spy/calls"
fi
exec "$REAL_AGE" "\$@"
EOF
    chmod +x "$spy/bin/"*
    local fmt
    for fmt in tar.gz zip; do
        write_config "$fmt"
        # The caller may already export variables of the same name: bash would export the new values too
        run_rc env PATH="$spy/bin:$PATH" AGE_IDENTITY=x AGE_CONTROL_RECIPIENT=x bash -a -x "$ROOT/hedgii.sh" curl
        check "$fmt: curl exits 0 (got $rc)" test "$rc" -eq 0
    done
    local keys; keys=$(sort -u "$spy/generated" | wc -l)
    check "one new control key per run (got $keys)" test "$keys" -eq 2
    check "the spy saw the control decryption" grep -q '^-d' "$spy/calls"
    check "no private key on disk while age runs" test ! -s "$spy/found/disk"
    check "no private key in process arguments" test ! -s "$spy/found/cmdline"
    check "no private key in process environments" test ! -s "$spy/found/environ"
    refute "no private key left on disk or in the logs, even with bash -x" grep -rqFf "$spy/generated" "$TMP" /dev/shm --exclude-dir=spy
    refute "no AGE-SECRET-KEY in the bash -x trace" grep -q 'AGE-SECRET-KEY-PQ-1' "$TMP/run.out"
    # The header holds one stanza per recipient, plus the control one, whose key is gone
    local archive; archive=$(newest zip)
    check "both configured keys decrypt" bash -c 'for k in "$1/main.key" "$1/spare.key"; do age -d -i "$k" "$2" >/dev/null || exit 1; done' _ "$KEYS" "$(newest)"
    refute "another key does not" age -d -i "$KEYS/other.key" "$(newest)" -o /dev/null
    # Everything the server keeps is not enough to decrypt
    refute "the config holds no private key path" grep -qi 'identity\|secret' "$HEDGII_CONFIG_FILE"
    # Key generation failure
    printf '#!/bin/sh\n[ "$1" = --version ] && exec "%s" "$@"\nexit 1\n' "$REAL_KEYGEN" > "$spy/bin/age-keygen"
    snapshot
    run_rc env PATH="$spy/bin:$PATH" bash "$ROOT/hedgii.sh" curl
    check "control key generation fails: curl exits 3 (got $rc)" test "$rc" -eq 3
    check "control key generation fails: no archive" unchanged
}

# --- An archive that can't be decrypted entirely is never kept, sent or announced ---
section_control() {
    local fake="$TMP/fake"; mkdir -p "$fake"
    # Fake age: the real one, then $1 (python, "b" = bytes of the output) applied to the archive
    sabotage() {
        cat > "$fake/age" <<EOF
#!/bin/bash
"$REAL_AGE" "\$@" || exit \$?
[[ "\$1" == -d || "\$1" == --version ]] && exit 0
while [[ \$# -gt 0 ]]; do [[ "\$1" == -o ]] && out="\$2"; shift; done
[[ -n "\$out" ]] || exit 0
python3 -I - "\$out" <<'PY'
import sys
b = bytearray(open(sys.argv[1], "rb").read())
$1
open(sys.argv[1], "wb").write(b)
PY
EOF
        chmod +x "$fake/age"
    }
    head -c 300000 /dev/urandom > "$SRC/dir/random.bin"   # several age chunks
    old_backups
    local fmt label
    healthy() { # Without this, "exits 3" could come from anything else than the sabotage
        for fmt in tar.gz zip; do
            write_config "$fmt"
            run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
            check "$1 ($fmt): curl exits 0 (got $rc)" test "$rc" -eq 0
        done
        sleep 1   # names have a one second resolution
    }
    sabotage 'pass'; healthy "same fake age, archive left intact"
    broken() { # <label>
        for fmt in tar.gz zip; do
            write_config "$fmt" "$AGGRESSIVE"; snapshot; : > "$TMP/run.out"
            run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
            check "$1 ($fmt): curl exits 3 (got $rc)" test "$rc" -eq 3
            check "$1 ($fmt): nothing kept, nothing sent, old backups untouched" unchanged
            refute "$1 ($fmt): not announced as a success" logged 'completed successfully|status=success'
            check "$1 ($fmt): staging removed" no_staging
        done
    }
    sabotage 'b[len(b)//2] ^= 1';           broken "one bit flipped in the payload"
    sabotage 'b[200] ^= 1';                 broken "one bit flipped in the header"
    sabotage 'b[-1] ^= 1';                  broken "last byte altered"
    sabotage 'del b[-1:]';                  broken "last byte missing"
    sabotage 'del b[len(b)//2:]';           broken "truncated in the middle"
    # Cut exactly between two age chunks (65536 + 16 bytes after header and nonce)
    sabotage 'h = b.index(b"\n--- ") + 1; h = b.index(b"\n", h) + 1; del b[h + 16 + 2 * 65552:]'
    broken "truncated at a chunk boundary"
    sabotage 'b.clear()';                   broken "empty output"
    sabotage 'b += b"x"';                   broken "one byte too many"
    # Encryption itself fails, with and without partial output
    printf '#!/bin/sh\ncase "$*" in *--version*|"-r "*"-o"*) ;; esac\nfor a; do [ "$a" = -o ] && { cat >/dev/null; exit 1; }; done\nexec "%s" "$@"\n' "$REAL_AGE" > "$fake/age"
    broken "age fails"
    check "age fails: reported as an encryption failure" logged 'Encryption failed \(age exit code 1\)'
    printf '#!/bin/sh\nfor a; do [ "$a" = -o ] && kill -9 $$; done\nexec "%s" "$@"\n' "$REAL_AGE" > "$fake/age"
    broken "age killed"
    printf '#!/bin/sh\n[ "$1" = -d ] && exit 1\nexec "%s" "$@"\n' "$REAL_AGE" > "$fake/age"
    broken "control decryption fails"
    rm -f "$fake/age"
    # The archiver dies in the middle: age sees a normal end of file and exits 0
    for label in tar zip; do
        printf '#!/bin/sh\n"%s" "$@" | head -c 2000\nexit 2\n' "$(command -v "$label")" > "$fake/$label"
        chmod +x "$fake/$label"
    done
    broken "archiver fails after some output"
    # ... or lies about its exit code: the listing of the control step sees the damage (tar.gz only)
    printf '#!/bin/sh\ncase "$1" in -c*) "%s" "$@" | head -c 2000; exit 0 ;; esac\nexec "%s" "$@"\n' "$(command -v tar)" "$(command -v tar)" > "$fake/tar"
    write_config tar.gz "$AGGRESSIVE"; snapshot
    run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
    check "tar.gz cut short with exit code 0: curl exits 3 (got $rc)" test "$rc" -eq 3
    check "tar.gz cut short with exit code 0: nothing kept" unchanged
    # Altered right after its control (bad disk, bad RAM): the recorded checksum is the one of the archive
    # that was decrypted, so verify sees it
    rm -f "$fake/"*
    printf '#!/bin/bash\n[[ "$1" == *.partial.* ]] && printf X >> "$1"\nexec "%s" "$@"\n' "$(command -v sync)" > "$fake/sync"; chmod +x "$fake/sync"
    write_config tar.gz '.retention = {local_keep_last: 99}'; sleep 1
    run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
    check "altered after its control: the run itself saw nothing (got $rc)" test "$rc" -eq 0
    run_rc hedgii verify --local
    check "altered after its control: verify exits 6 (got $rc)" test "$rc" -eq 6
    rm -f "$fake/"* "$(newest)" "$(newest).uploaded"
    # Config switched from gpg to age while the backup runs: the public keys were never loaded
    rm -f "$fake/"*
    write_config tar.gz "$AGGRESSIVE"; cp "$HEDGII_CONFIG_FILE" "$TMP/age.json"
    write_config tar.gz "$GPG_SETTINGS | $AGGRESSIVE | .custom_commands[0].command = \"cp \(\$tmp)/age.json \(\$tmp)/config.json; echo x\""; snapshot
    run_rc hedgii curl
    check "mode switched during the run: curl exits 3 (got $rc)" test "$rc" -eq 3
    check "mode switched during the run: nothing kept" unchanged
    # An archive of this name already exists (clock set back...): never overwritten
    rm -f "$fake/"*; mkdir -p "$fake"
    printf '#!/bin/sh\n[ "$1" = +%%Y%%m%%d_%%H%%M%%S ] && { echo 20200103_000000; exit; }\nexec "%s" "$@"\n' "$(command -v date)" > "$fake/date"; chmod +x "$fake/date"
    printf '#!/bin/sh\necho srv\n' > "$fake/hostname"; chmod +x "$fake/hostname"
    echo old > "$BACKUPS/hedgii_backup_20200103_000000_srv.tar.gz.age"
    write_config tar.gz '.retention = {local_keep_last: 99}'
    run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
    check "archive name already taken: curl exits 0 (got $rc)" test "$rc" -eq 0
    check "archive name already taken: the old one is untouched" test "$(cat "$BACKUPS/hedgii_backup_20200103_000000_srv.tar.gz.age")" = old
    check "archive name already taken: the new one has another name" age -d -i "$KEYS/main.key" -o /dev/null "$BACKUPS/hedgii_backup_20200103_000000_srv_2.tar.gz.age"
    rm -f "$BACKUPS"/hedgii_backup_20200103_000000_srv*
    # The checksum can't be recorded
    rm -f "$fake/"*
    healthy "no sabotage"
    write_config tar.gz "$AGGRESSIVE"; snapshot
    # Fails on anything bigger than a public key
    printf '#!/bin/bash\nf=$(mktemp); cat > "$f"; if [[ $(stat -c %%s "$f") -gt 2500 ]]; then rm "$f"; exit 1; fi; "%s" < "$f"; rm "$f"\n' "$(command -v sha256sum)" > "$fake/sha256sum"; chmod +x "$fake/sha256sum"
    rc=0; PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl >>"$TMP/run.out" 2>&1 || rc=$?
    check "checksum failure: curl exits 3 (got $rc)" test "$rc" -eq 3
    check "checksum failure: nothing kept" unchanged
    rm -f "$fake/"* "$LEDGER"; mkdir "$LEDGER"; snapshot
    run_rc hedgii curl
    check "checksums file not writable: curl exits 3 (got $rc)" test "$rc" -eq 3
    check "checksums file not writable: nothing kept" unchanged
    rmdir "$LEDGER"
}

# --- Disk full while encrypting ---
section_disk() {
    head -c 3000000 /dev/urandom > "$SRC/dir/random.bin"
    local no_check='.settings.min_free_space_ratio = 0' fmt
    [[ $EUID -eq 0 ]] || SUDO="sudo -n"
    # Really full: 1 MB filesystem for backup_dir
    if $SUDO mount -t tmpfs -o "size=1m,mode=777" tmpfs "$BACKUPS" 2>/dev/null; then
        MOUNTED="$BACKUPS"
        old_backups
        for fmt in tar.gz zip; do
            write_config "$fmt" "$AGGRESSIVE | $no_check"; snapshot
            run_rc hedgii curl
            check "full disk ($fmt): curl exits 3 (got $rc)" test "$rc" -eq 3
            check "full disk ($fmt): partial archive removed, old backups untouched" unchanged
            check "full disk ($fmt): staging removed" no_staging
        done
        # The archive fits, the checksum does not
        rm -f "$SRC/dir/random.bin"
        write_config tar.gz "$AGGRESSIVE | $no_check"
        run_rc hedgii curl; check "small archive fits again: curl exits 0 (got $rc)" test "$rc" -eq 0
        $SUDO umount "$BACKUPS"; MOUNTED=""
        head -c 3000000 /dev/urandom > "$SRC/dir/random.bin"
    else
        ko "full disk: needs root or passwordless sudo to mount a tmpfs"
    fi
    # Same thing through a file size limit (EFBIG)
    old_backups; write_config tar.gz "$AGGRESSIVE | $no_check | .settings.staging_mode = \"direct\""; snapshot
    rc=0; ( ulimit -f 1000; trap '' XFSZ; exec bash "$ROOT/hedgii.sh" curl ) >>"$TMP/run.out" 2>&1 || rc=$?
    check "write error: curl exits 3 (got $rc)" test "$rc" -eq 3
    check "write error: partial archive removed, old backups untouched" unchanged
    write_config tar.gz "$AGGRESSIVE | .settings.min_free_space_ratio = 1e18"; snapshot
    run_rc hedgii curl
    check "space check: curl exits 7 (got $rc)" test "$rc" -eq 7
    check "space check: old backups untouched" unchanged
}

# --- Upload failure ---
section_upload() {
    local fake="$TMP/fake" real; mkdir -p "$fake"; real=$(command -v rclone)
    printf '#!/bin/sh\nexit 0\n' > "$fake/sleep"   # no 30 s pauses between the attempts
    printf '#!/bin/sh\nfor a; do [ "$a" = copy ] && { echo "network down" >&2; exit 1; }; done\nexec "%s" "$@"\n' "$real" > "$fake/rclone"
    chmod +x "$fake/"*
    old_backups; write_config tar.gz "$AGGRESSIVE"
    (cd "$TMP" && find backups remote -type f | sort) > "$TMP/before"
    run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
    check "upload failure: curl exits 4 (got $rc)" test "$rc" -eq 4
    check "upload failure: no old backup deleted, local or remote" bash -c 'cd "$1" && while read -r f; do [[ -e "$f" ]] || exit 1; done < before' _ "$TMP"
    local archive; archive=$(newest)
    check "upload failure: the new archive is kept" test -s "$archive"
    check "upload failure: the new archive is not marked as uploaded" test ! -e "$archive.uploaded"
    check "upload failure: the kept archive is restorable" bash -c 'age -d -i "$1" "$2" | tar -tzf - >/dev/null' _ "$KEYS/main.key" "$archive"
    : > "$TMP/run.out"
    check "upload failure: peek lists the .age archive as never uploaded" hedgii peek
    check "upload failure: peek names it" logged "never uploaded.*$(basename "$archive")"
    # rclone says yes, but the remote holds half a file
    printf '#!/bin/bash\nfor a; do if [[ "$a" == copy ]]; then for f; do [[ -f "$f" && "$f" == *.age ]] && head -c 1000 "$f" > "%s/${f##*/}"; done; exit 0; fi; done\nexec "%s" "$@"\n' "$REMOTE" "$real" > "$fake/rclone"
    sleep 1; : > "$TMP/run.out"
    run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
    check "truncated upload: curl exits 4 (got $rc)" test "$rc" -eq 4
    check "truncated upload: not marked as uploaded" test ! -e "$(newest).uploaded"
    check "truncated upload: said" logged 'incomplete'
    printf '#!/bin/bash\nfor a; do if [[ "$a" == copy ]]; then for f; do [[ -f "$f" && "$f" == *.gpg ]] && head -c 100 "$f" > "%s/${f##*/}"; done; exit 0; fi; done\nexec "%s" "$@"\n' "$REMOTE" "$real" > "$fake/rclone"
    write_config tar.gz "$GPG_SETTINGS"; run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
    check "truncated upload, gpg: curl exits 4 (got $rc)" test "$rc" -eq 4
    write_config tar.gz "$AGGRESSIVE"
    # Left by an interrupted upload under the final name (rclone before 1.63 has no temporary name): the
    # next run must not take it for the archive, and then delete the only good copy
    local good_age good_gpg="$BACKUPS/hedgii_backup_20260102_000000.zip.gpg"
    good_age=$(newest); echo "a complete gpg archive" > "$good_gpg"; echo "a compl" > "$REMOTE/${good_gpg##*/}"
    write_config tar.gz '.retention = {local_keep_last: 0, local_keep_days: 0}'; : > "$TMP/run.out"; sleep 1
    run_rc hedgii curl
    check "after a truncated upload: next run exits 0 (got $rc)" test "$rc" -eq 0
    check "after a truncated upload: the good local .age copy is kept" test -s "$good_age" -a ! -e "$good_age.uploaded"
    check "after a truncated upload: the good local .gpg copy is kept" test -s "$good_gpg" -a ! -e "$good_gpg.uploaded"
    check "after a truncated upload: WARN names the file" logged "WARN.*$(basename "$good_age").*incomplete"
    check "after a truncated upload: verify of this archive exits 6" bash -c '! bash "$1/hedgii.sh" verify --remote --archive "$2" >/dev/null 2>&1' _ "$ROOT" "$(basename "$good_age")"
    # Copied by hand: the next run recognizes it
    archive="$good_age"
    cp "$archive" "$REMOTE/"
    write_config tar.gz
    run_rc hedgii curl
    check "archive found on the remote is marked as uploaded" test -e "$archive.uploaded"
}

# --- Interruption in the middle of the encryption, or of the control ---
section_interrupt() {
    local fake="$TMP/fake"; mkdir -p "$fake"
    cat > "$TMP/interrupt.py" <<'PY'
# interrupt.py <signal> <main|group> <flag file> <command...>: starts the command in its own process
# group, waits for the flag, sends the signal, prints "<exit code> <processes left>"
import os, signal, subprocess, sys, time
sig, target, flag, cmd = getattr(signal, "SIG" + sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
def alive(sid):
    n = 0
    for p in filter(str.isdigit, os.listdir("/proc")):
        try: f = open(f"/proc/{p}/stat").read().rsplit(")", 1)[1].split()
        except OSError: continue
        n += int(f[3]) == sid and f[0] != "Z"
    return n
p = subprocess.Popen(cmd, start_new_session=True, stdout=open(os.environ["OUT"], "a"), stderr=subprocess.STDOUT,
                     preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
end = time.time() + 30
while not os.path.exists(flag) and time.time() < end: time.sleep(0.05)
if not os.path.exists(flag): print("never-started 0"); p.kill(); sys.exit()
time.sleep(0.3)
(os.kill if target == "main" else os.killpg)(p.pid, sig)
try: rc = p.wait(20)
except subprocess.TimeoutExpired: rc = "timeout"
end = time.time() + 5
while alive(p.pid) and time.time() < end: time.sleep(0.1)
print(rc, alive(p.pid))
if alive(p.pid): os.killpg(p.pid, signal.SIGKILL)
PY
    slow() { # <encrypt|control|collect|upload>: raises the flag then hangs at that step
        rm -f "$fake/"* "$TMP/flag"
        case "$1" in
            encrypt) printf '#!/bin/sh\nfor a; do [ "$a" = -o ] && { head -c 100 > /dev/null; "%s" "$@" < /dev/null; touch "%s"; exec sleep 60; }; done\nexec "%s" "$@"\n' "$REAL_AGE" "$TMP/flag" "$REAL_AGE" > "$fake/age" ;;
            control) printf '#!/bin/sh\n[ "$1" = -d ] && { touch "%s"; exec sleep 60; }\nexec "%s" "$@"\n' "$TMP/flag" "$REAL_AGE" > "$fake/age" ;;
            upload) printf '#!/bin/bash\nfor a; do if [[ "$a" == copy ]]; then for f; do [[ -f "$f" && "$f" == *.age ]] && head -c 1000 "$f" > "%s/${f##*/}"; done; touch "%s"; exec sleep 60; fi; done\nexec "%s" "$@"\n' "$REMOTE" "$TMP/flag" "$(command -v rclone)" > "$fake/rclone" ;;
            collect) printf '#!/bin/sh\ncase " $* " in *" --dry-run "*) exec "%s" "$@" ;; esac\ntouch "%s"\nexec sleep 60\n' "$(command -v rsync)" "$TMP/flag" > "$fake/rsync" ;;
        esac
        chmod +x "$fake/"*
        # Records the control key to search for it afterwards
        printf '#!/bin/sh\nout=$("%s" "$@") || exit $?\nprintf "%%s\\n" "$out" | grep -o "AGE-SECRET-KEY-[A-Z0-9-]*" >> "%s/spy"\nprintf "%%s\\n" "$out"\n' "$REAL_KEYGEN" "$KEYS" > "$fake/age-keygen"
        chmod +x "$fake/age-keygen"
    }
    old_backups
    local step sig target result left label
    for step in encrypt control collect; do for sig in TERM INT HUP KILL; do for target in main group; do
        [[ "$sig" == KILL && "$target" == main ]] && continue   # nothing can react: the backup ends normally
        [[ "$sig" == INT && "$target" == main && "$step" == collect ]] && continue
        label="$sig to $target during $step"
        slow "$step"; write_config tar.gz "$AGGRESSIVE"; snapshot
        rm -rf "$TMP/tmpdir"; mkdir "$TMP/tmpdir"
        result=$(TMPDIR="$TMP/tmpdir" PATH="$fake:$PATH" OUT="$TMP/run.out" python3 "$TMP/interrupt.py" "$sig" "$target" "$TMP/flag" bash "$ROOT/hedgii.sh" curl)
        read -r rc left <<<"$result"
        check "$label: non-zero exit code (got $rc)" bash -c '[[ "$1" =~ ^-?[0-9]+$ && "$1" != 0 ]]' _ "$rc"
        check "$label: no process left (got $left)" test "$left" -eq 0
        if [[ "$sig" != KILL ]]; then
            check "$label: nothing kept, nothing sent, old backups untouched" unchanged
            check "$label: staging removed" no_staging
            check "$label: no temporary file left (they may hold passwords)" test -z "$(ls -A "$TMP/tmpdir")"
        else
            check "$label: no archive under its final name" bash -c '! ls "$1" | grep -v "_2020010" | grep -q "\.age$"' _ "$BACKUPS"
            check "$label: old backups untouched" bash -c 'cd "$1" && grep "_2020010" snapshot | sha256sum -c --quiet' _ "$TMP"
            rm -rf "$TMP"/staging* "$BACKUPS"/*.partial* "$BACKUPS"/hedgii_run.*
        fi
        [[ ! -s "$KEYS/spy" ]] || refute "$label: no control key on disk" grep -rqFf "$KEYS/spy" "$TMP" /dev/shm --exclude-dir=keys
        rm -f "$KEYS/spy"
    done; done; done
    # During the upload: the archive is complete, it stays here as "never uploaded" and survives the next run
    local archive
    slow upload; write_config tar.gz '.retention = {local_keep_last: 0, local_keep_days: 0}'
    result=$(PATH="$fake:$PATH" OUT="$TMP/run.out" python3 "$TMP/interrupt.py" TERM main "$TMP/flag" bash "$ROOT/hedgii.sh" curl)
    check "TERM during the upload: exits 143 (got $result)" test "$result" = "143 0"
    archive=$(newest); sleep 1
    run_rc hedgii curl; check "TERM during the upload: next run exits 0 (got $rc)" test "$rc" -eq 0
    check "TERM during the upload: the good local copy survives the next run" bash -c '[[ ! -e "$1.uploaded" ]] && age -d -i "$2" "$1" | tar -tzf - >/dev/null' _ "$archive" "$KEYS/main.key"
    # A custom command that ignores SIGTERM can't keep the run, or its lock, alive
    rm -f "$fake/"* "$TMP/flag"; mkdir -p "$fake"
    write_config tar.gz '.custom_commands[0].command = "trap \"\" TERM; touch \($tmp)/flag; while :; do sleep 1; done"'
    rm -rf "$TMP/tmpdir"; mkdir "$TMP/tmpdir"
    result=$(TMPDIR="$TMP/tmpdir" OUT="$TMP/run.out" python3 "$TMP/interrupt.py" TERM main "$TMP/flag" bash "$ROOT/hedgii.sh" curl)
    check "command ignoring TERM: its temporary script is removed" test -z "$(ls -A "$TMP/tmpdir")"
    check "command ignoring TERM: exits 143, nothing left (got $result)" test "$result" = "143 0"
    check "command ignoring TERM: lock released" flock -n "$HEDGII_LOCK_FILE" true
    check "command ignoring TERM: staging removed" no_staging
    # Slow cleanup (hundreds of thousands of files): never cut short, it would leave clear data behind
    slow encrypt; write_config tar.gz
    printf '#!/bin/sh\ncase "$*" in "-rf "*staging.*) sleep 13 ;; esac\nexec "%s" "$@"\n' "$(command -v rm)" > "$fake/rm"; chmod +x "$fake/rm"
    result=$(PATH="$fake:$PATH" OUT="$TMP/run.out" python3 "$TMP/interrupt.py" TERM main "$TMP/flag" bash "$ROOT/hedgii.sh" curl)
    check "TERM with a slow cleanup: exits 143 (got $result)" test "$result" = "143 0"
    check "TERM with a slow cleanup: staging removed" no_staging
    # Killed for good: the next run removes the staging of the dead one, and only this one
    mkdir "$TMP/staging.backup"; echo mine > "$TMP/staging.backup/file"
    slow encrypt; PATH="$fake:$PATH" OUT="$TMP/run.out" python3 "$TMP/interrupt.py" KILL group "$TMP/flag" bash "$ROOT/hedgii.sh" curl >/dev/null
    refute "killed run: leaves its staging" no_staging
    sleep 1; run_rc hedgii curl; check "after a killed run: next run exits 0 (got $rc)" test "$rc" -eq 0
    check "after a killed run: the staging left behind is removed, nothing else" test "$(cd "$TMP" && echo staging*)" = "staging.backup" -a -s "$TMP/staging.backup/file"
    rm -rf "$TMP/staging.backup"
    # Right when the staging directory is created
    printf '#!/bin/bash\nout=$("%s" "$@") || exit $?; echo "$out"\n[[ "$*" == *staging.X* ]] && { touch "%s"; sleep 1; }\nexit 0\n' "$(command -v mktemp)" "$TMP/flag" > "$fake/mktemp"; chmod +x "$fake/mktemp"; rm -f "$TMP/flag"
    write_config tar.gz
    result=$(PATH="$fake:$PATH" OUT="$TMP/run.out" python3 "$TMP/interrupt.py" TERM group "$TMP/flag" bash "$ROOT/hedgii.sh" curl)
    check "TERM while staging is created: exits 143 (got $result)" test "$result" = "143 0"
    check "TERM while staging is created: staging removed" no_staging
    sleep 1
    # What a killed run leaves behind is not a backup, and the next run removes it
    slow encrypt
    write_config tar.gz
    PATH="$fake:$PATH" OUT="$TMP/run.out" python3 "$TMP/interrupt.py" KILL group "$TMP/flag" bash "$ROOT/hedgii.sh" curl >/dev/null
    check "killed run: leaves a .partial file" bash -c 'ls "$1" | grep -q "\.partial"' _ "$BACKUPS"
    : > "$TMP/run.out"; run_rc hedgii peek
    refute "killed run: peek does not count it as an archive" logged 'never uploaded.*partial'
    run_rc hedgii curl
    check "next run exits 0 (got $rc)" test "$rc" -eq 0
    refute "next run removes the .partial file" bash -c 'ls "$1" | grep -q "\.partial"' _ "$BACKUPS"
    # Between the final name and the checksum: both or none
    rm -f "$fake/"* "$TMP/flag"; write_config tar.gz '.retention = {local_keep_last: 99}'
    printf '#!/bin/sh\n"%s" "$@"; rc=$?\ncase "$*" in "-n "*.partial.*) touch "%s"; sleep 2 ;; esac\nexit $rc\n' "$(command -v mv)" "$TMP/flag" > "$fake/mv"; chmod +x "$fake/mv"; sleep 1
    result=$(PATH="$fake:$PATH" OUT="$TMP/run.out" python3 "$TMP/interrupt.py" TERM main "$TMP/flag" bash "$ROOT/hedgii.sh" curl)
    check "TERM right after the final name: exits 143 (got $result)" test "$result" = "143 0"
    run_rc hedgii verify --local; check "TERM right after the final name: the archive has its checksum (got $rc)" test "$rc" -eq 0
    # The exit code is the usual one of a signal
    sleep 1
    slow encrypt
    write_config tar.gz; : > "$TMP/run.out"
    result=$(PATH="$fake:$PATH" OUT="$TMP/run.out" python3 "$TMP/interrupt.py" TERM main "$TMP/flag" bash "$ROOT/hedgii.sh" curl)
    check "SIGTERM exits 143 (got $result)" test "$result" = "143 0"
    check "SIGTERM is logged" logged 'ERROR.*[Ii]nterrupted'
}

# --- Two configurations on one machine, each with its lock: they may run at the same time, and share
# --- backup_dir and staging_dir (default values) ---
section_parallel() {
    local fake="$TMP/fake" a="$TMP/a.json" b="$TMP/b.json" step pid; mkdir -p "$fake" "$TMP/src-b"; echo b > "$TMP/src-b/b.txt"
    config() { HEDGII_CONFIG_FILE="$1" HEDGII_LOCK_FILE="$1.lock" HEDGII_LOG_FILE="$1.log" bash "$ROOT/hedgii.sh" "${@:2}" >>"$TMP/run.out" 2>&1; }
    wait_flag() { local n; for n in $(seq 200); do [[ -e "$TMP/flag" ]] && return 0; sleep 0.05; done; return 1; }
    old_backups
    for step in collecting encrypting; do
        rm -f "$fake/"* "$TMP/flag"
        write_config tar.gz '.retention = {local_keep_last: 99} | .custom_commands += [{command: "sleep 0", description: "Wait", output_file: "wait.txt", timeout: 60}]'
        [[ $step == encrypting ]] || sed -i "s#sleep 0#touch $TMP/flag; sleep 5#" "$HEDGII_CONFIG_FILE"
        cp "$HEDGII_CONFIG_FILE" "$a"
        write_config tar.gz ".retention = {local_keep_last: 99} | .backup_sources[0].source = \"$TMP/src-b\""; cp "$HEDGII_CONFIG_FILE" "$b"
        [[ $step == collecting ]] || printf '#!/bin/sh\nfor a; do [ "$a" = -o ] && { "%s" "$@"; rc=$?; touch "%s"; sleep 5; exit $rc; }; done\nexec "%s" "$@"\n' "$REAL_AGE" "$TMP/flag" "$REAL_AGE" > "$fake/age"
        [[ $step == collecting ]] || chmod +x "$fake/age"
        PATH="$fake:$PATH" config "$a" curl & pid=$!
        wait_flag || ko "parallel, $step: first run did not start"
        sleep 1
        rc=0; config "$b" curl || rc=$?; check "parallel, first one $step: the second run exits 0 (got $rc)" test "$rc" -eq 0
        rc=0; wait "$pid" || rc=$?; check "parallel, first one $step: the first run exits 0 (got $rc)" test "$rc" -eq 0
        rc=0; find "$BACKUPS" -name '*.age' -newer "$b" | while read -r f; do age -d -i "$KEYS/main.key" "$f" | tar -tzf - ; done > "$TMP/both" || rc=$?
        check "parallel, first one $step: dump and source of the first, source of the second" test "$(grep -c 'databases/dump.sql$' "$TMP/both")" -eq 2 -a "$(grep -c 'data/dir/file.txt$' "$TMP/both")" -eq 1 -a "$(grep -c 'data/b.txt$' "$TMP/both")" -eq 1
        check "parallel, first one $step: both checksums recorded" bash -c 'cd "$1" && for f in $(find . -name "*.age" -newer "$2" -printf "%f\n"); do cat hedgii_checksums.*.sha256 | grep -qF "$f" || exit 1; done' _ "$BACKUPS" "$b"
        check "parallel, first one $step: no staging left" no_staging
        check "parallel, first one $step: no work file left" test -z "$(find "$BACKUPS" -name '*.partial*' -o -name 'hedgii_run.*')"
        sleep 1
    done
    # Both start within the same second, as with two cron lines at 2:00: neither fails, neither overwrites
    printf '#!/bin/sh\n[ "$1" = +%%Y%%m%%d_%%H%%M%%S ] && { echo 20260401_020000; exit; }\nexec "%s" "$@"\n' "$(command -v date)" > "$fake/date"; chmod +x "$fake/date"; rm -f "$TMP/flag"
    PATH="$fake:$PATH" config "$a" curl & pid=$!
    wait_flag || ko "same second: first run did not start"
    mkdir "$TMP/fake2"; cp "$fake/date" "$TMP/fake2/"
    rc=0; PATH="$TMP/fake2:$PATH" config "$b" curl || rc=$?; check "same second: the first to finish exits 0 (got $rc)" test "$rc" -eq 0
    rc=0; wait "$pid" || rc=$?; check "same second: the other one exits 0 (got $rc)" test "$rc" -eq 0
    check "same second: two archives, one of each, here and on the remote" bash -c '
        for d in "$2" "$3"; do
            set -- "$1" "$2" "$3" "$d"; n=0
            for f in "$4"/hedgii_backup_20260401_020000_*.age; do age -d -i "$1" "$f" | tar -tzf - | grep -E "data/(b.txt|dir/file.txt)$"; done | sort -u | wc -l | grep -qx 2 || exit 1
        done' _ "$KEYS/main.key" "$BACKUPS" "$REMOTE"
    check "same second: both checksums hold" bash -c 'cd "$1" && cat hedgii_checksums.*.sha256 | grep _20260401_ | sha256sum -c --quiet && [[ $(cat hedgii_checksums.*.sha256 | grep -c _20260401_) -eq 2 ]]' _ "$BACKUPS"
    # Same thing in gpg mode
    jq --arg p "$TMP/passphrase" 'del(.settings.encryption) | .settings.encrypt_passphrase_file = $p' "$b" > "$TMP/g.json"; cp "$TMP/g.json" "$TMP/h.json"
    PATH="$TMP/fake2:$PATH" config "$TMP/g.json" curl & pid=$!
    rc=0; PATH="$TMP/fake2:$PATH" config "$TMP/h.json" curl || rc=$?; wait "$pid" || rc=$?
    check "same second, gpg: both exit 0 (got $rc)" test "$rc" -eq 0
    check "same second, gpg: two archives that decrypt" bash -c 'n=0; for f in "$2"/hedgii_backup_20260401_020000_*.gpg; do gpg --batch -q --passphrase-file "$1" -d "$f" | tar -tzf - >/dev/null && n=$((n + 1)); done; [[ $n -eq 2 ]]' _ "$TMP/passphrase" "$BACKUPS"

    # Each has its own remote: verify looks for its own last archive
    mkdir -p "$TMP/remote-b"
    write_config tar.gz '.retention = {local_keep_last: 99}'; cp "$HEDGII_CONFIG_FILE" "$a"
    write_config tar.gz ".retention = {local_keep_last: 99} | .settings.rclone_remote = \"test:$TMP/remote-b/\""; cp "$HEDGII_CONFIG_FILE" "$b"
    config "$a" curl; sleep 1; config "$b" curl
    rc=0; config "$a" verify --remote || rc=$?; check "separate remotes: verify of the first exits 0 (got $rc)" test "$rc" -eq 0
    rc=0; config "$b" verify --remote || rc=$?; check "separate remotes: verify of the second exits 0 (got $rc)" test "$rc" -eq 0
    # Moved configuration file: the checksums are still found
    mv "$a" "$TMP/moved.json"; : > "$TMP/run.out"
    rc=0; config "$TMP/moved.json" verify --local || rc=$?; check "configuration file renamed: verify exits 0 (got $rc)" test "$rc" -eq 0
    # No usable lock (some network filesystems): backups are made all the same
    printf '#!/bin/sh\ncase "$*" in "-n 9") exit 0 ;; esac\necho "flock: Bad file descriptor" >&2; exit 71\n' > "$fake/flock"; chmod +x "$fake/flock"; rm -f "$fake/age" "$fake/date"; sleep 1
    rc=0; PATH="$fake:$PATH" config "$b" curl || rc=$?; check "flock not supported in backup_dir: curl exits 0 (got $rc)" test "$rc" -eq 0
    rm -f "$fake/flock" "$BACKUPS"/hedgii_run.*

    # Two machines with the same configuration path and a common backup_dir (network share)
    machine() { local n="$1"; shift; mkdir -p "$TMP/m-$n"; printf '#!/bin/sh\necho %s\n' "$n" > "$TMP/m-$n/hostname"; chmod +x "$TMP/m-$n/hostname"
        PATH="$TMP/m-$n:$PATH" HEDGII_LOCK_FILE="$TMP/m-$n/lock" HEDGII_LOG_FILE="$TMP/m-$n/log" bash "$ROOT/hedgii.sh" "$@" >>"$TMP/run.out" 2>&1; }
    old_backups
    write_config tar.gz "$AGGRESSIVE | .backup_sources[0].source = \"$TMP/nfs-missing\""
    rc=0; machine web-1 curl || rc=$?; check "shared backup_dir, two machines: the incomplete one exits 8 (got $rc)" test "$rc" -eq 8
    write_config tar.gz "$AGGRESSIVE"; sleep 1
    rc=0; machine web-2 curl || rc=$?; check "shared backup_dir, two machines: the other exits 0 (got $rc)" test "$rc" -eq 0
    check "shared backup_dir, two machines: nothing deleted" bash -c 'ls "$1" | grep -c "_2020010.*[ge]$" | grep -qx 3' _ "$BACKUPS"
    for f in web-1 web-2; do rc=0; machine $f verify --remote || rc=$?; check "shared backup_dir, two machines: verify of $f exits 0 (got $rc)" test "$rc" -eq 0; done
    rm -f "$BACKUPS"/hedgii_retention_suspended.* "$BACKUPS"/hedgii_backup_2020010* "$REMOTE"/hedgii_backup_2020010*

    # One is incomplete: the retention of the other must not delete the archives they share
    write_config tar.gz "$AGGRESSIVE | .backup_sources[0].source = \"$TMP/unmounted\""; cp "$HEDGII_CONFIG_FILE" "$a"
    write_config tar.gz "$AGGRESSIVE"; cp "$HEDGII_CONFIG_FILE" "$b"
    rc=0; config "$a" curl || rc=$?; check "shared backup_dir: the incomplete one exits 8 (got $rc)" test "$rc" -eq 8
    (cd "$TMP" && find backups remote -name 'hedgii_backup_*' | sort) > "$TMP/before"; sleep 1; : > "$TMP/run.out"
    rc=0; config "$b" curl || rc=$?; check "shared backup_dir: the complete one exits 0 (got $rc)" test "$rc" -eq 0
    check "shared backup_dir: nothing deleted" bash -c 'cd "$1" && while read -r f; do [[ -e "$f" ]] || exit 1; done < before' _ "$TMP"
    check "shared backup_dir: said" logged "WARN.*suspended.*$TMP/unmounted"
    rc=0; config "$b" prune || rc=$?; check "shared backup_dir: prune by hand exits 8 (got $rc)" test "$rc" -eq 8
    mkdir "$TMP/unmounted"; echo x > "$TMP/unmounted/x"; sleep 1
    rc=0; config "$a" curl || rc=$?; check "shared backup_dir: complete again, exits 0 (got $rc)" test "$rc" -eq 0
    check "shared backup_dir: retention applies again" bash -c 'cd "$1" && ! ls backups remote | grep -q _2020010' _ "$TMP"
}

# --- verify: checksum on the server, full check with the private key ---
section_verify() {
    head -c 200000 /dev/urandom > "$SRC/dir/random.bin"
    local fmt archive name fake="$TMP/fake"
    for fmt in tar.gz zip; do
        write_config "$fmt"; hedgii curl || ko "backup for verify ($fmt)"
        archive=$(newest "$fmt.age"); name=$(basename "$archive")
        check "$fmt: checksums file usable with sha256sum -c" bash -c 'cd "$1" && sha256sum -c --quiet --ignore-missing hedgii_checksums.*.sha256' _ "$BACKUPS"
        : > "$TMP/run.out"
        check "$fmt: verify --local" hedgii verify --local --archive "$name"
        check "$fmt: verify says it did not decrypt" logged 'Not decrypted'
        check "$fmt: verify --remote" hedgii verify --remote --archive "$name"
        : > "$TMP/run.out"
        check "$fmt: verify --local --identity" hedgii verify --local --identity "$KEYS/main.key" --archive "$name"
        check "$fmt: private key used on the backup server itself: WARN" logged 'WARN.*should not be here'
        check "$fmt: verify --remote --identity=spare" hedgii verify --remote --identity="$KEYS/spare.key" --archive "$name"
        run_rc hedgii verify --local --identity "$KEYS/other.key" --archive "$name"
        check "$fmt: wrong private key exits 6 (got $rc)" test "$rc" -eq 6
        local where file
        for where in local remote; do
            [[ "$where" == local ]] && file="$archive" || file="$REMOTE/$name"
            cp "$file" "$TMP/saved"
            damaged() { # <label>
                run_rc hedgii verify "--$where" --archive "$name"
                check "$fmt $where, $1: verify exits 6 (got $rc)" test "$rc" -eq 6
                run_rc hedgii verify "--$where" --identity "$KEYS/main.key" --archive "$name"
                check "$fmt $where, $1: verify --identity exits 6 (got $rc)" test "$rc" -eq 6
                cp "$TMP/saved" "$file"
            }
            truncate -s -1 "$file"; damaged "last byte missing"
            truncate -s 100 "$file"; damaged "truncated in the header"
            truncate -s 0 "$file"; damaged "emptied"
            python3 -I -c 'import sys; f = open(sys.argv[1], "r+b"); f.seek(-5000, 2); c = f.read(1); f.seek(-1, 1); f.write(bytes([c[0] ^ 1]))' "$file"; damaged "one bit flipped"
            printf 'x' >> "$file"; damaged "one byte added"
            # Another valid archive under this name (swapped files)
            age -r "$(cat "$KEYS/main.pub")" -o "$TMP/other.age" "$TMP/passphrase"; cp "$TMP/other.age" "$file"; damaged "replaced"
        done
        check "$fmt: verify passes again on the restored file" hedgii verify --remote --archive "$name"
    done
    # Straight from a password manager, never written to disk
    check "$fmt: verify with the key from a pipe" bash -c 'bash "$1/hedgii.sh" verify --local --identity <(cat "$2") --archive "$3" >/dev/null 2>&1' _ "$ROOT" "$KEYS/main.key" "$(basename "$(newest zip.age)")"
    check "$fmt: decrypt.sh with the key from a pipe" bash -c 'bash "$1/scripts/decrypt.sh" --identity <(cat "$2") "$3" "$4" >/dev/null 2>&1' _ "$ROOT" "$KEYS/main.key" "$(newest zip.age)" "$TMP/from-pipe"
    check "$fmt: restored with the key from a pipe" test -s "$TMP/from-pipe/data/dir/file.txt"
    # A trusted machine: another config, its own empty backup_dir, no public key, only the remote in common
    write_config tar.gz '.settings.backup_dir = ($tmp + "/pc-backups") | .settings.age_recipients_file = "/nonexistent" | del(.backup_sources, .custom_commands)'
    : > "$TMP/run.out"
    check "full verify from another machine" hedgii verify --identity "$KEYS/main.key"
    refute "full verify from another machine: no WARN" logged WARN
    write_config zip
    check "newest archive found on the remote" hedgii verify --remote
    check "newest archive found locally" hedgii verify --local
    check "verify leaves no temp dir" no_staging
    # Remote folder shared with another server: check the latest archive of this one
    local foreign mine; mine=$(tail -n1 "$LEDGER" | cut -d' ' -f3)
    foreign="hedgii_backup_29991231_000000_other.${mine#*.}"
    cp "$REMOTE/$mine" "$REMOTE/$foreign"; : > "$TMP/run.out"
    check "shared remote: verify checks the latest archive of this machine" hedgii verify --remote
    check "shared remote: and names it" logged "SUMMARY verify=success source=remote archive=$mine"
    : > "$TMP/run.out"
    check "shared remote: with the private key, the newest of all" hedgii verify --remote --identity "$KEYS/main.key"
    check "shared remote: and names it (full check)" logged "SUMMARY verify=success source=remote archive=$foreign"
    # Two servers starting within the same second: neither overwrites the other's archive
    local enc host servers="$TMP/servers"; mkdir -p "$servers/fake"
    printf '#!/bin/sh\n[ "$1" = +%%Y%%m%%d_%%H%%M%%S ] && { echo 20260301_020000; exit; }\nexec "%s" "$@"\n' "$(command -v date)" > "$servers/fake/date"
    for enc in age gpg; do for host in web-1 'db_2.example.org' ''; do
        printf '#!/bin/sh\necho "%s"\n' "$host" > "$servers/fake/hostname"; chmod +x "$servers/fake/"*
        write_config tar.gz ".settings.backup_dir = (\$tmp + \"/servers/$host-backups\") $([[ $enc == age ]] || echo "| $GPG_SETTINGS")"
        run_rc env PATH="$servers/fake:$PATH" bash "$ROOT/hedgii.sh" curl; check "same second, $enc, server '$host': curl exits 0 (got $rc)" test "$rc" -eq 0
        run_rc env PATH="$servers/fake:$PATH" bash "$ROOT/hedgii.sh" verify --remote; check "same second, $enc, server '$host': verify exits 0 (got $rc)" test "$rc" -eq 0
    done
    check "same second, $enc: one archive per server" test "$(cd "$REMOTE" && echo hedgii_backup_20260301_020000*".$enc")" = "hedgii_backup_20260301_020000_db-2-example-org.tar.gz.$enc hedgii_backup_20260301_020000_unknown.tar.gz.$enc hedgii_backup_20260301_020000_web-1.tar.gz.$enc"
    done
    rm "$REMOTE"/hedgii_backup_20260301_*; write_config zip
    # Its latest archive disappeared from the remote: older ones being fine is not enough
    mv "$REMOTE/$mine" "$TMP/moved"
    run_rc hedgii verify --remote
    check "latest archive missing on the remote: exits 6 (got $rc)" test "$rc" -eq 6
    mv "$TMP/moved" "$REMOTE/$mine"; rm "$REMOTE/$foreign"
    # Checksum check: no download on disk, so no space needed
    write_config zip '.settings.min_free_space_ratio = 1e18'
    check "verify --remote needs no free space without a key" hedgii verify --remote
    run_rc hedgii verify --remote --identity "$KEYS/main.key"
    check "verify --remote --identity checks the free space: exits 7 (got $rc)" test "$rc" -eq 7
    # Without a recorded checksum, nothing can be claimed
    write_config zip
    mv "$LEDGER" "$TMP/ledger"
    : > "$TMP/run.out"
    run_rc hedgii verify --remote
    check "no recorded checksum: exits 6 (got $rc)" test "$rc" -eq 6
    check "no recorded checksum: points to --identity" logged 'identity'
    check "no recorded checksum: --identity still works" hedgii verify --remote --identity "$KEYS/main.key"
    mv "$TMP/ledger" "$LEDGER"
    # The checksum outlives the local archive
    name=$(basename "$(newest)"); rm -f "$(newest)"
    check "verify --remote after the local archive is gone" hedgii verify --remote --archive "$name"
    run_rc hedgii verify --remote --archive hedgii_backup_19990101_000000.zip.age
    check "unknown archive exits 6 (got $rc)" test "$rc" -eq 6
    run_rc hedgii verify --remote --identity /nonexistent.key
    check "missing identity file exits 1 (got $rc)" test "$rc" -eq 1
    run_rc hedgii verify --remote --identity
    check "--identity without a value exits 1 (got $rc)" test "$rc" -eq 1
    run_rc hedgii verify --remote --identity "$KEYS/main.pub"
    check "a public key as identity fails (got $rc)" test "$rc" -ne 0
    # The remote fails in the middle of the stream: not a "checksum mismatch", not a success
    mkdir -p "$fake"
    printf '#!/bin/sh\nfor a; do [ "$a" = cat ] && { "%s" "$@"; exit 1; }; done\nexec "%s" "$@"\n' "$(command -v rclone)" "$(command -v rclone)" > "$fake/rclone"; chmod +x "$fake/rclone"
    run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" verify --remote
    check "remote read error exits 6 (got $rc)" test "$rc" -eq 6
    # Passphrase-protected private key: asked once, on the terminal
    cat > "$TMP/answer.py" <<'PY'
import os, pty, sys, time
pw, cmd = sys.argv[1], sys.argv[2:]
pid, fd = pty.fork()
if pid == 0: os.execvp(cmd[0], cmd)
buf, asked = b"", 0
while True:
    try: d = os.read(fd, 4096)
    except OSError: break
    if not d: break
    buf += d
    n = buf.lower().count(b"passphrase")
    if buf.rstrip().endswith((b":", b"):")) and n > asked:
        asked = n; time.sleep(0.2); os.write(fd, pw.encode() + b"\n")
rc = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
sys.stdout.write(buf.decode(errors="replace")); print("PROMPTS", buf.lower().count(b"enter passphrase")); sys.exit(rc)
PY
    write_config tar.gz; hedgii curl || ko "backup for the protected key"
    run_rc python3 "$TMP/answer.py" "correct horse" age -p -o "$KEYS/protected.key" "$KEYS/main.key"
    check "protected key created" test -s "$KEYS/protected.key"
    rc=0; python3 "$TMP/answer.py" "correct horse" bash "$ROOT/hedgii.sh" verify --local --identity "$KEYS/protected.key" > "$TMP/pty.out" 2>&1 || rc=$?
    check "verify with a protected private key (got $rc)" test "$rc" -eq 0
    check "the passphrase is asked once" grep -q '^PROMPTS 1' "$TMP/pty.out"
    run_rc python3 "$TMP/answer.py" "wrong" bash "$ROOT/hedgii.sh" verify --local --identity "$KEYS/protected.key"
    check "protected key, wrong passphrase: non-zero (got $rc)" test "$rc" -ne 0
    refute "the private key is not logged by verify" grep -rqF "$(grep -v '^#' "$KEYS/main.key")" "$HEDGII_LOG_FILE" "$TMP/run.out" "$TMP/pty.out"
}

# Defines fixtures (8 archives, half .gpg, half .age, one per day) and days (which ones are left)
retention_fixtures() {
    local i f
    # Alternating formats, one per day; day 4 was never uploaded
    fixtures() {
        rm -rf "$BACKUPS" "$REMOTE"; mkdir -p "$BACKUPS" "$REMOTE"
        local ext=(tar.gz.gpg tar.gz.age zip.gpg zip.age)
        for i in 1 2 3 4 5 6 7 8; do
            f="hedgii_backup_2026010${i}_020000.${ext[$((i % 4))]}"
            echo "$i" > "$BACKUPS/$f"; touch -d "$((20 - i)) days ago" "$BACKUPS/$f"
            [[ $i -eq 4 ]] || touch "$BACKUPS/$f.uploaded"
            cp -p "$BACKUPS/$f" "$REMOTE/$f"; [[ $i -ne 4 ]] || rm "$REMOTE/$f"
        done
        echo "not an archive" > "$BACKUPS/hedgii_backup_20260101_020000.tar.gz.age.partial"
        echo "abc  hedgii_backup_20260101_020000.tar.gz.age" > "$LEDGER"
        echo "mine" > "$BACKUPS/notes.age"; echo "mine" > "$REMOTE/notes.age"
        touch -d '30 days ago' "$LEDGER" "$BACKUPS/notes.age" "$REMOTE/notes.age"
    }
    days() { find "$1" -maxdepth 1 -name 'hedgii_backup_*' ! -name '*.uploaded' ! -name '*.partial' -printf '%f\n' | sed 's/hedgii_backup_2026010\(.\)_.*/\1/' | sort | tr -d '\n'; }
}

# --- Retention with .gpg and .age side by side ---
section_retention() {
    retention_fixtures
    local enc
    for enc in age gpg; do
        local extra=.; [[ $enc == age ]] || extra="$GPG_SETTINGS"
        fixtures; write_config tar.gz "$extra | .retention = {local_keep_last: 3, local_keep_days: 0, remote_keep_days: 0}"
        run_rc hedgii prune --dry-run
        check "$enc config: dry-run deletes nothing (kept $(days "$BACKUPS"))" test "$(days "$BACKUPS")" = 12345678
        run_rc hedgii prune
        check "$enc config: keeps the 3 newest of both formats + the unsent one (kept $(days "$BACKUPS"))" test "$(days "$BACKUPS")" = 4678
        check "$enc config: markers follow their archives" test "$(find "$BACKUPS" -name '*.uploaded' | wc -l)" -eq 3
        check "$enc config: remote untouched when remote_keep_days is 0" test "$(days "$REMOTE")" = 1235678
        check "$enc config: checksums and foreign files kept" test -f "$LEDGER" -a -f "$BACKUPS/notes.age"
        fixtures; write_config tar.gz "$extra | .retention = {local_keep_last: 1, local_keep_days: 15, remote_keep_days: 15}"
        run_rc hedgii prune
        check "$enc config: local_keep_days protects recent archives of both formats (kept $(days "$BACKUPS"))" test "$(days "$BACKUPS")" = 4678
        check "$enc config: remote retention handles both formats (kept $(days "$REMOTE"))" test "$(days "$REMOTE")" = 678
        check "$enc config: remote retention leaves foreign files" test -f "$REMOTE/notes.age"
    done
    # During the transition, the coming deletion of .gpg archives is announced
    fixtures; write_config tar.gz; : > "$TMP/run.out"
    run_rc hedgii validate-config
    check "validate-config warns about the .gpg archives that retention will delete" logged 'WARN.*\.gpg'
    # A full run applies the same policy
    fixtures; write_config tar.gz '.retention = {local_keep_last: 3, local_keep_days: 0}'
    run_rc hedgii curl
    check "full run exits 0 (got $rc)" test "$rc" -eq 0
    check "full run: the new archive counts among the 3 newest (kept $(archives | wc -l))" test "$(archives | wc -l)" -eq 4
}

# --- A backup that lacks something is sent, says so, and deletes nothing: the older archives may be the
# --- only complete ones (disk not mounted, dump that fails...) ---
section_incomplete_age() { check_incomplete age; }
section_incomplete_gpg() { check_incomplete gpg; }
check_incomplete() { # <age|gpg>
    retention_fixtures
    local enc="$1" extra fake="$TMP/fake" disk="$TMP/disk"; mkdir -p "$fake"
    local source=".backup_sources += [{source: \"$disk\", destination: \"disk\", description: \"Disk\"}]"
    prepare() { # <jq filter>
        extra=.; [[ $enc == age ]] || extra="$GPG_SETTINGS"
        fixtures; : > "$TMP/run.out"; : > "$HEDGII_LOG_FILE"; rm -f "$fake/"*; rm -rf "$disk"
        write_config "${fmt:-tar.gz}" "$extra | $AGGRESSIVE | $1"
    }
    incomplete() { # <label> <expected in the ERROR line>
        run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
        check "$enc, $1: exits 8 (got $rc)" test "$rc" -eq 8
        check "$enc, $1: the backup is still made and sent" test "$(find "$REMOTE" -newer "$HEDGII_CONFIG_FILE" -name 'hedgii_backup_*' | wc -l)" -eq 1
        check "$enc, $1: no older archive deleted (kept $(days "$BACKUPS" | tail -c 9) and $(days "$REMOTE" | tail -c 8))" bash -c '[[ "$1" == *12345678* && "$2" == *1235678* ]]' _ "$(days "$BACKUPS")" "$(days "$REMOTE")"
        check "$enc, $1: ERROR says what is missing" grep -qE "\[ERROR\].*$2" "$HEDGII_LOG_FILE"
        refute "$enc, $1: not announced as complete" logged 'status=success|Your data is safe'
    }
    complete() { # <label>
        run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
        check "$enc, $1: exits 0 (got $rc)" test "$rc" -eq 0
        check "$enc, $1: retention applies (kept $(days "$REMOTE") remotely)" bash -c '[[ "$1" != *1235678* ]]' _ "$(days "$REMOTE")"
    }
    local fmt=tar.gz mode
    prepare "$source"; incomplete "missing source" "$disk"
    mkdir "$disk"; echo x > "$disk/x"; sleep 1; complete "source back"

    for mode in copy direct; do
        prepare "$source | .settings.staging_mode = \"$mode\""
        mkdir -p "$disk/lost+found"; incomplete "$mode, empty mount point" "$disk"
        prepare "$source | .settings.staging_mode = \"$mode\" | .backup_sources[1].allow_empty = true"
        mkdir -p "$disk"; complete "$mode, empty source with allow_empty"
    done

    prepare "$source"; mkdir "$disk"; echo x > "$disk/x"
    printf '#!/bin/sh\n"%s" "$@"; rc=$?\ncase " $* " in *" --dry-run "*|*"/src/"*) exit $rc ;; esac\nexit 23\n' "$(command -v rsync)" > "$fake/rsync"; chmod +x "$fake/rsync"
    incomplete "copy, partial rsync" "$disk"

    prepare '.settings.staging_mode = "direct"'
    printf '#!/bin/sh\necho "tar: ./data/dir/file.txt: Warning: Cannot open: Permission denied" >&2\nexec "%s" "$@"\n' "$(command -v tar)" > "$fake/tar"; chmod +x "$fake/tar"
    incomplete "direct tar.gz, unreadable file" "unreadable"
    fmt=zip; prepare '.settings.staging_mode = "direct"'
    printf '#!/bin/sh\n"%s" "$@"; rc=$?\nprintf "\\tzip warning: could not open for reading: ./data/dir/file.txt\\n" >&2\n[ $rc -eq 0 ] && exit 18\nexit $rc\n' "$(command -v zip)" > "$fake/zip"; chmod +x "$fake/zip"
    incomplete "direct zip, unreadable file" "unreadable"
    zip_says() { printf '#!/bin/sh\n"%s" "$@"; rc=$?\nprintf "%s" >&2\n[ $rc -eq 0 ] && exit 18\nexit $rc\n' "$(command -v zip)" "$1" > "$fake/zip"; chmod +x "$fake/zip"; }
    # What zip really writes: the reason, then the name on the next line
    prepare '.settings.staging_mode = "direct"'
    zip_says 'zip warning: No such file or directory\\n\\tzip warning: could not open for reading: data/sess_1\\n'
    complete "direct zip, file vanished while zip was running"
    prepare '.settings.staging_mode = "direct"'
    zip_says 'zip warning: No such file or directory\\n\\tzip warning: could not open for reading: data/sess_1\\nzip warning: Permission denied\\n\\tzip warning: could not open for reading: data/caf\\351.txt\\n'
    incomplete "direct zip, one file vanished and one unreadable" "1 unreadable file"
    check "$enc, direct zip: the log names the unreadable file, whatever its encoding" bash -c 'LC_ALL=C grep -aq "could not open for reading: data/caf" "$1"' _ "$HEDGII_LOG_FILE"
    fmt=tar.gz
    # An unreadable directory: rsync lists the rest (exit code 23), which must be in the archive
    prepare '.settings.staging_mode = "direct"'
    printf '#!/bin/sh\n"%s" "$@" || exit $?\ncase " $* " in *" --dry-run "*) echo "rsync: opendir \"/x\" failed: Permission denied (13)" >&2; exit 23 ;; esac\n' "$(command -v rsync)" > "$fake/rsync"; chmod +x "$fake/rsync"
    incomplete "direct, unreadable directory" "$SRC"
    check "$enc, direct, unreadable directory: the rest of the source is in the archive" bash -c 'if [[ "$1" == *.age ]]; then age -d -i "$2" "$1"; else gpg --batch -q --passphrase-file "$3" -d "$1"; fi | tar -tzf - | grep -q data/dir/file.txt' _ "$(newest "$enc")" "$KEYS/main.key" "$TMP/passphrase"
    # Nothing to back up is not a success
    prepare '.backup_sources_ = .backup_sources | del(.backup_sources, .custom_commands)'; incomplete "misspelled backup_sources" "nothing was collected"
    : > "$TMP/run.out"; run_rc hedgii validate-config; check "$enc, misspelled backup_sources: validate-config warns" logged 'WARN.*[Nn]othing to back up'
    for mode in copy direct; do
        prepare ".settings.staging_mode = \"$mode\" | .exclusions = [\"*\"]"; incomplete "$mode, everything excluded" "$SRC"
    done

    # The disk goes away between the listing and the archive: not the usual vanished log file
    prepare "$source | .settings.staging_mode = \"direct\""; mkdir "$disk"; echo x > "$disk/x"
    printf '#!/bin/sh\n[ -d "%s" ] && mv "%s" "%s.off"\nexec "%s" "$@"\n' "$disk" "$disk" "$disk" "$(command -v tar)" > "$fake/tar"; chmod +x "$fake/tar"
    incomplete "direct, disk lost during the run" "$disk"; rm -rf "$disk.off"
    # A file that vanishes while rsync lists the source (exit code 24): the others are backed up
    prepare '.settings.staging_mode = "direct"'
    printf '#!/bin/sh\n"%s" "$@" || exit $?\ncase " $* " in *" --dry-run "*) echo "file has vanished: \"/x\"" >&2; exit 24 ;; esac\n' "$(command -v rsync)" > "$fake/rsync"; chmod +x "$fake/rsync"
    complete "direct, file vanished during the listing"
    check "$enc, direct, file vanished during the listing: the source is in the archive" grep -q '1/1 file sources successful' "$TMP/run.out"

    # A command writes in the directory where a source goes: in direct mode this source goes elsewhere
    prepare '.settings.staging_mode = "direct" | .custom_commands[0].output_file = "data/extra.txt"'
    complete "direct, destination already taken"
    check "$enc, direct, destination already taken: saved elsewhere, and said" grep -q "\[ERROR\].*$SRC is saved in 'hedgii_relocated/" "$HEDGII_LOG_FILE"
    prepare '.settings.staging_mode = "copy" | .custom_commands[0].output_file = "data/extra.txt"'
    complete "copy, command and source in the same directory"

    # Commands that are allowed to fail: only the ones whose output is required count
    local dump='.custom_commands[0].continue_on_error = true | .custom_commands[0].command = "echo half; exit 1"'
    prepare "$dump"; incomplete "failed dump" "Fake dump"
    prepare "$dump | .custom_commands[0].command = \"true\""; incomplete "empty dump" "Fake dump"
    local ext
    for ext in sql.gz SQL rdb tar.zst; do
        prepare "$dump | .custom_commands[0].output_file = \"databases/dump.$ext\""; incomplete "failed dump (.$ext)" "Fake dump"
    done
    prepare "$dump | .custom_commands[0].output_file = \"databases/dump.sql.gz\" | .custom_commands[0].command = \"(echo half; exit 1) | gzip\""; incomplete "failed dump hidden by a pipe" "Fake dump"
    # An empty .tar.gz used to be accepted, even from a blocking command: it must not stop the backup now
    local silent='.custom_commands[0].command = "true" | .custom_commands[0].output_file = "files.tar.gz" | .custom_commands[0].continue_on_error = false'
    prepare "$silent"; incomplete "blocking command with an empty .tar.gz" "Fake dump"
    prepare "$silent | .custom_commands[0].require_output = false"; complete "the same, declared optional"
    prepare "$silent | .custom_commands[0].allow_empty = true"; complete "the same, allowed to be empty"
    prepare "$silent | .custom_commands[0] |= (.allow_empty = true | .output_file = \"dump.sql\")"; complete "blocking .sql allowed to be empty"
    prepare "$dump | .custom_commands[0].allow_empty = true"; incomplete "failed dump allowed to be empty" "Fake dump"
    prepare "$dump | .custom_commands[0].output_file = \"system/keys.txt\" | .custom_commands[0].command = \"yes | head -n 100000 | head -n 5\""; complete "side command cut short by head"
    prepare "$dump | .custom_commands[0].output_file = \"system/docker.txt\""; complete "failed side command"
    prepare "$dump | .custom_commands[0].output_file = \"system/list.txt\" | .custom_commands[0].require_output = true"; incomplete "failed command with require_output" "Fake dump"
    prepare "$dump | .custom_commands[0].require_output = false"; complete "failed dump declared optional"

    # The archive itself says what it lacks: in its report, when it is restored, and when it is verified
    prepare "$source | $dump"; run_rc hedgii curl
    local made restored="$TMP/restored-incomplete"; made=$(newest "$enc"); : > "$TMP/run.out"; rm -rf "$restored"
    if [[ $enc == age ]]; then run_rc bash "$ROOT/scripts/decrypt.sh" --identity "$KEYS/main.key" "$made" "$restored"
    else run_rc bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$made" "$restored"; fi
    check "$enc, incomplete archive: restored all the same (got $rc)" test "$rc" -eq 0
    check "$enc, incomplete archive: decrypt.sh says what is missing" bash -c 'grep -q "INCOMPLETE" "$1" && grep -q "$2" "$1" && grep -q "Fake dump" "$1"' _ "$TMP/run.out" "$disk"
    check "$enc, incomplete archive: the report says what is missing" bash -c 'grep -q "INCOMPLETE" "$1" && grep -q "$2" "$1" && grep -q "Fake dump" "$1" && ! grep -q "Your data is safe" "$1"' _ "$restored/hedgii_backup_report.txt" "$disk"
    : > "$TMP/run.out"; if [[ $enc == age ]]; then run_rc hedgii verify --local --identity "$KEYS/main.key"; else run_rc hedgii verify --local; fi
    check "$enc, incomplete archive: verify passes but warns (got $rc)" bash -c '[[ $1 -eq 0 ]] && grep -q "WARN.*INCOMPLETE.*$3" "$2"' _ "$rc" "$TMP/run.out" "$disk"
    prepare "$source | .settings.rclone_remote = \"missing:x/\""; run_rc hedgii curl
    check "$enc, incomplete and not sent: the log says both (got $rc)" bash -c '[[ $1 -eq 4 ]] && grep -q "\[ERROR\].*INCOMPLETE.*$3" "$2"' _ "$rc" "$HEDGII_LOG_FILE" "$disk"
    mkdir "$disk"; echo x > "$disk/x"; prepare "$source"; mkdir "$disk"; echo x > "$disk/x"; run_rc hedgii curl
    : > "$TMP/run.out"; if [[ $enc == age ]]; then run_rc hedgii verify --local --identity "$KEYS/main.key"; else run_rc hedgii verify --local; fi
    refute "$enc, complete archive: verify does not warn" logged 'INCOMPLETE'
    # Advice for an empty output: not "require_output": false, which also hides the failures
    prepare "$silent"; run_rc hedgii curl
    refute "$enc, empty output: no advice that would hide failures" logged 'if it.s normal: "require_output": false'

    # A source that holds an old restore has a report too: decrypt.sh reads the one of the archive
    prepare "$source"; mkdir -p "$SRC/0-old" "$SRC/zz-old"; echo "Total files: 1" | tee "$SRC/0-old/hedgii_backup_report.txt" "$SRC/zz-old/hedgii_backup_report.txt" >/dev/null
    run_rc hedgii curl; made=$(newest "$enc"); : > "$TMP/run.out"
    # (tmpfs lists the last created first: the old reports come before the good one)
    restored=$(mktemp -d /dev/shm/hedgii-test.XXXXXX)
    if [[ $enc == age ]]; then run_rc bash "$ROOT/scripts/decrypt.sh" --identity "$KEYS/main.key" "$made" "$restored"
    else run_rc bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$made" "$restored"; fi
    check "$enc, source with an old report: decrypt.sh still says INCOMPLETE" logged "INCOMPLETE"
    rm -rf "$SRC/0-old" "$SRC/zz-old" "$restored"

    # Pruning by hand is not a way around
    prepare "$source"; run_rc hedgii curl; : > "$TMP/run.out"
    run_rc hedgii prune
    check "$enc, prune after an incomplete backup: exits 8 (got $rc)" test "$rc" -eq 8
    check "$enc, prune after an incomplete backup: deletes nothing" bash -c '[[ "$1" == *12345678* && "$2" == *1235678* ]]' _ "$(days "$BACKUPS")" "$(days "$REMOTE")"
    check "$enc, prune after an incomplete backup: says why" logged "$disk"
    : > "$TMP/run.out"; run_rc hedgii peek; check "$enc, peek says that retention is suspended" logged "WARN.*suspended.*$disk"
    run_rc hedgii prune --dry-run; check "$enc, prune --dry-run still lists (got $rc)" test "$rc" -eq 0
    run_rc hedgii prune --force
    check "$enc, prune --force: exits 0 (got $rc)" test "$rc" -eq 0
    check "$enc, prune --force: applies retention" bash -c '[[ "$1" != *1235678* ]]' _ "$(days "$REMOTE")"
    # Incomplete, then not uploaded: prune by hand is suspended too, and works again after a complete run
    prepare "$source | .settings.rclone_remote = \"missing:x/\""
    run_rc hedgii curl; check "$enc, incomplete and not sent: exits 4 (got $rc)" test "$rc" -eq 4
    run_rc hedgii prune; check "$enc, incomplete and not sent: prune exits 8 (got $rc)" test "$rc" -eq 8
    mkdir "$disk"; echo x > "$disk/x"; write_config tar.gz "$extra | $AGGRESSIVE | $source"; sleep 1
    run_rc hedgii curl; run_rc hedgii prune
    check "$enc, complete again: prune exits 0 (got $rc)" test "$rc" -eq 0
    # Said before the first backup too
    prepare "$source"; run_rc hedgii validate-config
    check "$enc, validate-config: WARN about a missing source (got $rc)" bash -c '[[ $1 -eq 0 ]] && grep -q "WARN.*$2" "$3"' _ "$rc" "$disk" "$TMP/run.out"
    mkdir "$disk"; : > "$TMP/run.out"; run_rc hedgii validate-config
    check "$enc, validate-config: WARN about an empty source" logged "WARN.*$disk"
    sleep 1
}

# --- gpg mode: same gpg calls as before, age never involved ---
section_gpg() {
    local fake="$TMP/fake" real fmt archive explicit extra; mkdir -p "$fake"; real=$(command -v gpg)
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$TMP/gpg.calls" "$real" > "$fake/gpg"
    printf '#!/bin/sh\necho "$0 $*" >> "%s"\nexit 1\n' "$TMP/age.calls" | tee "$fake/age" > "$fake/age-keygen"
    chmod +x "$fake/"*
    for explicit in "" '| .settings.encryption = "gpg"'; do for fmt in tar.gz zip; do
        extra="$GPG_SETTINGS $explicit"
        write_config "$fmt" "$extra"; : > "$TMP/gpg.calls"
        run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" curl
        check "gpg $fmt: curl exits 0 (got $rc)" test "$rc" -eq 0
        archive=$(newest "$fmt.gpg")
        cat > "$TMP/expected" <<EOF
--symmetric --cipher-algo AES256 --batch --yes --passphrase-file $TMP/passphrase --output $archive
--batch --quiet --passphrase-file $TMP/passphrase --decrypt $archive
EOF
        check "gpg $fmt: exactly the historical gpg calls" diff "$TMP/expected" "$TMP/gpg.calls"
        run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" validate-config
        check "gpg $fmt: validate-config exits 0 (got $rc)" test "$rc" -eq 0
        run_rc env PATH="$fake:$PATH" bash "$ROOT/hedgii.sh" verify --remote
        check "gpg $fmt: verify exits 0 (got $rc)" test "$rc" -eq 0
        check "gpg $fmt: restored with plain gpg" bash -c 'gpg --batch -q --passphrase-file "$1" -d "$2" > "$3"' _ "$TMP/passphrase" "$archive" "$TMP/plain"
        sleep 1
    done; done
    check "gpg mode never calls age" test ! -e "$TMP/age.calls"
    check "gpg mode writes no checksums file" test ! -e "$LEDGER"
    # Another server, already in age mode, shares the remote folder: verify still checks a .gpg archive
    cp "$TMP/passphrase" "$REMOTE/hedgii_backup_29991231_000000.tar.gz.age"; : > "$TMP/run.out"
    check "gpg mode: verify ignores the .age archives of another server" hedgii verify --remote
    check "gpg mode: and checks its latest .gpg archive" logged "SUMMARY verify=success source=remote archive=$(basename "$archive")"
    rm "$REMOTE/hedgii_backup_29991231_000000.tar.gz.age"
    # A .gpg archive of another server, newer and healthy, must not hide the damage of ours
    local suffix; suffix=$(basename "$archive"); suffix="${suffix#*.}"
    cp "$archive" "$REMOTE/hedgii_backup_29991231_000000_other.$suffix"; cp "$REMOTE/$(basename "$archive")" "$TMP/saved"; truncate -s 100 "$REMOTE/$(basename "$archive")"
    run_rc hedgii verify --remote; check "gpg mode, shared folder: verify checks the archive of this machine (got $rc)" test "$rc" -eq 6
    cp "$TMP/saved" "$REMOTE/$(basename "$archive")"; rm "$REMOTE"/hedgii_backup_29991231_*
    # No archive of this machine on the remote: never a success, even if those of others are fine
    mkdir "$TMP/renamed"; printf '#!/bin/sh\necho new-name\n' > "$TMP/renamed/hostname"; chmod +x "$TMP/renamed/hostname"; : > "$TMP/run.out"
    run_rc env PATH="$TMP/renamed:$PATH" bash "$ROOT/hedgii.sh" verify --remote; check "gpg mode, only archives of other machines: verify exits 6 (got $rc)" test "$rc" -eq 6
    check "gpg mode, only archives of other machines: says how to check one (renamed machine)" logged 'ERROR.*new-name.*--archive'
    run_rc env PATH="$TMP/renamed:$PATH" bash "$ROOT/hedgii.sh" verify --remote --archive "$(basename "$archive")"; check "gpg mode, renamed machine: --archive works (got $rc)" test "$rc" -eq 0
    # The second archive of the same second is one of ours too, web-1 is not web
    local me; me=$(hostname | tr -c 'A-Za-z0-9\n-' '-')
    cp "$TMP/passphrase" "$REMOTE/hedgii_backup_29991231_000000_$me-1.$suffix"; cp "$TMP/saved" "$REMOTE/hedgii_backup_29991230_000000_${me}_2.$suffix"; : > "$TMP/run.out"
    run_rc hedgii verify --remote; check "gpg mode: verify takes HOST_2, not HOST-1 (got $rc)" logged "SUMMARY verify=success source=remote archive=hedgii_backup_29991230_000000_${me}_2"
    rm "$REMOTE"/hedgii_backup_2999*
    # Archives from before the host was in the name
    mkdir "$TMP/kept"; mv "$REMOTE"/hedgii_backup_* "$TMP/kept/"; cp "$TMP/saved" "$REMOTE/hedgii_backup_20260101_020000.$suffix"
    check "gpg mode: verify finds archives without a host in their name" hedgii verify --remote
    rm "$REMOTE"/hedgii_backup_*; mv "$TMP/kept/"* "$REMOTE/"
    # Transition: the server is now in age mode, no .age archive yet
    write_config tar.gz '.settings.encrypt_passphrase_file = ($tmp + "/passphrase")'
    check "age mode, no .age archive yet: verify decrypts the latest .gpg one" hedgii verify --remote
    # Transition: the server is now in age mode, its last .gpg archives stay verifiable
    write_config tar.gz '.settings.encrypt_passphrase_file = ($tmp + "/passphrase")'
    check "age mode: verify still decrypts a .gpg archive" hedgii verify --local --archive "$(basename "$(newest tar.gz.gpg)")"
    check "age mode: verify still decrypts a remote .zip.gpg archive" hedgii verify --remote --archive "$(basename "$(newest zip.gpg)")"
    write_config tar.gz
    run_rc hedgii verify --local --archive "$(basename "$(newest tar.gz.gpg)")"
    check "age mode, passphrase gone: verify of a .gpg archive exits 6 (got $rc)" test "$rc" -eq 6
    # And back: a gpg server can still check its .age archives
    hedgii curl || ko "age run"
    write_config tar.gz "$GPG_SETTINGS"
    check "gpg mode: verify checks an .age archive by its checksum" hedgii verify --remote --archive "$(basename "$(newest age)")"
}

# --- Non-ASCII, spaces, quotes, newlines in file names ---
section_names() {
    # zip -@ reads one name per line and can't take these: said clearly, with the right count
    mkdir -p "$TMP/cr"; echo x > "$TMP/cr/"$'mid\rdle.txt'; echo x > "$TMP/cr/"$'end\r'; echo x > "$TMP/cr/ok"
    write_config zip '.settings.staging_mode = "direct" | .backup_sources[0].source = ($tmp + "/cr")'; : > "$TMP/run.out"
    run_rc hedgii curl; check "direct zip, carriage returns in names: ERROR with the count (got $rc)" logged 'ERROR.*2 file name\(s\) with a newline or a carriage return'
    refute "direct zip, carriage returns in names: no misleading WARN" logged 'vanished or unreadable'
    write_config tar.gz '.settings.staging_mode = "direct" | .backup_sources[0].source = ($tmp + "/cr")'; run_rc hedgii curl
    check "direct tar.gz, carriage returns in names: restored" bash -c 'age -d -i "$1" "$2" | tar -tzf - | grep -c "end\|mid" | grep -qx 2' _ "$KEYS/main.key" "$(newest tar.gz.age)"
    sleep 1
    local names=("logo_carré.png" "über.txt" "日本語.txt" "emoji 🦔.txt" "with space.txt" "quote'd \"x\".txt" "-dash.txt" 'back\#123slash.txt')
    local n mode fmt archive out locale
    mkdir -p "$SRC/été/日本" "$SRC/zz"
    echo "after every special name" > "$SRC/zz/after.txt"; echo x > "$SRC/École.txt"
    echo latin1 > "$SRC/"$'caf\xe9.txt'
    for n in "${names[@]}"; do echo "content of $n" > "$SRC/été/日本/$n"; done
    for locale in "" C.UTF-8; do for mode in copy direct; do for fmt in tar.gz zip; do
        # Newline: only where the report of the archive counts such a file once (direct mode)
        [[ "$mode $fmt" == "direct tar.gz" ]] && echo nl > "$SRC/été/"$'new\nline.txt' || rm -f "$SRC/été/"$'new\nline.txt'
        write_config "$fmt" ".settings.staging_mode = \"$mode\""
        # No locale (cron), or a UTF-8 one
        run_rc env -u LC_ALL -u LC_CTYPE LANG="$locale" bash "$ROOT/hedgii.sh" curl
        check "$mode $fmt, LANG='$locale': curl exits 0 (got $rc)" test "$rc" -eq 0
        archive=$(newest "$fmt.age"); out="$TMP/restore-$mode-$fmt-$locale"
        run_rc bash "$ROOT/scripts/decrypt.sh" --identity "$KEYS/main.key" "$archive" "$out"
        check "$mode $fmt: decrypt.sh exits 0 (got $rc)" test "$rc" -eq 0
        check "$mode $fmt, LANG='$locale': restored tree identical, names included" diff -r "$SRC" "$out/data"
        run_rc env -u LC_ALL -u LC_CTYPE LANG="$locale" bash "$ROOT/hedgii.sh" verify --local --identity "$KEYS/main.key"
        check "$mode $fmt, LANG='$locale': full verify finds every file (got $rc)" test "$rc" -eq 0
        sleep 1
    done; done; done
    # Non-ASCII paths for the keys and the backups themselves
    mkdir -p "$TMP/clés 🔑" "$TMP/sauvegardes été"
    cp "$TMP/recipients.txt" "$TMP/clés 🔑/clé publique.txt"; cp "$KEYS/main.key" "$TMP/clés 🔑/privée.key"
    write_config tar.gz '.settings.age_recipients_file = ($tmp + "/clés 🔑/clé publique.txt") | .settings.backup_dir = ($tmp + "/sauvegardes été")'
    run_rc hedgii curl; check "non-ASCII backup_dir and recipients path: curl exits 0 (got $rc)" test "$rc" -eq 0
    check "non-ASCII paths: verify --local" hedgii verify --local
    check "non-ASCII paths: verify --identity" hedgii verify --local --identity "$TMP/clés 🔑/privée.key"
}

# --- Restore with the archive and the private key only ---
section_restore() {
    head -c 200000 /dev/urandom > "$SRC/dir/random.bin"; ln -s file.txt "$SRC/dir/link"; mkdir "$SRC/empty"
    chmod 750 "$SRC/dir"; chmod 640 "$SRC/dir/file.txt"
    write_config tar.gz; hedgii curl || ko "tar.gz backup"
    write_config zip; hedgii curl || ko "zip backup"
    write_config tar.gz "$GPG_SETTINGS"; hedgii curl || ko "gpg backup"
    # Clean machine: only decrypt.sh, the archive and the key, empty environment
    local pc="$TMP/pc" fmt a; mkdir -p "$pc"
    cp "$ROOT/scripts/decrypt.sh" "$KEYS/main.key" "$KEYS/other.key" "$TMP/passphrase" "$pc/"
    cp "$REMOTE"/hedgii_backup_* "$pc/"
    decrypt() { rc=0; (cd "$pc" && env -i PATH="$PATH" HOME="$pc" bash ./decrypt.sh "$@") >>"$TMP/run.out" 2>&1 || rc=$?; }
    for fmt in tar.gz zip; do
        a=$(cd "$pc" && ls hedgii_backup_*."$fmt.age")
        decrypt --identity main.key "$a" "out-$fmt"; check "$fmt: restored on a clean machine (got $rc)" test "$rc" -eq 0
        check "$fmt: content identical" diff -r "$SRC/dir/random.bin" "$pc/out-$fmt/data/dir/random.bin"
        decrypt "$a" "bad-$fmt"; check "$fmt: no --identity is an error (got $rc)" test "$rc" -ne 0
        decrypt --passphrase-file passphrase "$a" "bad-$fmt"; check "$fmt: a passphrase can't open an .age archive (got $rc)" test "$rc" -ne 0
        decrypt --identity other.key "$a" "bad-$fmt"; check "$fmt: wrong key is an error (got $rc)" test "$rc" -ne 0
        decrypt --identity missing.key "$a" "bad-$fmt"; check "$fmt: missing key file is an error (got $rc)" test "$rc" -ne 0
        check "$fmt: nothing restored by the failed attempts" test -z "$(find "$pc/bad-$fmt" -type f 2>/dev/null)"
        head -c "$(($(stat -c %s "$pc/$a") - 1))" "$pc/$a" > "$pc/cut.$fmt.age"
        decrypt --identity main.key "cut.$fmt.age" "cut-$fmt"; check "$fmt: truncated archive is an error (got $rc)" test "$rc" -ne 0
        cp "$pc/$a" "$pc/renamed-$fmt"
        decrypt --identity main.key "renamed-$fmt" "out2-$fmt"; check "$fmt: format detected from the content (got $rc)" test "$rc" -eq 0
        check "$fmt: renamed archive restored" cmp -s "$SRC/dir/file.txt" "$pc/out2-$fmt/data/dir/file.txt"
        # Without any script, as documented
        (cd "$pc" && age -d -i main.key -o "plain.$fmt" "$a"); check "$fmt: plain age command works" test -s "$pc/plain.$fmt"
    done
    check "tar.gz: permissions and symlink restored" bash -c '[[ "$(stat -c %a "$1/file.txt")" == 640 && "$(readlink "$1/link")" == file.txt ]]' _ "$pc/out-tar.gz/data/dir"
    a=$(cd "$pc" && ls hedgii_backup_*.gpg)
    decrypt --passphrase-file passphrase "$a" out-gpg; check ".gpg archive still restored by decrypt.sh (got $rc)" test "$rc" -eq 0
    check ".gpg archive: content identical" cmp -s "$SRC/dir/random.bin" "$pc/out-gpg/data/dir/random.bin"
    cp "$pc/$a" "$pc/renamed-gpg"
    decrypt --passphrase-file passphrase renamed-gpg out-gpg2; check "renamed .gpg archive still detected (got $rc)" test "$rc" -eq 0
    # An old age can't read these keys: say so
    mkdir -p "$TMP/fake"; printf '#!/bin/sh\necho 1.2.1\n[ "$1" = --version ]\n' > "$TMP/fake/age"; chmod +x "$TMP/fake/age"; : > "$TMP/run.out"
    a=$(cd "$pc" && ls hedgii_backup_*.zip.age)
    PATH="$TMP/fake:$PATH" decrypt --identity main.key "$a" old; check "old age on the restoring machine is an error (got $rc)" test "$rc" -ne 0
    check "old age: the message gives the minimum" logged '1\.3\.1'
}

# --- Side tools ---
section_tools() {
    # change-passphrase makes no sense in age mode
    write_config tar.gz '.settings.encrypt_passphrase_file = ($tmp + "/passphrase")'
    local before; before=$(sha256sum "$TMP/passphrase")
    rc=0; printf 'y\nnewpassphrase\nnewpassphrase\n' | bash "$ROOT/hedgii.sh" change-passphrase >>"$TMP/run.out" 2>&1 || rc=$?
    check "change-passphrase in age mode exits 1 (got $rc)" test "$rc" -eq 1
    check "change-passphrase in age mode changes nothing" test "$(sha256sum "$TMP/passphrase")" = "$before" -a -z "$(find "$TMP" -maxdepth 1 -name 'passphrase.backup.*')"

    # recover_key.sh: no key here, and no new passphrase created
    write_config tar.gz '.settings.encrypt_passphrase_file = ($tmp + "/new-passphrase")'; : > "$TMP/run.out"
    rc=0; bash "$ROOT/scripts/recover_key.sh" < <(printf 'y\nnew\n') >>"$TMP/run.out" 2>&1 || rc=$?
    check "recover_key.sh in age mode exits 0 (got $rc)" test "$rc" -eq 0
    check "recover_key.sh in age mode: says the private key is not on the server" logged 'private key'
    check "recover_key.sh in age mode creates no passphrase" test ! -e "$TMP/new-passphrase"

    # hedgii-doctor (slow or intrusive system checks stubbed)
    local fake="$TMP/fake"; mkdir -p "$fake"
    printf '#!/bin/sh\nexit 0\n' | tee "$fake/apt-get" "$fake/clear" > "$fake/systemctl"; chmod +x "$fake/"*
    doctor() { : > "$TMP/run.out"; run_rc env PATH="$fake:$PATH" bash "$ROOT/scripts/hedgii-doctor.sh"; }
    write_config tar.gz; doctor
    check "doctor: age mode recognized" logged 'OK.*2 public key'
    refute "doctor: no complaint about a missing GPG passphrase in age mode" logged 'FAIL.*passphrase'
    cp "$KEYS/main.key" "$TMP/forgotten.txt"; doctor
    check "doctor: a private key next to the config is a FAIL" logged 'FAIL.*PRIVATE.*forgotten.txt'
    rm -f "$TMP/forgotten.txt"
    cp "$KEYS/classic.pub" "$TMP/recipients.txt"; doctor
    check "doctor: classic public key is a FAIL" logged 'FAIL.*(post-quantum|recipients)'
    cp "$KEYS/main.pub" "$TMP/recipients.txt"
    echo x > "$BACKUPS/hedgii_backup_20260101_000000.zip.age"; doctor
    check "doctor: unsent .age archive reported" logged 'never uploaded.*\.zip\.age'
    rm -f "$BACKUPS"/hedgii_backup_*

    # install-age.sh: a download that doesn't match the pinned checksum is never installed
    local prefix="$TMP/prefix"; mkdir -p "$prefix"
    printf '#!/bin/bash\nwhile [[ $# -gt 0 ]]; do [[ "$1" == -o ]] && out="$2"; shift; done\necho "not age" > "$out"\n' > "$fake/curl"; chmod +x "$fake/curl"
    local arch
    for arch in amd64 arm64 arm; do
        : > "$TMP/run.out"
        run_rc env PATH="$fake:$PATH" bash "$ROOT/scripts/install-age.sh" --arch "$arch" --prefix "$prefix"
        check "install-age $arch: wrong checksum refused (got $rc)" test "$rc" -ne 0
        check "install-age $arch: the message says checksum" logged '[Cc]hecksum'
    done
    printf '#!/bin/sh\nexit 22\n' > "$fake/curl"
    run_rc env PATH="$fake:$PATH" bash "$ROOT/scripts/install-age.sh" --prefix "$prefix"
    check "install-age: failed download is an error (got $rc)" test "$rc" -ne 0
    run_rc bash "$ROOT/scripts/install-age.sh" --arch mips --prefix "$prefix"
    check "install-age: unsupported architecture refused (got $rc)" test "$rc" -ne 0
    check "install-age: nothing installed by the failures" test -z "$(ls -A "$prefix")"
    check "install-age: pinned version is at least the required one" bash -c '
        v=$(sed -n "s/^AGE_VERSION=\"\(.*\)\"/\1/p" "$1/scripts/install-age.sh"); m=$(sed -n "s/^AGE_MIN_VERSION=\"\(.*\)\"/\1/p" "$1/hedgii.sh")
        [[ -n "$v" && -n "$m" && "$(printf "%s\n%s\n" "$m" "$v" | sort -V | head -1)" == "$m" ]]' _ "$ROOT"
}

"section_$SECTION"
if [[ $fail -ne 0 ]]; then
    echo "---- hedgii output ($SECTION) ----"; tail -n "${TAIL:-60}" "$TMP/run.out" | cut -c1-300
fi
echo "$count checks passed"
exit $fail
