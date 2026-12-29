#!/bin/bash
# 🦔 Extra destinations (#36): a second copy, sent less often, that this server can't delete.
# The locked bucket is played by fake-s3.py (write only, logs every request), the others are local.
# Usage: tests/destinations.sh [section...]   (default: all of them, see SECTIONS)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SECTIONS=(config schedule failures retention s3 status age)

for dep in age age-keygen cmp gpg jq python3 rclone rsync tar; do
    command -v "$dep" >/dev/null 2>&1 || { echo "Missing dependency: $dep" >&2; exit 1; }
done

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
SERVER=""
cleanup() {
    [[ -z "$SERVER" ]] || kill "$SERVER" 2>/dev/null || true
    [[ -n "${KEEP_TMP:-}" ]] || rm -rf "$TMP"
}
trap cleanup EXIT

fail=0
count=0
ok()   { echo "ok   - $*"; count=$((count + 1)); }
ko()   { echo "FAIL - $*"; fail=1; }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else ko "$name"; fi; }
refute() { local name="$1"; shift; if "$@"; then ko "$name"; else ok "$name"; fi; }

SRC="$TMP/src"; REMOTE="$TMP/remote"; COLD="$TMP/cold"; BACKUPS="$TMP/backups"; FAKE="$TMP/fake"
mkdir -p "$SRC" "$REMOTE" "$COLD" "$BACKUPS" "$FAKE"
echo "precious" > "$SRC/file.txt"
echo "hedgii-test-passphrase" > "$TMP/passphrase"; chmod 600 "$TMP/passphrase"
printf '[test]\ntype = local\n' > "$TMP/rclone.conf"
printf '#!/bin/sh\nexit 0\n' > "$FAKE/sleep"    # no 30 s pauses between the attempts
# Notifications and pings end up in a file
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/curl.log"\n' "$TMP" > "$FAKE/curl"
chmod +x "$FAKE/"*

export HEDGII_CONFIG_FILE="$TMP/config.json" HEDGII_LOG_FILE="$TMP/hedgii.log" HEDGII_LOCK_FILE="$TMP/hedgii.lock"
export RCLONE_LOW_LEVEL_RETRIES=2   # rclone waits longer and longer between them
unset AWS_CA_BUNDLE     # rclone 1.60 refuses to start with it
ID="$(hostname | tr -c 'A-Za-z0-9\n-' '-').$(realpath -m "$HEDGII_CONFIG_FILE" | tr -d '\n' | sha256sum | cut -c1-8)"
SENT="$BACKUPS/hedgii_sent.$ID.cold"            # last successful send
WAITING="$BACKUPS/hedgii_waiting.$ID.cold"      # archive that is due and not sent yet

COLD_DEST='{name: "cold", rclone_remote: ("test:" + $tmp + "/cold/"), every_days: 7, append_only: true}'
# write_config [jq filter]: gpg mode, one extra destination, the harshest retention
write_config() {
    jq -n --arg src "$SRC" --arg tmp "$TMP" '{
        backup_sources: [{source: $src, destination: "data", description: "Source"}],
        custom_commands: [{command: ("echo ran >> " + $tmp + "/collected; echo dump-data"), description: "Fake dump",
            output_file: "databases/dump.sql", timeout: 60}],
        retention: {local_keep_last: 0, local_keep_days: 0, remote_keep_days: 1},
        notifications: {on: ["failure", "warning", "success"], discord_webhook: "https://discord.invalid/hook", ping_url: "https://ping.invalid/x"},
        settings: {
            encrypt_passphrase_file: ($tmp + "/passphrase"), staging_dir: ($tmp + "/staging"), backup_dir: ($tmp + "/backups"),
            compression_format: "tar.gz", sync_method: "rclone", rclone_remote: ("test:" + $tmp + "/remote/"), rclone_config: ($tmp + "/rclone.conf"),
            extra_destinations: ['"$COLD_DEST"']
        }
    } | '"${1:-.}" > "$HEDGII_CONFIG_FILE"
}
hedgii() { PATH="$FAKE:$PATH" bash "$ROOT/hedgii.sh" "$@" >>"$TMP/run.out" 2>&1; }
run_rc() { rc=0; "$@" >>"$TMP/run.out" 2>&1 || rc=$?; }
# backup: a new run, with its own second (so its own archive name), log and notifications
backup() { command sleep 1; : > "$TMP/run.out"; : > "$HEDGII_LOG_FILE"; : > "$TMP/curl.log"; : > "$TMP/collected"; run_rc hedgii curl; }
names() { find "$1" -name 'hedgii_backup_*' ! -name '*.uploaded' -printf '%f\n' 2>/dev/null | sort; }
number() { names "$1" | wc -l; }
last() { names "$1" | tail -n1; }
logged() { grep -qE -- "$1" "$TMP/run.out"; }
notified() { grep -qE -- "$1" "$TMP/curl.log"; }
days_ago() { date -d "$1 days ago" +%F; }
sent_days_ago() { sed -i -E "1s/^[^ ]+/$(days_ago "$1")/" "$SENT"; }
break_cold() { rm -rf "$COLD"; echo "not a directory" > "$COLD"; }
repair_cold() { rm -rf "$COLD"; mkdir "$COLD"; }
restores() { gpg --batch --quiet --passphrase-file "$TMP/passphrase" --pinentry-mode loopback -d "$1" 2>/dev/null | tar -xzOf - ./data/file.txt 2>/dev/null | grep -qx precious; }

# --- Configuration ---
section_config() {
    write_config; run_rc hedgii validate-config
    check "valid destination: validate-config exits 0 (got $rc)" test "$rc" -eq 0
    check "valid destination: listed with its schedule" logged 'cold.*7 day'
    check "gpg mode: warns that the passphrase is on this server" logged 'WARN.*passphrase'
    write_config 'del(.settings.extra_destinations)'; : > "$TMP/run.out"; run_rc hedgii validate-config
    check "no extra destination: validate-config exits 0 (got $rc)" test "$rc" -eq 0
    refute "no extra destination: nothing said about it" logged 'destination'
    backup
    check "no extra destination: backup exits 0 (got $rc)" test "$rc" -eq 0
    check "no extra destination: no state file" test -z "$(find "$BACKUPS" -name 'hedgii_sent.*' -o -name 'hedgii_waiting.*')"
    refute "no extra destination: nothing said by the backup" logged 'extra|cold'

    # Two remotes in rclone.conf: rclone still writes when the first one is found, that is not a failure
    write_config; printf '#!/bin/bash\n[[ "$*" == *listremotes* ]] || exec "%s" "$@"\necho test:; command sleep 0.3; echo other:\nexit 0\n' "$(command -v rclone)" > "$FAKE/rclone"
    chmod +x "$FAKE/rclone"; rm -f "$SENT"; repair_cold; backup; rm "$FAKE/rclone"
    check "several rclone remotes: backup exits 0 (got $rc)" test "$rc" -eq 0
    check "several rclone remotes: both copies sent" test -s "$REMOTE/$(last "$COLD")" -a "$(number "$COLD")" -eq 1

    accepted() { # <label> <jq filter> <copies sent there> <sed command on the file: jq can't write the same key twice>
        repair_cold; rm -f "$REMOTE/"* "$BACKUPS/"*; : > "$TMP/run.out"
        write_config "$2"; sed -i "$4" "$HEDGII_CONFIG_FILE"
        run_rc hedgii validate-config
        check "$1: validate-config exits 0 (got $rc)" test "$rc" -eq 0
        backup
        check "$1: backup exits 0 (got $rc)" test "$rc" -eq 0
        check "$1: $3 sent there, nothing kept here" test "$(number "$COLD")" -eq "$3" -a "$(number "$BACKUPS")" -eq 0
    }
    # Only the names of the settings count, neither their values nor the notes and what is put aside ("_...")
    local notes='1s|{|{"_note": 1, "_note": 2, "retention": {"local_keep_last": 5},|'
    accepted "no extra destination, a key written twice" 'del(.settings.extra_destinations) | .backup_sources[0].description = "extra destination"' 0 "$notes"
    accepted "one extra destination, another key written twice" '.' 1 "$notes"
    accepted "extra destinations put aside" '.settings._extra_destinations = .settings.extra_destinations | del(.settings.extra_destinations)' 0 "$notes"

    refused() { # <label> <jq filter> <message> [sed command on the file: jq can't write the same key twice]
        repair_cold; rm -f "$REMOTE/"* "$BACKUPS/"*; : > "$TMP/run.out"
        write_config "$2"; [[ -z "${4:-}" ]] || sed -i "$4" "$HEDGII_CONFIG_FILE"
        run_rc hedgii validate-config
        check "$1: validate-config exits 1 (got $rc)" test "$rc" -eq 1
        check "$1: validate-config says why" logged "ERROR.*$3"
        backup
        check "$1: the main copy is sent all the same" test "$(number "$REMOTE")" -eq 1
        check "$1: the run ends in error (got $rc)" test "$rc" -eq 4
        check "$1: nothing sent there" test "$(number "$COLD")" -eq 0
        run_rc hedgii prune
        check "$1: the archive is kept, by hedgii prune too" test "$(number "$BACKUPS")" -eq 1
    }
    local d='.settings.extra_destinations'
    refused "not a list" "$d = ${d}[0]" "must be a list"
    refused "at the root of the file" ".extra_destinations = $d | del($d)" "settings.extra_destinations"
    refused "mistyped setting" ".settings.extra_destination = $d | del($d)" "extra_destination:.*settings.extra_destinations"
    refused "in another block" ".retention.extra_destinations = $d | del($d)" "retention.extra_destinations.*settings.extra_destinations"
    local block='"extra_destinations": [{"name": "cold", "rclone_remote": "test:'"$COLD"'", "every_days": 7, "append_only": true}]'
    refused "second settings block" "del($d)" "twice" "1s|{|{\"settings\": {$block},|"
    refused "list above an empty one" "$d = []" "twice" "s|\"settings\": {|&$block,|"
    refused "not an object" "$d = [\"cold\"]" "must be an object"
    refused "no name" "${d}[0] |= del(.name)" "name"
    refused "name with a slash" "${d}[0].name = \"../cold\"" "name"
    refused "twice the same name" "$d += [${d}[0]]" "twice"
    refused "mistyped option" "${d}[0].every_day = 3" "every_day\$"
    refused "no every_days" "${d}[0] |= del(.every_days)" "every_days"
    refused "every_days 0" "${d}[0].every_days = 0" "every_days"
    refused "every_days as text" "${d}[0].every_days = \"7\"" "every_days"
    refused "every_days 1.5" "${d}[0].every_days = 1.5" "every_days"
    refused "append_only false" "${d}[0].append_only = false" "append_only"
    refused "no append_only" "${d}[0] |= del(.append_only)" "append_only"
    refused "no rclone_remote" "${d}[0] |= del(.rclone_remote)" "rclone_remote"
    refused "unknown rclone remote" "${d}[0].rclone_remote = \"nowhere:bucket/\"" "nowhere"
    # remote_keep_days would delete these archives
    refused "folder of the main destination" "${d}[0].rclone_remote = (.settings.rclone_remote | rtrimstr(\"/\"))" "main destination"
    refused "storage_class with an option" "${d}[0].storage_class = \"--dry-run\"" "storage_class"
}

# --- every_days ---
section_schedule() {
    write_config; backup
    check "first run exits 0 (got $rc)" test "$rc" -eq 0
    check "first run: sent to both" test "$(number "$REMOTE")$(number "$COLD")" = 11
    check "first run: one backup only, the same file on both sides" bash -c '[[ $(wc -l < "$1/collected") -eq 1 ]] && cmp "$1/remote/$2" "$1/cold/$2"' _ "$TMP" "$(last "$REMOTE")"
    check "first run: the cold copy restores" restores "$COLD/$(last "$COLD")"
    check "first run: the send is recorded" grep -qE "^$(date +%F) [0-9]+ $(last "$COLD")\$" "$SENT"
    check "first run: nothing waiting" test ! -e "$WAITING"
    check "first run: local retention applies" test "$(number "$BACKUPS")" -eq 0
    expect() { # <label> <expected number of new cold archives>
        local before; before=$(number "$COLD"); backup
        check "$1: exits 0 (got $rc)" test "$rc" -eq 0
        check "$1: $2 archive(s) sent" test $(($(number "$COLD") - before)) -eq "$2"
    }
    expect "same day" 0
    check "not due: the next send is announced" logged 'cold.*7 day'
    sent_days_ago 6; expect "6 days later" 0
    sent_days_ago 7; expect "7 days later" 1
    check "7 days later: the date moves on" grep -q "^$(date +%F) " "$SENT"
    sent_days_ago 40; expect "server off for a month" 1
    sed -i -E "1s/^[^ ]+/$(date -d '3 days' +%F)/" "$SENT"; expect "last send in the future (clock changed)" 1
    echo "garbage" > "$SENT"; expect "unreadable state" 1
    printf '2026-99-99 1 x\n' > "$SENT"; expect "impossible date" 1
    : > "$SENT"; expect "empty state" 1
    rm -f "$SENT"; expect "lost state" 1
    write_config '.settings.extra_destinations[0].every_days = 1'
    expect "every day, same day" 0; sent_days_ago 1; expect "every day, next day" 1
    # Same name, other place: what was sent to the test bucket is not in the real one
    write_config '.settings.extra_destinations[0].rclone_remote = "test:" + $tmp + "/real bucket/"'; : > "$TMP/run.out"; run_rc hedgii sync-status
    check "other bucket, same name: never sent there" logged 'real bucket.*never sent'
    backup; check "other bucket, same name: sent at once (got $rc)" test "$rc" -eq 0 -a "$(number "$TMP/real bucket")" -eq 1
    backup; check "other bucket, same name: once" test "$(number "$TMP/real bucket")" -eq 1
    write_config; rm -f "$SENT"
    # The state can't be written: sent again next time rather than never, and said
    rm -f "$SENT"; mkdir "$SENT"; backup
    check "state not writable: ERROR" logged "ERROR.*$SENT"
    rmdir "$SENT" 2>/dev/null || rm -rf "$SENT"; expect "state not writable: sent again" 1
    # The size drops: sent, and said
    printf '%s 999999999 hedgii_backup_x\n' "$(days_ago 7)" > "$SENT"; backup
    check "much smaller archive: exits 0 (got $rc)" test "$rc" -eq 0
    check "much smaller archive: ERROR names the destination" logged 'ERROR.*cold.*smaller'
    check "much smaller archive: warning notification" notified 'backup warning'
    check "much smaller archive: sent" grep -q "^$(date +%F) " "$SENT"
}

# --- A destination that fails ---
section_failures() {
    local one two
    break_cold; write_config; backup; one=$(last "$REMOTE")
    check "cold copy fails: exits 4 (got $rc)" test "$rc" -eq 4
    check "cold copy fails: the main copy is sent" test -n "$one"
    check "cold copy fails: SUMMARY names it" logged 'SUMMARY status=upload_failed.*cold'
    check "cold copy fails: failure notification" notified 'backup failure'
    check "cold copy fails: the notification names it" notified 'ERROR.*cold'
    check "cold copy fails: failure ping" notified 'ping.invalid/x/fail'
    check "cold copy fails: not recorded" test ! -e "$SENT"
    check "cold copy fails: the archive is kept, whatever the retention" test -s "$BACKUPS/$one"
    check "cold copy fails: by hedgii prune too" bash -c 'PATH="$3:$PATH" bash "$1/hedgii.sh" prune >/dev/null 2>&1; [[ -s "$2" ]]' _ "$ROOT" "$BACKUPS/$one" "$FAKE"
    # Another configuration that shares backup_dir, without extra destination
    ( export HEDGII_CONFIG_FILE="$TMP/other.json"; write_config 'del(.settings.extra_destinations)'; hedgii prune ) || true
    check "cold copy fails: kept by the other configurations of backup_dir" test -s "$BACKUPS/$one"
    backup; two=$(last "$REMOTE")
    check "still failing: exits 4 (got $rc)" test "$rc" -eq 4
    check "still failing: only the last archive is kept, the disk doesn't fill up" test "$(names "$BACKUPS")" = "$two"
    # Old remote archives are still purged: the main destination is complete
    cp "$REMOTE/$one" "$REMOTE/hedgii_backup_20200101_000000.tar.gz.gpg"; touch -d '2020-01-01' "$REMOTE/hedgii_backup_20200101_000000.tar.gz.gpg"
    backup; check "still failing: the main destination keeps its retention" test ! -e "$REMOTE/hedgii_backup_20200101_000000.tar.gz.gpg"
    repair_cold; backup
    check "repaired: exits 0 (got $rc)" test "$rc" -eq 0
    check "repaired: caught up with the archive of the day" test "$(names "$COLD")" = "$(last "$REMOTE")"
    check "repaired: nothing kept any more" test "$(number "$BACKUPS")" -eq 0 -a ! -e "$WAITING"

    # Can't even be tried: remote removed from rclone.conf
    rm -f "$SENT"; repair_cold; cp "$TMP/rclone.conf" "$TMP/rclone.ok"; write_config '.settings.extra_destinations[0].rclone_remote = "gone:" + $tmp + "/cold/"'; backup; one=$(last "$REMOTE")
    check "remote missing: exits 4 (got $rc)" test "$rc" -eq 4
    check "remote missing: the archive is kept" test "$(names "$BACKUPS")" = "$one"
    run_rc hedgii prune; check "remote missing: by hedgii prune too" test "$(names "$BACKUPS")" = "$one"
    printf '[gone]\ntype = local\n' >> "$TMP/rclone.conf"; backup; mv "$TMP/rclone.ok" "$TMP/rclone.conf"
    check "remote back: sent, nothing kept (got $rc)" test "$rc" -eq 0 -a "$(number "$COLD")" -eq 1 -a "$(number "$BACKUPS")" -eq 0

    # The main one fails, the cold one works
    rm -f "$SENT"; repair_cold; write_config '.settings.rclone_remote = "test:" + $tmp + "/passphrase/x/"'; backup
    check "main copy fails: exits 4 (got $rc)" test "$rc" -eq 4
    check "main copy fails: the cold copy is sent and recorded" test "$(number "$COLD")" -eq 1 -a -s "$SENT"
    check "main copy fails: the archive is kept" test "$(names "$BACKUPS")" = "$(last "$COLD")"
    # Both
    rm -f "$SENT" "$BACKUPS"/hedgii_backup_*; break_cold; backup
    check "both fail: exits 4 (got $rc)" test "$rc" -eq 4
    check "both fail: said for the cold one" logged 'ERROR.*cold'
    check "both fail: said for the main one" logged 'ERROR.*Upload failed'
    check "both fail: SUMMARY names the two" logged 'SUMMARY.*destination=rclone,cold '
    check "both fail: the archive is kept" test "$(number "$BACKUPS")" -eq 1

    # Two extra destinations: the first one fails, the second one is served
    rm -f "$SENT" "$WAITING" "$BACKUPS"/hedgii_backup_*; mkdir -p "$TMP/cold2"
    write_config '.settings.extra_destinations += [.settings.extra_destinations[0] | .name = "cold2" | .rclone_remote = "test:" + $tmp + "/cold2"]'; backup
    check "one of two fails: exits 4 (got $rc)" test "$rc" -eq 4
    check "one of two fails: the other one is served" test "$(number "$TMP/cold2")" -eq 1
    check "one of two fails: only the failed one is waiting" test -e "$WAITING" -a ! -e "$BACKUPS/hedgii_waiting.$ID.cold2"
    # Destination removed from the configuration: it no longer holds an archive back
    write_config 'del(.settings.extra_destinations)'; backup
    check "destination removed: its archive follows the retention again (got $rc)" test "$rc" -eq 0 -a "$(number "$BACKUPS")" -eq 0

    # Incomplete backup: not sent, a complete one takes the slot of the week
    rm -f "$SENT"; repair_cold; write_config '.backup_sources += [{source: ($tmp + "/disk"), destination: "disk", description: "Disk"}]'; backup
    check "incomplete backup: exits 8 (got $rc)" test "$rc" -eq 8
    check "incomplete backup: not sent to the cold destination" test "$(number "$COLD")" -eq 0 -a ! -e "$SENT"
    check "incomplete backup: said" logged 'WARN.*cold.*incomplete'
    mkdir "$TMP/disk"; echo x > "$TMP/disk/x"; backup
    check "complete again: sent (got $rc)" test "$rc" -eq 0 -a "$(number "$COLD")" -eq 1
    # It doesn't take the place of a complete one that is waiting, even with a mistake in the configuration
    rm -rf "$TMP/disk"; rm -f "$SENT"; break_cold; write_config; backup; one=$(last "$BACKUPS")
    write_config '.settings.extra_destinations[0].every_days = 0 | .backup_sources += [{source: ($tmp + "/disk"), destination: "disk", description: "Disk"}]'; backup
    check "incomplete backup, mistake in the configuration: the complete archive is still the one that waits (got $rc)" test "$rc" -eq 8 -a "$(cat "$WAITING")" = "$one"
    # Nothing due any more (every_days raised): nothing is held back
    repair_cold; write_config; backup; echo "$(last "$REMOTE")" > "$WAITING"; backup
    check "not due: no archive held back (got $rc)" test "$rc" -eq 0 -a ! -e "$WAITING" -a "$(number "$BACKUPS")" -eq 0
    # The name of the waiting archive can't be written: this run keeps it all the same
    rm -f "$SENT"; break_cold; mkdir "$WAITING"; backup
    check "waiting file not writable: the archive is kept (got $rc)" test "$rc" -eq 4 -a "$(number "$BACKUPS")" -eq 1
    write_config '.settings.extra_destinations[0].every_days = 0'; backup
    check "waiting file not writable, mistake in the configuration: the archive is kept (got $rc)" test "$rc" -eq 4 -a -s "$BACKUPS/$(last "$REMOTE")"
    rmdir "$WAITING"
    # rclone missing: OneDrive users have none
    rm -f "$SENT"; repair_cold; write_config; printf '#!/bin/sh\nexit 127\n' > "$FAKE/rclone"; chmod +x "$FAKE/rclone"; backup; rm "$FAKE/rclone"
    check "rclone broken: exits 4 (got $rc)" test "$rc" -eq 4
}

# --- Nothing is ever deleted there ---
section_retention() {
    local cold
    for cold in cold remote/frozen; do
        rm -rf "$COLD" "$REMOTE"; mkdir -p "$TMP/$cold" "$REMOTE"; rm -f "$SENT"
        write_config ".settings.extra_destinations[0].rclone_remote = \"test:\" + \$tmp + \"/$cold\""
        echo old > "$TMP/$cold/hedgii_backup_20200101_000000.tar.gz.gpg"; echo old > "$REMOTE/hedgii_backup_20200101_000000.tar.gz.gpg"
        touch -d 2020-01-01 "$TMP/$cold/hedgii_backup_20200101_000000.tar.gz.gpg" "$REMOTE/hedgii_backup_20200101_000000.tar.gz.gpg"
        backup; run_rc hedgii prune
        check "$cold: the main destination is purged" test ! -e "$REMOTE/hedgii_backup_20200101_000000.tar.gz.gpg"
        check "$cold: the old archive is still there" test -s "$TMP/$cold/hedgii_backup_20200101_000000.tar.gz.gpg"
        run_rc hedgii prune --force
        check "$cold: even with --force" test "$(number "$TMP/$cold")" -eq 2
    done
}

# --- Locked bucket ---
section_s3() {
    local port requests="$TMP/requests" name
    port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
    echo ok > "$TMP/mode"; : > "$requests"
    python3 -I "$ROOT/tests/fake-s3.py" "$port" "$requests" "$TMP/s3" "$TMP/mode" 2>"$TMP/server.log" & SERVER=$!
    for _ in $(seq 50); do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break; command sleep 0.1; done
    printf '[frozen]\ntype = s3\nprovider = Scaleway\naccess_key_id = test\nsecret_access_key = test\nregion = fr-par\nendpoint = http://s3.invalid\n' >> "$TMP/rclone.conf"
    export http_proxy="http://127.0.0.1:$port" HTTP_PROXY="http://127.0.0.1:$port"
    local bucket='.settings.extra_destinations[0] |= (.rclone_remote = "frozen:bucket/server/" | .storage_class = "GLACIER")'
    write_config "$bucket"
    run_rc hedgii validate-config; check "s3: validate-config exits 0 (got $rc)" test "$rc" -eq 0
    run_rc hedgii sync-status; run_rc hedgii test-sync; run_rc hedgii peek
    check "s3: no request before the first send (a test file would stay locked)" test ! -s "$requests"
    write_only() { # <label>
        refute "$1: never read, listed or deleted" grep -qE '^(GET|HEAD|DELETE)' "$requests"
        refute "$1: no lock header, the bucket decides" grep -qvE 'lock=none' "$requests"
        refute "$1: every upload carries its MD5" grep -qE '^PUT.*md5=no' "$requests"
    }
    backup; name=$(last "$REMOTE")
    check "s3: exits 0 (got $rc)" test "$rc" -eq 0
    check "s3: same archive in the bucket" cmp "$REMOTE/$name" "$TMP/s3/bucket/server/$name"
    check "s3: cold storage class" grep -q '^PUT.*class=GLACIER' "$requests"
    check "s3: one request" test "$(wc -l < "$requests")" -eq 1
    write_only "s3"
    # In several parts
    head -c 12000000 /dev/urandom > "$SRC/big.bin"; rm -f "$SENT"; : > "$requests"
    # As above 256 MiB: rclone 1.64 and later then use several threads, and read the object back at the end. Refused,
    # so sent again, and each copy stays locked. The rclone of the CI job "Oldest bash, recent rclone" shows it.
    export RCLONE_S3_UPLOAD_CUTOFF=5M RCLONE_S3_CHUNK_SIZE=5M RCLONE_MULTI_THREAD_CUTOFF=5M; backup; name=$(last "$REMOTE")
    check "s3, several parts: exits 0 (got $rc)" test "$rc" -eq 0
    check "s3, several parts: sent once" test "$(grep -c '^POST.*uploads' "$requests")" -eq 1
    check "s3, several parts: same archive in the bucket" cmp "$REMOTE/$name" "$TMP/s3/bucket/server/$name"
    check "s3, several parts: really sent in parts" test "$(grep -c '^PUT.*partNumber' "$requests")" -ge 3
    check "s3, several parts: cold storage class" grep -q '^POST.*class=GLACIER' "$requests"
    write_only "s3, several parts"
    local mode size
    for size in parts single; do
        [[ $size == parts ]] || { unset RCLONE_S3_UPLOAD_CUTOFF RCLONE_S3_CHUNK_SIZE RCLONE_MULTI_THREAD_CUTOFF; rm -f "$SRC/big.bin"; }
        for mode in denied cut corrupt; do
            rm -f "$SENT"; echo "$mode" > "$TMP/mode"; backup
            check "s3 $mode ($size): exits 4 (got $rc)" test "$rc" -eq 4
            check "s3 $mode ($size): not recorded, archive kept" test ! -e "$SENT" -a -s "$BACKUPS/$(last "$REMOTE")"
            check "s3 $mode ($size): said" logged 'ERROR.*cold'
        done
    done
    # The answer gets lost: the bucket has it, Hedgii can't know. A duplicate rather than a hole.
    echo lost > "$TMP/mode"; : > "$requests"; backup
    check "s3, answer lost: exits 4 (got $rc)" test "$rc" -eq 4
    check "s3, answer lost: the archive is kept" test ! -e "$SENT" -a "$(number "$BACKUPS")" -eq 1
    echo ok > "$TMP/mode"; backup
    check "s3, repaired: exits 0 (got $rc)" test "$rc" -eq 0
    check "s3, repaired: recorded, nothing kept" test -s "$SENT" -a "$(number "$BACKUPS")" -eq 0
    : > "$requests"; run_rc hedgii prune --force; run_rc hedgii verify --remote; run_rc hedgii sync-status; run_rc hedgii test-sync; backup
    check "s3: no request from prune, verify, status, tests, or a run that is not due" test ! -s "$requests"
    refute "the keys of the bucket are not logged" grep -rqF 'secret_access_key' "$TMP/run.out" "$HEDGII_LOG_FILE"
}

# --- What the commands say ---
section_status() {
    write_config; : > "$TMP/run.out"; run_rc hedgii sync-status
    check "status: exits 0 (got $rc)" test "$rc" -eq 0
    check "status: never sent" logged 'cold.*never sent'
    backup; : > "$TMP/run.out"; run_rc hedgii sync-status
    check "status: last send and next one" logged "cold.*$(date +%F).*$(last "$COLD").*7 day"
    refute "status: nothing wrong" logged 'WARN|ERROR'
    sent_days_ago 7; : > "$TMP/run.out"; run_rc hedgii sync-status
    check "status: due" logged 'cold.*next backup'
    refute "status: due today is not late" logged 'WARN'
    sent_days_ago 9; : > "$TMP/run.out"; run_rc hedgii sync-status
    check "status: late" logged 'WARN.*cold.*late'
    break_cold; backup; : > "$TMP/run.out"; run_rc hedgii sync-status
    check "status: names the archive that is waiting" logged "WARN.*cold.*$(last "$BACKUPS")"
    write_config '.settings.extra_destinations[0].every_days = 0'; : > "$TMP/run.out"; run_rc hedgii sync-status
    check "status: mistake in the configuration" logged 'ERROR.*cold.*every_days'
}

# --- age mode: same thing, with its interruptible run ---
section_age() {
    local flag="$TMP/flag" archive pid
    age-keygen -pq -o "$TMP/key" 2>/dev/null; age-keygen -y "$TMP/key" > "$TMP/recipients.txt"
    local age_mode='.settings.encryption = "age" | .settings.age_recipients_file = $tmp + "/recipients.txt"'
    write_config "$age_mode"; : > "$TMP/run.out"; run_rc hedgii validate-config
    refute "age: no warning about the passphrase" logged 'WARN.*passphrase'
    backup
    check "age: exits 0 (got $rc)" test "$rc" -eq 0
    check "age: the cold copy restores with the private key" bash -c 'age -d -i "$1" "$2" | tar -xzOf - ./data/file.txt | grep -qx precious' _ "$TMP/key" "$COLD/$(last "$COLD")"
    # Stopped during the cold upload: the main copy is there, the archive waits here
    rm -f "$SENT"
    printf '#!/bin/bash\nfor a; do [[ "$a" == copyto && "$*" == */cold/* ]] && { touch "%s"; exec sleep 60; }; done\nexec "%s" "$@"\n' "$flag" "$(command -v rclone)" > "$FAKE/rclone"
    rm "$FAKE/sleep"; chmod +x "$FAKE/rclone"; command sleep 1; : > "$TMP/run.out"
    PATH="$FAKE:$PATH" bash "$ROOT/hedgii.sh" curl >>"$TMP/run.out" 2>&1 & pid=$!
    for _ in $(seq 200); do [[ -e "$flag" ]] && break; command sleep 0.1; done
    check "age, stopped: reaches the cold upload" test -e "$flag"
    kill -TERM "$pid"; rc=0; wait "$pid" || rc=$?
    archive=$(last "$BACKUPS")
    check "age, stopped: exits 143 (got $rc)" test "$rc" -eq 143
    check "age, stopped: main copy sent and marked" test -s "$REMOTE/$archive" -a -e "$BACKUPS/$archive.uploaded"
    check "age, stopped: not recorded as sent" test ! -e "$SENT"
    rm -f "$FAKE/rclone"; run_rc hedgii prune
    check "age, stopped: prune keeps the waiting archive" test -s "$BACKUPS/$archive"
    backup
    check "age, next run: exits 0, sent, nothing kept (got $rc)" test "$rc" -eq 0 -a -s "$SENT" -a "$(number "$BACKUPS")" -eq 0
}

"section_$SECTION"
if [[ $fail -ne 0 ]]; then
    echo "---- hedgii output ($SECTION) ----"; tail -n "${TAIL:-40}" "$TMP/run.out" | cut -c1-300
fi
echo "$count checks passed"
exit $fail
