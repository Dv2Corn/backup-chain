#!/bin/sh
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/backup-chain-test.XXXXXX")
trap 'rm -rf "$TMP"' 0
trap 'exit 1' HUP INT TERM
mkdir -p "$TMP/bin" "$TMP/remote" "$TMP/local" "$TMP/nas"
export TEST_ROOT="$TMP"

cat > "$TMP/bin/age" <<'EOF'
#!/bin/sh
set -eu
if [ "${1:-}" = -R ]; then shift; [ -r "$1" ]; shift; [ "$1" = -o ]; out=$2; input=$3; cp "$input" "$out"
elif [ "${1:-}" = -d ]; then shift; [ "$1" = -i ]; shift 2; cat "$1"
else echo 'bad age arguments' >&2; exit 2; fi
EOF
cat > "$TMP/bin/rsync" <<'EOF'
#!/bin/sh
set -eu
src= dst=
for item do src=${dst:-$item}; dst=$item; done
case $src in *:*) path=${src#*:}; path=${path#*/}; cp "$REMOTE_DIR/$path" "$dst";; esac
case $dst in *:*) cp "$src" "$TEST_ROOT/nas/$(basename "$src")";; esac
EOF
cat > "$TMP/bin/ssh" <<'EOF'
#!/bin/sh
set -eu
shift
case $1 in
  "cat '$REMOTE_DIR/latest'") cat "$REMOTE_DIR/latest";;
  *) echo "unexpected ssh command: $1" >&2; exit 2;;
esac
EOF
cat > "$TMP/bin/pg_dump" <<'EOF'
#!/bin/sh
printf 'CREATE TABLE sample (id integer);\n'
EOF
cat > "$TMP/bin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$TEST_ROOT/alerts"
EOF
chmod +x "$TMP/bin/age" "$TMP/bin/rsync" "$TMP/bin/ssh" "$TMP/bin/pg_dump" "$TMP/bin/curl"
export PATH="$TMP/bin:$PATH" REMOTE_DIR="$TMP/remote"
printf 'test recipient\n' > "$TMP/recipients"
cat > "$TMP/make.conf" <<EOF
OUT_DIR=$TMP/remote
RECIPIENTS=$TMP/recipients
PG_DSN=postgres://unused
KEEP_DAYS=1
EOF

BC_CONFIG="$TMP/make.conf" "$ROOT/server/backup-chain-make"
set -- "$TMP"/remote/*.tar.gz.age
[ -f "$1" ] || { echo 'encrypted archive missing' >&2; exit 1; }
if grep -R 'CREATE TABLE sample' "$TMP/remote"; then echo 'plaintext found in OUT_DIR' >&2; exit 1; fi
grep -Eq '^[0-9]{8}T[0-9]{6}Z\.tar\.gz\.age [0-9a-f]{64}$' "$TMP/remote/latest"

# Rotation removes old archives while preserving the newest.
touch -t 202001010000 "$TMP/remote/old.tar.gz.age"
BC_CONFIG="$TMP/make.conf" "$ROOT/server/backup-chain-make"
[ ! -e "$TMP/remote/old.tar.gz.age" ] || { echo 'rotation failed' >&2; exit 1; }

# Pull verifies the exact latest hash and replicates it locally and to NAS.
name=$(awk '{print $1}' "$TMP/remote/latest")
hash=$(awk '{print $2}' "$TMP/remote/latest")
cat > "$TMP/pull.conf" <<EOF
SERVER=fake
REMOTE_DIR=$TMP/remote
LOCAL_DIR=$TMP/local
NAS_PATH=$TMP/nas
MAX_AGE_HOURS=1
KEEP_DAYS=2
EOF
REMOTE_EPOCH=$(date +%s); export REMOTE_EPOCH
BC_CONFIG="$TMP/pull.conf" "$ROOT/pull/backup-chain-pull"
[ -f "$TMP/local/$name" ] && [ -f "$TMP/nas/$name" ]
touch -t 202001010000 "$TMP/local/old.tar.gz.age"
BC_CONFIG="$TMP/pull.conf" "$ROOT/pull/backup-chain-pull"
[ ! -e "$TMP/local/old.tar.gz.age" ] || { echo 'local rotation failed' >&2; exit 1; }

# A modified latest digest is rejected before a local copy is installed.
printf '%s %064d\n' "$name" 0 > "$TMP/remote/latest"
if BC_CONFIG="$TMP/pull.conf" "$ROOT/pull/backup-chain-pull" 2>/dev/null; then echo 'sha256 mismatch was accepted' >&2; exit 1; fi

# Old backups trigger configured alert delivery.
printf '%s %s\n' "$name" "$hash" > "$TMP/remote/latest"
REMOTE_EPOCH=1; export REMOTE_EPOCH
cat > "$TMP/alert.sh" <<EOF
#!/bin/sh
printf '%s\\n' "\$1" >> "$TMP/alerts"
EOF
chmod +x "$TMP/alert.sh"
echo "ALERT_CMD=$TMP/alert.sh" >> "$TMP/pull.conf"
BC_CONFIG="$TMP/pull.conf" "$ROOT/pull/backup-chain-pull"
[ -s "$TMP/alerts" ] || { echo 'stale backup did not alert' >&2; exit 1; }

# Unknown configuration keys are rejected before any backup is created.
printf 'OUT_DIR=%s\nRECIPIENTS=%s\nPG_DSN=x\nSURPRISE=yes\n' "$TMP/remote" "$TMP/recipients" > "$TMP/bad.conf"
if BC_CONFIG="$TMP/bad.conf" "$ROOT/server/backup-chain-make" 2>/dev/null; then echo 'unknown config key was accepted' >&2; exit 1; fi

printf '%s\n' 'backup-chain tests passed'
