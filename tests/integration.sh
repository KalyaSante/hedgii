#!/bin/bash
# 🦔 Hedgii integration tests: real backup → upload (local rclone remote) → restore round trips.
# No root, no secrets: everything lives in a temp dir.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
cleanup() { [[ -z "${SMALL:-}" ]] || $SUDO umount "$SMALL" 2>/dev/null || true; [[ -n "${HTTP_PID:-}" ]] && kill "$HTTP_PID" 2>/dev/null; [[ -n "${KEEP_TMP:-}" ]] || rm -rf "$TMP"; }
trap cleanup EXIT

for dep in age age-keygen diff gpg jq rclone rsync tar unzip zip flock; do
    command -v "$dep" >/dev/null 2>&1 || { echo "Missing dependency: $dep" >&2; exit 1; }
done

for tool in age age-keygen; do
    [[ "$(printf '%s\n' 1.3.1 "$("$tool" --version | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1)" | sort -V | head -n1)" == 1.3.1 ]] \
        || { echo "$(command -v "$tool") is too old: sudo bash scripts/install-age.sh" >&2; exit 1; }
done

fail=0
ok()   { echo "ok   - $*"; }
ko()   { echo "FAIL - $*"; fail=1; }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else ko "$name"; fi; }

SRC1="$TMP/src1"; SRC2="$TMP/src2"; REMOTE="$TMP/remote"; BACKUPS="$TMP/backups"
mkdir -p "$SRC1/nested" "$SRC1/node_modules/pkg" "$SRC2" "$REMOTE"
echo "first"   > "$SRC1/nested/first.txt"
echo "dep"     > "$SRC1/node_modules/pkg/index.js"
echo "skip"    > "$SRC1/ignored.skipme"
echo "per-src" > "$SRC2/local.only"
echo "second"  > "$SRC2/second.txt"
echo "hedgii-test-passphrase" > "$TMP/passphrase"
chmod 600 "$TMP/passphrase"
printf '[test]\ntype = local\n' > "$TMP/rclone.conf"

export HEDGII_CONFIG_FILE="$TMP/config.json"
export HEDGII_LOG_FILE="$TMP/hedgii.log"
export HEDGII_LOCK_FILE="$TMP/hedgii.lock"

# write_config <format> <remote> [extra jq filter]
write_config() {
    jq -n --arg s1 "$SRC1" --arg s2 "$SRC2" --arg tmp "$TMP" --arg fmt "$1" --arg remote "$2" '{
        backup_sources: [
            {source: $s1, destination: "first",  description: "First source"},
            {source: $s2, destination: "second", description: "Second source", exclude: ["local.only"]}
        ],
        custom_commands: [
            {command: "echo dump-data; echo noisy-warning >&2", description: "Fake dump",
             output_file: "databases/dump.sql", timeout: 10, continue_on_error: false}
        ],
        settings: {
            staging_dir: ($tmp + "/staging"), backup_dir: ($tmp + "/backups"),
            encrypt_passphrase_file: ($tmp + "/passphrase"), compression_format: $fmt,
            sync_method: "rclone", rclone_remote: $remote, rclone_config: ($tmp + "/rclone.conf")
        },
        exclusions: ["*.skipme", "node_modules"]
    } | '"${3:-.}" > "$HEDGII_CONFIG_FILE"
}

hedgii() { bash "$ROOT/hedgii.sh" "$@" >>"$TMP/run.out" 2>&1; }
newest_archive() { find "$BACKUPS" -maxdepth 1 -name "hedgii_backup_*.$1.gpg" -printf '%T@ %p\n' | sort -rn | head -1 | cut -d' ' -f2-; }

roundtrip() { # <format> <extension> [jq filter] [label]
    local fmt="${4:-$1}" ext="$2" out="$TMP/restore-${4:-$1}" archive
    write_config "$1" "test:$REMOTE/" "${3:-.}"
    check "$fmt: curl exits 0" hedgii curl
    archive=$(newest_archive "$ext")
    check "$fmt: archive created" test -n "$archive"
    check "$fmt: archive uploaded" test -f "$REMOTE/$(basename "$archive")"
    check "$fmt: archive is not world-readable" test "$(stat -c %a "$archive")" = 600
    check "$fmt: decrypt.sh restores without a Hedgii config" \
        env HEDGII_CONFIG_FILE=/nonexistent bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$archive" "$out"
    check "$fmt: first source restored" diff -r "$SRC1/nested" "$out/first/nested"
    check "$fmt: global exclusions applied" test ! -e "$out/first/ignored.skipme" -a ! -e "$out/first/node_modules"
    check "$fmt: per-source exclusion applied" test ! -e "$out/second/local.only" -a -f "$out/second/second.txt"
    check "$fmt: dump contains stdout only" test "$(cat "$out/databases/dump.sql")" = "dump-data"
    check "$fmt: staging removed after run" test -z "$(find "$TMP" -maxdepth 1 -name 'staging.*' -print -quit)"
    check "$fmt: verify passes" hedgii verify --local --archive "$(basename "$archive")"
}

roundtrip zip zip
roundtrip tar.gz tar.gz
# staging_mode "direct": sources are archived in place, never copied to staging
ln -s nested/first.txt "$SRC1/link-to-first"
# Hard link: tar stores its second name as an "h" entry, verify must count it (#31)
ln "$SRC1/nested/first.txt" "$SRC1/nested/hardlink.txt"
roundtrip zip zip '.settings.staging_mode = "direct"' direct-zip
roundtrip tar.gz tar.gz '.settings.staging_mode = "direct"' direct-tar
# age mode (#35): same round trips, restored with the private key and nothing else. The server side
# (config) only knows the public keys. Failure cases are in tests/age.sh.
age-keygen -pq > "$TMP/age-main.key" 2>/dev/null
age-keygen -pq > "$TMP/age-spare.key" 2>/dev/null
{ echo "# main key, then spare key"; age-keygen -y "$TMP/age-main.key"; age-keygen -y "$TMP/age-spare.key"; } > "$TMP/recipients.txt"
AGE_SETTINGS='.settings.encryption = "age" | .settings.age_recipients_file = ($tmp + "/recipients.txt") | del(.settings.encrypt_passphrase_file)'
newest_age_archive() { find "$BACKUPS" -maxdepth 1 -name "hedgii_backup_*.$1.age" -printf '%T@ %p\n' | sort -rn | head -1 | cut -d' ' -f2-; }
roundtrip_age() { # <format> <staging mode>
    local label="age $2 $1" out="$TMP/restore-age-$2-$1" archive
    write_config "$1" "test:$REMOTE/" "$AGE_SETTINGS | .settings.staging_mode = \"$2\""
    check "$label: curl exits 0" hedgii curl
    archive=$(newest_age_archive "$1")
    check "$label: archive created" test -n "$archive"
    check "$label: same archive uploaded" cmp -s "$archive" "$REMOTE/$(basename "$archive")"
    check "$label: archive is not world-readable" test "$(stat -c %a "$archive")" = 600
    check "$label: decrypt.sh restores with the private key, without a Hedgii config" \
        bash "$ROOT/scripts/decrypt.sh" --identity "$TMP/age-main.key" "$archive" "$out"
    check "$label: first source restored" diff -r "$SRC1/nested" "$out/first/nested"
    check "$label: exclusions applied" test ! -e "$out/first/ignored.skipme" -a ! -e "$out/first/node_modules" -a ! -e "$out/second/local.only"
    check "$label: second source restored" cmp -s "$SRC2/second.txt" "$out/second/second.txt"
    check "$label: dump contains stdout only" test "$(cat "$out/databases/dump.sql")" = "dump-data"
    check "$label: the spare key restores too" \
        bash "$ROOT/scripts/decrypt.sh" --identity="$TMP/age-spare.key" "$archive" "$out-spare"
    check "$label: both keys restore the same content" diff -r "$out" "$out-spare"
    check "$label: staging removed after run" test -z "$(find "$TMP" -maxdepth 1 -name 'staging.*' -print -quit)"
    check "$label: verify passes on the server, without a key" hedgii verify --remote --archive "$(basename "$archive")"
    check "$label: full verify passes with the private key" hedgii verify --remote --identity "$TMP/age-main.key" --archive "$(basename "$archive")"
}
for mode in copy direct; do for fmt in zip tar.gz; do roundtrip_age "$fmt" "$mode"; done; done
rm -f "$BACKUPS"/hedgii_backup_*.age "$BACKUPS"/hedgii_backup_*.age.uploaded "$REMOTE"/hedgii_backup_*.age   # the counts below are about .gpg archives
check "direct-tar: internal symlink kept as a symlink" test -L "$TMP/restore-direct-tar/first/link-to-first"
check "direct mode: report counts the source files" grep -q '^Total files: 5$' "$TMP/restore-direct-tar/hedgii_backup_report.txt"
check "direct-tar: hard link stored as a link entry" bash -c 'gpg --batch -q --passphrase-file "$1" -d "$2" | tar -tvzf - | grep -q "^h.*hardlink.txt"' _ "$TMP/passphrase" "$(newest_archive tar.gz)"
check "direct-tar: hard link restored" test "$(stat -c %i "$TMP/restore-direct-tar/first/nested/hardlink.txt")" = "$(stat -c %i "$TMP/restore-direct-tar/first/nested/first.txt")"
rm -f "$SRC1/link-to-first" "$SRC1/nested/hardlink.txt"

# Direct mode with non-ASCII, spaces, backslash escapes and newlines in names; sockets skipped (#30)
INTL="$SRC2/intl"
mkdir -p "$INTL"
names=("logo_carré.png" "über.txt" "日本.txt" "with space.txt" 'back\#123slash.txt')
for n in "${names[@]}"; do echo "$n" > "$INTL/$n"; done
nl_name=$'new\nline.txt'
echo "newline" > "$INTL/$nl_name"
# rsync escapes some bytes of UTF-8 names (É, œ, 日...), which leaves invalid UTF-8 in its list: in a
# UTF-8 locale, these files, and everything in directories with such a name, used to be left out
# without a word
echo "accent" > "$INTL/École.txt"; mkdir -p "$SRC2/École"; echo "inside" > "$SRC2/École/inside.txt"
names+=("École.txt" "../École/inside.txt")
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$INTL/app.sock"
for fmt in tar.gz zip; do
    write_config "$fmt" "test:$REMOTE/" '.settings.staging_mode = "direct"'
    : > "$HEDGII_LOG_FILE"
    rc=0; LANG=C.UTF-8 LC_ALL='' hedgii curl || rc=$?
    check "direct $fmt, special names: curl exits 0 (got $rc)" test "$rc" -eq 0
    archive=$(newest_archive "$fmt")
    out="$TMP/restore-intl-$fmt"
    bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$archive" "$out" >>"$TMP/run.out" 2>&1
    for n in "${names[@]}"; do
        check "direct $fmt: '$n' restored" test -f "$out/second/intl/$n"
    done
    check "direct $fmt, special names: verify finds every file" hedgii verify --local --archive "$(basename "$archive")"
    check "direct $fmt: sockets skipped without tar/zip warnings" bash -c '! grep -qi "socket" "$1"' _ "$HEDGII_LOG_FILE"
done
check "direct tar.gz: name with a newline restored" test -f "$TMP/restore-intl-tar.gz/second/intl/$nl_name"
check "direct zip: name with a newline reported as skipped" grep -q "with a newline or a carriage return skipped" "$TMP/run.out"
# A name in another encoding must not make verify fail on a good archive
mkdir -p "$TMP/latin1"; echo "latin1" > "$TMP/latin1/"$'caf\xe9.txt'
for fmt in tar.gz zip; do
    write_config "$fmt" "test:$REMOTE/" '.backup_sources = [{source: ($tmp + "/latin1"), destination: "latin1", description: "Latin-1 name"}]'
    hedgii curl || ko "backup with a latin1 name ($fmt)"
    check "$fmt, latin1 name in a UTF-8 locale: verify passes" env LANG=C.UTF-8 LC_ALL= bash "$ROOT/hedgii.sh" verify --local
done
rm -rf "$INTL" "$SRC2/École"

# verify streams tar.gz (no extra disk), needs the decrypted copy for zip and the download for
# remote, and checks that space before starting (#31)
write_config tar.gz "test:$REMOTE/" '.settings.min_free_space_ratio = 1e18'
check "verify --local tar.gz needs no free space" hedgii verify --local --archive "$(basename "$(newest_archive tar.gz)")"
rc=0; hedgii verify --local --archive "$(basename "$(newest_archive zip)")" || rc=$?
check "verify --local zip without free space exits 7 (got $rc)" test "$rc" -eq 7
downloads_before=$(grep -c 'Downloading' "$HEDGII_LOG_FILE" || true)
rc=0; hedgii verify --remote || rc=$?
check "verify --remote without free space exits 7 (got $rc)" test "$rc" -eq 7
check "verify --remote without free space downloads nothing" test "$(grep -c 'Downloading' "$HEDGII_LOG_FILE" || true)" -eq "$downloads_before"
check "verify space error names the sizes" grep -q "Not enough free space for verify.*need .*available" "$TMP/run.out"

# The failing side of the archive | gpg pipeline is named (#30)
mkdir -p "$TMP/fakebin"
printf '#!/bin/sh\nexit 2\n' > "$TMP/fakebin/tar"
chmod +x "$TMP/fakebin/tar"
write_config tar.gz "test:$REMOTE/"
rc=0; PATH="$TMP/fakebin:$PATH" bash "$ROOT/hedgii.sh" curl >>"$TMP/run.out" 2>&1 || rc=$?
check "tar failure exits 3 (got $rc)" test "$rc" -eq 3
check "tar failure reported as a tar failure" grep -q "Archive creation failed (tar exit code 2)" "$TMP/run.out"
write_config tar.gz "test:$REMOTE/" '.settings.encrypt_passphrase_file = "/nonexistent/passphrase"'
rc=0; hedgii curl || rc=$?
check "gpg failure exits 3 (got $rc)" test "$rc" -eq 3
check "gpg failure reported as a gpg failure" grep -q "Encryption failed (gpg exit code 2)" "$TMP/run.out"

# A file that vanishes while the backup runs is left out with a WARN: the run still succeeds (#32)
mkdir -p "$TMP/vanishbin"
for fmt in tar.gz zip; do
    archiver=${fmt%.gz}
    rm -f "$TMP/vanishbin/"*
    echo "rotated soon" > "$SRC1/nested/rotated.log"
    # Removes the file after the dry run listed it, right before the real archiver reads it
    printf '#!/bin/sh\nrm -f "%s"\nexec "%s" "$@"\n' "$SRC1/nested/rotated.log" "$(command -v "$archiver")" > "$TMP/vanishbin/$archiver"
    # tar translates its messages: hide the ones Hedgii would not understand, as on a French server
    [[ "$archiver" == tar ]] && sed -i '1a [ "$LC_ALL" = C ] || exec 2>/dev/null' "$TMP/vanishbin/tar"
    chmod +x "$TMP/vanishbin/$archiver"
    write_config "$fmt" "test:$REMOTE/" '.settings.staging_mode = "direct"'
    : > "$HEDGII_LOG_FILE"
    rc=0; PATH="$TMP/vanishbin:$PATH" bash "$ROOT/hedgii.sh" curl >>"$TMP/run.out" 2>&1 || rc=$?
    archive=$(newest_archive "$fmt")
    check "direct $fmt, vanished file: curl exits 0 (got $rc)" test "$rc" -eq 0
    check "direct $fmt, vanished file: archive uploaded" test -f "$REMOTE/$(basename "$archive")"
    check "direct $fmt, vanished file: WARN with the count" grep -q '\[WARN\] 1 file(s) vanished or unreadable while archiving' "$HEDGII_LOG_FILE"
    check "direct $fmt, vanished file: no ERROR" bash -c '! grep -q "\[ERROR\]" "$1"' _ "$HEDGII_LOG_FILE"
    check "direct $fmt, vanished file: verify passes with a warning" hedgii verify --local --archive "$(basename "$archive")"
done
rm -f "$TMP/vanishbin/"*

# Copy mode: rsync exit 24 ("some files vanished") is a WARN, other rsync errors stay errors
printf '#!/bin/sh\ncase " $* " in *" --dry-run "*) exec "%s" "$@" ;; esac\n"%s" "$@" || exit $?\necho "file has vanished: \\"/srv/app/cache/x.tmp\\"" >&2\nexit 24\n' \
    "$(command -v rsync)" "$(command -v rsync)" > "$TMP/vanishbin/rsync"
chmod +x "$TMP/vanishbin/rsync"
write_config tar.gz "test:$REMOTE/"
: > "$HEDGII_LOG_FILE"
rc=0; PATH="$TMP/vanishbin:$PATH" bash "$ROOT/hedgii.sh" curl >>"$TMP/run.out" 2>&1 || rc=$?
check "copy, vanished file: curl exits 0 (got $rc)" test "$rc" -eq 0
check "copy, vanished file: archive uploaded" test -f "$REMOTE/$(basename "$(newest_archive tar.gz)")"
check "copy, vanished file: WARN with the count" grep -q '\[WARN\]   1 file(s) vanished during the copy' "$HEDGII_LOG_FILE"
check "copy, vanished file: source not reported as failed" bash -c '! grep -q "Copy failed" "$1"' _ "$HEDGII_LOG_FILE"
rm -rf "$TMP/vanishbin"

# Unreadable file in direct mode: left out and counted in the WARN, not silently dropped.
# Root reads everything, so this only runs unprivileged (as in CI).
if [[ $EUID -ne 0 ]]; then
    echo "secret" > "$SRC1/nested/locked.txt"
    chmod 000 "$SRC1/nested/locked.txt"
    write_config tar.gz "test:$REMOTE/" '.settings.staging_mode = "direct"'
    : > "$HEDGII_LOG_FILE"
    rc=0; hedgii curl || rc=$?
    check "direct, unreadable file: sent but incomplete, exits 8 (got $rc)" test "$rc" -eq 8
    check "direct, unreadable file: WARN with the count" grep -q '\[WARN\] 1 file(s) vanished or unreadable while archiving' "$HEDGII_LOG_FILE"
    check "direct, unreadable file: tar's message is in the log" grep -q 'locked.txt: .*Cannot open: Permission denied' "$HEDGII_LOG_FILE"
    rm -f "$SRC1/nested/locked.txt"
fi

# Not enough free space: stops before copying anything, with sizes in the message
write_config tar.gz "test:$REMOTE/" '.settings.min_free_space_ratio = 1e18'
before=$(find "$BACKUPS" -name 'hedgii_backup_*.gpg' | wc -l)
runs_before=$(grep -c 'Executing: Fake dump' "$HEDGII_LOG_FILE")
rc=0; hedgii curl || rc=$?
check "full disk exits 7 (got $rc)" test "$rc" -eq 7
check "full disk message has needed and available sizes" grep -q "Not enough free space.*need .*available" "$TMP/run.out"
check "full disk: no copy and no archive" test "$(find "$BACKUPS" -name 'hedgii_backup_*.gpg' | wc -l)" -eq "$before" -a -z "$(find "$TMP" -maxdepth 1 -name 'staging.*' -print -quit)"
check "full disk: stopped before the custom commands" test "$(grep -c 'Executing: Fake dump' "$HEDGII_LOG_FILE")" -eq "$runs_before"

# Upload failure: exit code 4, archive kept locally and flagged as not uploaded
write_config tar.gz "missing:$REMOTE/"
rc=0; hedgii curl || rc=$?
check "upload failure exits 4 (got $rc)" test "$rc" -eq 4
check "failed archive has no .uploaded marker" test ! -f "$(newest_archive tar.gz).uploaded"

# Collection failure: blocking custom command fails → exit 2
write_config tar.gz "test:$REMOTE/" '.custom_commands[0].command = "exit 3"'
rc=0; hedgii curl || rc=$?
check "blocking custom command failure exits 2 (got $rc)" test "$rc" -eq 2

# Empty .sql dump fails by default (require_output)
write_config tar.gz "test:$REMOTE/" '.custom_commands[0].command = "true"'
rc=0; hedgii curl || rc=$?
check "empty .sql dump is rejected (got $rc)" test "$rc" -eq 2

# Concurrent run: lock held → exit 5
write_config tar.gz "test:$REMOTE/"
rc=0
( exec 9>"$HEDGII_LOCK_FILE"; flock 9; rc=0; bash "$ROOT/hedgii.sh" curl >>"$TMP/run.out" 2>&1 || rc=$?; exit "$rc" ) || rc=$?
check "concurrent run exits 5 (got $rc)" test "$rc" -eq 5

# Retention: keep the 2 newest uploaded archives, never touch the non-uploaded one
write_config tar.gz "test:$REMOTE/" '.retention = {local_keep_last: 2, local_keep_days: 0}'
for _ in 1 2 3; do sleep 1; hedgii curl || ko "retention run"; done
uploaded=$(find "$BACKUPS" -name 'hedgii_backup_*.gpg.uploaded' | wc -l)
total=$(find "$BACKUPS" -name 'hedgii_backup_*.gpg' | wc -l)
check "retention keeps 2 uploaded archives (got $uploaded)" test "$uploaded" -eq 2
check "retention keeps the non-uploaded archive (got $total total)" test "$total" -eq 3

# A destination inside another source, through one of its symbolic links, or with "..": the data used to
# be missing from the archive, without a word, and to be written into the live files
LIVE="$TMP/live"; mkdir -p "$LIVE/site/api" "$LIVE/elsewhere" "$LIVE/photos" "$LIVE/api" "$LIVE/media"
echo index > "$LIVE/site/index.html"; echo old > "$LIVE/site/api/old.txt"; echo api > "$LIVE/api/new.txt"
echo media > "$LIVE/media/clip.txt"; echo single > "$LIVE/single.conf"
ln -s "$LIVE/elsewhere" "$LIVE/site/uploads"; ln -s ../elsewhere "$LIVE/site/media"
for i in 1 2 3; do echo "photo $i" > "$LIVE/photos/$i.jpg"; done
live_state() { (cd "$LIVE" && find . | sort && find . -type f -exec sha256sum {} + | sort); }
live_state > "$TMP/live.before"
for mode in copy direct; do for fmt in tar.gz zip; do
    label="$mode $fmt, destination inside another source"
    write_config "$fmt" "test:$REMOTE/" ".settings.staging_mode = \"$mode\" | .backup_sources = [
        {source: \"$LIVE/site\", destination: \"web\", description: \"Site\"},
        {source: \"$LIVE/photos\", destination: \"web/uploads\", description: \"Photos\"},
        {source: \"$LIVE/media\", destination: \"web/media\", description: \"Media\"},
        {source: \"$LIVE/api\", destination: \"web/api\", description: \"API\"},
        {source: \"$LIVE/single.conf\", destination: \"../outside.conf\", description: \"One file\"}]
        | .custom_commands[0].output_file = \"../dump.sql\""
    : > "$HEDGII_LOG_FILE"
    hedgii curl || ko "$label: first run"
    sleep 1; rc=0; hedgii curl || rc=$?   # the first one used to leave links in the live files
    check "$label: curl exits 0 (got $rc)" test "$rc" -eq 0
    out="$TMP/restore-inside-$mode-$fmt"
    rc=0; bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$(newest_archive "$fmt")" "$out" >>"$TMP/run.out" 2>&1 || rc=$?
    check "$label: restored (got $rc)" test "$rc" -eq 0
    check "$label: every photo is there" test "$(find "$out" -name '[123].jpg' | wc -l)" -eq 3
    check "$label: the nested directory is there" test "$(find "$out" -name new.txt | wc -l)" -eq 1 -a "$(find "$out" -name old.txt | wc -l)" -eq 1
    check "$label: the one behind a relative link too" test "$(find "$out" -name clip.txt | wc -l)" -eq 1
    check "$label: \"..\" destinations are there" test "$(find "$out" -name single.conf -o -name dump.sql | wc -l)" -eq 2
    check "$label: live files untouched" diff "$TMP/live.before" <(live_state)
    check "$label: nothing written next to staging" test ! -e "$TMP/outside.conf" -a ! -e "$TMP/dump.sql"
    check "$label: ERROR says where the photos are" grep -q "\[ERROR\].*web/uploads.*hedgii_relocated" "$HEDGII_LOG_FILE"
    check "$label: the report too" grep -q "$LIVE/photos.*hedgii_relocated" "$out/hedgii_backup_report.txt"
    check "$label: verify passes" hedgii verify --local
done; done
# In direct mode, a destination already taken by a command can't be a link to the source
write_config tar.gz "test:$REMOTE/" ".settings.staging_mode = \"direct\" | .custom_commands[0].output_file = \"first/extra.txt\""
sleep 1; hedgii curl || ko "direct, destination taken by a command"
bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$(newest_archive tar.gz)" "$TMP/restore-taken" >>"$TMP/run.out" 2>&1
check "direct, destination taken by a command: the source is in the archive" test "$(find "$TMP/restore-taken" -name first.txt | wc -l)" -eq 1 -a -f "$TMP/restore-taken/first/extra.txt"
rm -rf "$LIVE"

# A destination with a trailing slash is the same directory
for mode in copy direct; do
    write_config tar.gz "test:$REMOTE/" ".settings.staging_mode = \"$mode\" | .backup_sources[0].destination = \"first/\""
    sleep 1; hedgii curl || ko "$mode, trailing slash"
    bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$(newest_archive tar.gz)" "$TMP/restore-slash-$mode" >>"$TMP/run.out" 2>&1
    check "$mode, destination with a trailing slash: in the archive, at its place" test -f "$TMP/restore-slash-$mode/first/nested/first.txt"
    write_config tar.gz "test:$REMOTE/" ".settings.staging_mode = \"$mode\" | .backup_sources[0].destination = \"-first\""
    sleep 1; hedgii curl || ko "$mode, leading dash"
    bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$(newest_archive tar.gz)" "$TMP/restore-dash-$mode" >>"$TMP/run.out" 2>&1
    check "$mode, destination that looks like an option: in the archive, at its place" test -f "$TMP/restore-dash-$mode/-first/nested/first.txt"
done

# Single files with a trailing slash: the directory they go to, not their new name
mkdir "$TMP/confs"; for i in 1 2 3; do echo "conf $i" > "$TMP/confs/$i.conf"; done
for mode in copy direct; do
    write_config tar.gz "test:$REMOTE/" ".settings.staging_mode = \"$mode\" | .backup_sources = [range(1; 4) | {source: \"$TMP/confs/\\(.).conf\", destination: \"configs/\", description: \"File\"}]"
    sleep 1; hedgii curl || ko "$mode, several files to one directory"
    bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$(newest_archive tar.gz)" "$TMP/restore-files-$mode" >>"$TMP/run.out" 2>&1
    check "$mode, several files to one directory: all there, with their names" diff -r "$TMP/confs" "$TMP/restore-files-$mode/configs"
done

# Two files of the same name to one directory: both are kept
mkdir -p "$TMP/same/a" "$TMP/same/b"; echo one > "$TMP/same/a/app.env"; echo two > "$TMP/same/b/app.env"
for mode in copy direct; do
    write_config tar.gz "test:$REMOTE/" ".settings.staging_mode = \"$mode\" | .backup_sources = [(\"a\", \"b\") | {source: \"$TMP/same/\\(.)/app.env\", destination: \"env/\", description: \"File\"}]"
    sleep 1; : > "$TMP/run.out"; hedgii curl || ko "$mode, two files of the same name to one directory"
    bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$(newest_archive tar.gz)" "$TMP/restore-same-$mode" >>"$TMP/run.out" 2>&1
    check "$mode, two files of the same name to one directory: both restored" test "$(find "$TMP/restore-same-$mode" -name app.env -exec cat {} + | sort | tr '\n' ' ')" = "one two "
    check "$mode, two files of the same name to one directory: ERROR" grep -q 'ERROR.*app.env.*hedgii_relocated' "$TMP/run.out"
done

# A file sent to the directory of another source, which has a link of that name: production is not written to
mkdir "$TMP/site"; ln -s "$TMP/live.conf" "$TMP/site/app.conf"; mkdir "$TMP/other"; echo other > "$TMP/other/app.conf"
for mode in copy direct; do
    write_config tar.gz "test:$REMOTE/" ".settings.staging_mode = \"$mode\" | .backup_sources = [{source: \"$TMP/site\", destination: \"site\", description: \"Site\"}, {source: \"$TMP/other/app.conf\", destination: \"site\", description: \"File\"}]"
    sleep 1; echo production > "$TMP/live.conf"; hedgii curl || ko "$mode, file sent to the directory of another source"
    bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$(newest_archive tar.gz)" "$TMP/restore-site-$mode" >>"$TMP/run.out" 2>&1
    check "$mode, file sent to the directory of another source: production untouched" test "$(cat "$TMP/live.conf")" = production
    check "$mode, file sent to the directory of another source: restored" grep -rqx other "$TMP/restore-site-$mode"
done

# No usable temporary directory when archiving: a failure, not an empty archive
printf '#!/bin/sh\n[ $# -eq 0 ] || case "$*" in "-p "*) ;; *) exec "%s" "$@" ;; esac\n[ -e "%s/collected" ] && { echo "mktemp: No space left on device" >&2; exit 1; }\nexec "%s" "$@"\n' "$(command -v mktemp)" "$TMP" "$(command -v mktemp)" > "$TMP/fakebin/mktemp"
printf '#!/bin/sh\ntouch "%s/collected"; exec "%s" "$@"\n' "$TMP" "$(command -v du)" > "$TMP/fakebin/du"; mv "$TMP/fakebin/tar" "$TMP/fake-tar"; chmod +x "$TMP/fakebin/"*
for fmt in tar.gz zip; do
    rm -f "$TMP/collected"; write_config "$fmt" "test:$REMOTE/"; before=$(newest_archive "$fmt"); sleep 1
    rc=0; PATH="$TMP/fakebin:$PATH" bash "$ROOT/hedgii.sh" curl >>"$TMP/run.out" 2>&1 || rc=$?
    check "$fmt, no temporary directory left: exits 3, no archive (got $rc)" test "$rc" -eq 3 -a "$(newest_archive "$fmt")" = "$before"
done
rm -f "$TMP/fakebin/mktemp" "$TMP/fakebin/du"; mv "$TMP/fake-tar" "$TMP/fakebin/tar"

# Direct mode keeps its file lists next to staging, in a shared directory: nobody else can prepare them
mkdir "$TMP/shared"; chmod 1777 "$TMP/shared"
write_config tar.gz "test:$REMOTE/" ".settings.staging_mode = \"direct\" | .settings.staging_dir = \"$TMP/shared/st\" | .custom_commands[0].command = \"stat -c '%a %n' $TMP/shared/st.*; echo x\" | .custom_commands[0].output_file = \"modes.txt\""
sleep 1; hedgii curl || ko "direct, shared staging parent"
bash "$ROOT/scripts/decrypt.sh" --passphrase-file "$TMP/passphrase" "$(newest_archive tar.gz)" "$TMP/restore-shared" >>"$TMP/run.out" 2>&1
check "direct: the directory of the lists is private, and there before any command runs" bash -c 'grep -q "\.lists$" "$1" && ! grep -qv "^700 \|^x$" "$1"' _ "$TMP/restore-shared/modes.txt"

# Direct mode with a full staging disk: the file lists are cut short. Never a success with files missing.
SUDO=""; [[ $EUID -eq 0 ]] || SUDO="sudo -n"
mkdir -p "$TMP/small" "$TMP/many"; (cd "$TMP/many" && seq -f 'a-quite-long-file-name-to-fill-the-list-%05.0f.txt' 6000 | xargs touch)
if $SUDO mount -t tmpfs -o size=2m,mode=777 tmpfs "$TMP/small" 2>/dev/null; then
    SMALL="$TMP/small"
    for fmt in tar.gz zip; do for size in 8 60 250 400 500 700 900 1300; do
        $SUDO mount -o "remount,size=${size}k" "$SMALL"
        write_config "$fmt" "test:$REMOTE/" ".settings.staging_mode = \"direct\" | .settings.min_free_space_ratio = 0 | .settings.staging_dir = \"$SMALL/st\" | .custom_commands = [] | .backup_sources = [{source: \"$TMP/many\", destination: \"many\", description: \"Many files\"}]"
        : > "$HEDGII_LOG_FILE"; before=$(newest_archive "$fmt"); sleep 1
        rc=0; TMPDIR="$SMALL" hedgii curl || rc=$?
        archive=$(newest_archive "$fmt"); files=none
        if [[ "$archive" != "$before" ]]; then
            gpg --batch -q --passphrase-file "$TMP/passphrase" -d "$archive" > "$TMP/plain"
            files=$( (if [[ "$fmt" == zip ]]; then unzip -Z1 "$TMP/plain"; else tar -tzf "$TMP/plain"; fi) 2>/dev/null | grep -c 'long-file-name') || true
        fi
        check "direct $fmt, ${size}k of staging: complete, or a failure (code $rc, $files files)" bash -c '[[ "$2" == 6000 || ( "$1" -ne 0 && "$2" == none ) ]]' _ "$rc" "$files"
    done; done
    $SUDO umount "$SMALL"; SMALL=""
else
    [[ -z "${CI:-}" ]] || ko "full staging disk: can't mount a tmpfs"
    echo "skip - full staging disk (needs root or passwordless sudo)"
fi
rm -rf "$TMP/many"

# Remote retention stays in its folder: the ones below may belong to other servers
mkdir -p "$REMOTE/other-server/deep"
for f in "$REMOTE" "$REMOTE/other-server" "$REMOTE/other-server/deep"; do
    echo old > "$f/hedgii_backup_20200101_000000.tar.gz.gpg"; touch -d '2020-01-01' "$f/hedgii_backup_20200101_000000.tar.gz.gpg"
done
write_config tar.gz "test:$REMOTE/" '.retention = {local_keep_last: 9, local_keep_days: 9, remote_keep_days: 30}'
check "prune with remote_keep_days exits 0" hedgii prune
check "remote retention deletes the old archive of its own folder" test ! -e "$REMOTE/hedgii_backup_20200101_000000.tar.gz.gpg"
check "remote retention leaves the archives of the subfolders" test -e "$REMOTE/other-server/hedgii_backup_20200101_000000.tar.gz.gpg" -a -e "$REMOTE/other-server/deep/hedgii_backup_20200101_000000.tar.gz.gpg"
write_config tar.gz "test:$REMOTE/"

# verify: healthy archive passes, truncated archive fails
check "verify --local passes on a healthy archive" hedgii verify --local
latest=$(newest_archive tar.gz)
head -c 200 "$latest" > "$BACKUPS/hedgii_backup_99999999_999999.tar.gz.gpg"
rc=0; hedgii verify --local --archive hedgii_backup_99999999_999999.tar.gz.gpg || rc=$?
check "verify fails on a truncated archive (got $rc)" test "$rc" -ne 0
rm -f "$BACKUPS/hedgii_backup_99999999_999999.tar.gz.gpg"
check "verify --remote passes" hedgii verify --remote
check "verify removes its temp dir" test -z "$(find "$TMP" -maxdepth 1 -name 'staging.verify.*' -print -quit)"

# Markers: an unmarked archive that exists on the remote gets marked on the next run
latest=$(newest_archive tar.gz)
rm -f "$latest.uploaded"
hedgii curl || ko "reconcile run"
check "unmarked archive found on remote is re-marked" test -f "$latest.uploaded"

# Notifications: fake webhook + ping endpoint on localhost
PORT=$((20000 + RANDOM % 20000))
python3 - "$PORT" "$TMP/http.log" <<'PY' &
import http.server, sys
log = open(sys.argv[2], "a", buffering=1)
class H(http.server.BaseHTTPRequestHandler):
    def _ok(self):
        n = int(self.headers.get("Content-Length") or 0)
        log.write(self.command + " " + self.path + " " + self.rfile.read(n).decode(errors="replace").replace("\n", " ") + "\n")
        self.send_response(204); self.end_headers()
    do_GET = do_POST = do_HEAD = _ok
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
HTTP_PID=$!
for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/ready" && break; sleep 0.1; done
notif='.notifications = {on: ["failure", "warning", "success"], discord_webhook: "http://127.0.0.1:'"$PORT"'/discord", ping_url: "http://127.0.0.1:'"$PORT"'/ping"}'
write_config tar.gz "test:$REMOTE/" "$notif"
: > "$TMP/http.log"
: > "$HEDGII_LOG_FILE"   # one log per run in production; the warning level reads it
hedgii curl || ko "notified backup run"
check "ping /start sent" grep -q "/ping/start" "$TMP/http.log"
check "success ping sent" grep -q "/ping " "$TMP/http.log"
check "run with a leftover unsent archive is reported as a warning" grep -q "POST /discord .*backup warning.*Archive never uploaded" "$TMP/http.log"
write_config tar.gz "test:$REMOTE/" "$notif | .backup_sources[1].source = \"$TMP/unmounted\""
: > "$TMP/http.log"; : > "$HEDGII_LOG_FILE"
rc=0; hedgii curl || rc=$?
check "run with a missing source exits 8 (got $rc)" test "$rc" -eq 8
check "run with a missing source: failure ping" grep -q "/ping/fail" "$TMP/http.log"
check "run with a missing source is reported as a warning that names it" grep -q "POST /discord .*backup warning.*Exit code: 8.*$TMP/unmounted" "$TMP/http.log"
write_config tar.gz "missing:$REMOTE/" "$notif"
: > "$TMP/http.log"
hedgii curl || true
check "failure ping sent" grep -q "/ping/fail" "$TMP/http.log"
check "failure message has exit code 4" grep -q "POST /discord .*backup failure.*Exit code: 4" "$TMP/http.log"
write_config tar.gz "test:$REMOTE/" "$notif"
check "test-notify succeeds" hedgii test-notify

if [[ $fail -ne 0 ]]; then
    echo "---- hedgii output ----"; tail -n 80 "$TMP/run.out"
fi
exit $fail
