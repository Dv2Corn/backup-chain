#!/bin/sh
# Offline tests. Real age and tar; ssh, rsync, pg_dump and curl are fakes on PATH.
# Needs: age, age-keygen, sha256sum or shasum. Run: sh tests/run.sh
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/backup-chain-test.XXXXXX")
trap 'rm -rf "$TMP"' 0
trap 'exit 1' HUP INT TERM
mkdir -p "$TMP/bin" "$TMP/remote" "$TMP/local" "$TMP/nas"
export TEST_ROOT="$TMP"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
command -v age >/dev/null && command -v age-keygen >/dev/null || fail 'install age to run the tests'

# "host:/path" means the local /path; the server is this machine.
cat > "$TMP/bin/rsync" <<'EOF'
#!/bin/sh
set -eu
last=; args=
for a do case $a in -*) ;; ssh|ssh\ *) ;; *) args="$args $last"; last=$a;; esac; done
for src in $args; do cp "${src#*:}" "${last#*:}"; done
EOF
cat > "$TMP/bin/ssh" <<'EOF'
#!/bin/sh
set -eu
[ -e "$TEST_ROOT/server-down" ] && { echo 'ssh: connect: refused' >&2; exit 255; }
printf '%s\n' "$*" >> "$TEST_ROOT/ssh-args"
while [ "$1" = -o ]; do shift 2; done
shift; sh -c "$1"
EOF
printf '#!/bin/sh\nprintf "CREATE TABLE secret_sample (id integer);\\n"\n' > "$TMP/bin/pg_dump"
cat > "$TMP/bin/curl" <<'EOF'
#!/bin/sh
cat > "$TEST_ROOT/curl-config"; printf '%s\n' "$*" >> "$TEST_ROOT/telegram"
EOF
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"

age-keygen -o "$TMP/key.txt" 2>/dev/null
age-keygen -y "$TMP/key.txt" > "$TMP/recipients"
printf 'OUT_DIR=%s\nRECIPIENTS=%s\nPG_DSN=postgres://unused\nKEEP_DAYS=1\n' "$TMP/remote" "$TMP/recipients" > "$TMP/make.conf"

# 1. The server makes an encrypted archive: no plaintext lands in OUT_DIR, and the key opens it.
BC_CONFIG="$TMP/make.conf" "$ROOT/server/backup-chain-make"
name=$(awk '{print $1}' "$TMP/remote/latest"); hash=$(awk '{print $2}' "$TMP/remote/latest")
[ -f "$TMP/remote/$name" ] || fail 'encrypted archive missing'
age -d -i "$TMP/key.txt" "$TMP/remote/$name" | tar -xzO payload/postgresql.sql | grep -q secret_sample || fail 'archive does not decrypt to the dump'
for f in "$TMP"/remote/*; do if gzip -dc "$f" 2>/dev/null | grep -q secret_sample; then fail "plaintext in $f"; fi; done
"$ROOT/restore/backup-chain-verify" "$TMP/remote/$name" "$TMP/key.txt" >/dev/null || fail 'verify rejected a good backup'

# 2. Rotation removes old archives and keeps the newest.
touch -t 202001010000 "$TMP/remote/20200101T000000Z.tar.gz.age"
sleep 1; BC_CONFIG="$TMP/make.conf" "$ROOT/server/backup-chain-make"
[ ! -e "$TMP/remote/20200101T000000Z.tar.gz.age" ] || fail 'server rotation'
name=$(awk '{print $1}' "$TMP/remote/latest"); hash=$(awk '{print $2}' "$TMP/remote/latest")

# 3. Pull copies the exact latest backup locally and to the NAS, with no alert.
printf 'SERVER=fake\nREMOTE_DIR=%s\nLOCAL_DIR=%s\nNAS_PATH=%s\nMAX_AGE_HOURS=1\nKEEP_DAYS=2\nALERT_CMD=%s\n' \
  "$TMP/remote" "$TMP/local" "$TMP/nas" "printf '%s\\n' >> $TMP/alerts" > "$TMP/pull.conf"
BC_CONFIG="$TMP/pull.conf" "$ROOT/pull/backup-chain-pull" 2>/dev/null
cmp -s "$TMP/remote/$name" "$TMP/local/$name" && cmp -s "$TMP/remote/$name" "$TMP/nas/$name" || fail 'pull copies differ'
[ ! -e "$TMP/alerts" ] || fail 'alert on a fresh backup'

# 4. A tampered hash is refused and alerts.
printf '%s %064d\n' "$name" 0 > "$TMP/remote/latest"
if BC_CONFIG="$TMP/pull.conf" "$ROOT/pull/backup-chain-pull" 2>/dev/null; then fail 'sha256 mismatch accepted'; fi
grep -q 'sha256 mismatch' "$TMP/alerts" || fail 'no alert on sha256 mismatch'

# 5. An old backup alerts with the message text.
old=20200101T000000Z.tar.gz.age
cp "$TMP/remote/$name" "$TMP/remote/$old"
printf '%s %s\n' "$old" "$hash" > "$TMP/remote/latest"
BC_CONFIG="$TMP/pull.conf" "$ROOT/pull/backup-chain-pull" 2>/dev/null
grep -q 'latest backup is [0-9]*h old (limit 1h)' "$TMP/alerts" || fail 'no stale-backup alert'

# 6. Server down: the pull alerts instead of failing silently.
: > "$TMP/server-down"
if BC_CONFIG="$TMP/pull.conf" "$ROOT/pull/backup-chain-pull" 2>/dev/null; then fail 'pull succeeded with the server down'; fi
grep -q 'cannot read remote latest' "$TMP/alerts" || fail 'no alert when the server is down'

# 7. Telegram: the token goes through curl's stdin config, never the command line.
BC_TELEGRAM_TOKEN=SECRET123 BC_TELEGRAM_CHAT=42 BC_CONFIG="$TMP/pull.conf" "$ROOT/pull/backup-chain-pull" 2>/dev/null || :
grep -q 'chat_id=42' "$TMP/telegram" || fail 'no Telegram alert'
! grep -q SECRET123 "$TMP/telegram" || fail 'token on the curl command line'
grep -q SECRET123 "$TMP/curl-config" || fail 'token not passed to curl'
rm -f "$TMP/server-down"

# 7b. Telegram alerts even when the config itself cannot be read.
: > "$TMP/telegram"
BC_TELEGRAM_TOKEN=SECRET123 BC_TELEGRAM_CHAT=43 BC_CONFIG="$TMP/missing.conf" "$ROOT/pull/backup-chain-pull" 2>/dev/null && fail 'pull succeeded without a config'
grep -q 'chat_id=43' "$TMP/telegram" && grep -q 'cannot read config' "$TMP/telegram" || fail 'no Telegram alert for a missing config'

# 8. Unknown and duplicate config keys are refused before any work.
printf 'OUT_DIR=%s\nRECIPIENTS=%s\nPG_DSN=x\nSURPRISE=yes\n' "$TMP/remote" "$TMP/recipients" > "$TMP/bad.conf"
if BC_CONFIG="$TMP/bad.conf" "$ROOT/server/backup-chain-make" 2>/dev/null; then fail 'unknown key accepted'; fi
printf 'OUT_DIR=%s\nOUT_DIR=/tmp\nRECIPIENTS=%s\nPG_DSN=x\n' "$TMP/remote" "$TMP/recipients" > "$TMP/bad.conf"
if BC_CONFIG="$TMP/bad.conf" "$ROOT/server/backup-chain-make" 2>/dev/null; then fail 'duplicate key accepted'; fi

grep -q 'ConnectTimeout=' "$TEST_ROOT/ssh-args" || fail 'pull must give ssh a connect timeout'
printf '%s\n' 'backup-chain tests passed'
