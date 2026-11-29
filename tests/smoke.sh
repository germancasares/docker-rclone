#!/bin/bash
# Smoke test of a built image with local folders only (no cloud remote):
# a sync, an empty source, the run lock, the health check, and CRON_ABORT during the boot sync.
# Usage: tests/smoke.sh <image>
set -euo pipefail

IMAGE=$1
WORK=$(mktemp -d)
PORT=8099
NAME=rclone-smoke
HC=http://127.0.0.1:$PORT
HC_PID=

cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  [ -n "$HC_PID" ] && kill "$HC_PID" 2>/dev/null || true
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*"
  [ -f "$WORK/pings" ] && { echo "--- pings"; cat "$WORK/pings"; }
  docker logs "$NAME" 2>&1 | tail -30 || true
  exit 1
}

# wait_for <seconds> <command…>: retry once a second until the command succeeds.
wait_for() {
  local seconds=$1
  shift
  for _ in $(seq "$seconds"); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

mkdir -p "$WORK/config/rclone" "$WORK/src" "$WORK/empty"
: >"$WORK/config/rclone/rclone.conf"
echo hello >"$WORK/src/a.txt"
head -c 3000000 /dev/urandom >"$WORK/src/big.bin"
chmod -R 777 "$WORK"

# A fake healthchecks.io that records the path of each request.
python3 - "$PORT" "$WORK/pings" <<'EOF' &
import http.server
import sys

port, out = int(sys.argv[1]), sys.argv[2]


class Handler(http.server.BaseHTTPRequestHandler):
    def hit(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        with open(out, "a") as f:
            f.write(self.path + "\n")
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"OK")

    do_GET = do_POST = hit

    def log_message(self, *args):
        pass


http.server.HTTPServer(("127.0.0.1", port), Handler).serve_forever()
EOF
HC_PID=$!
touch "$WORK/pings"
wait_for 10 python3 -c "import urllib.request; urllib.request.urlopen('$HC/ready')" || fail "fake healthchecks did not start"

run_once() {
  docker run --rm --network host -v "$WORK/config:/config" -v "$WORK:/w" -e UID=1001 -e GID=1001 "$@" "$IMAGE"
}

echo "== 1. a single sync copies the files and reports start and success"
run_once -e SYNC_SRC=/w/src -e SYNC_DEST=/w/dest1 -e CHECK_URL="$HC/ok" | tee "$WORK/out1"
[ -f "$WORK/dest1/a.txt" ] && [ -f "$WORK/dest1/big.bin" ] || fail "files were not synced"
[ "$(stat -c %u "$WORK/dest1/a.txt")" = 1001 ] || fail "the sync did not run as UID 1001"
grep -qx "/ok/start" "$WORK/pings" && grep -qx "/ok" "$WORK/pings" || fail "start or success ping missing"

echo "== 1b. with OUTPUT_LOG and HC_LOG, the rclone log goes to the file and to the container log"
mkdir -p "$WORK/logs" && chmod 777 "$WORK/logs"
run_once -v "$WORK/logs:/logs" -e SYNC_SRC=/w/src -e SYNC_DEST=/w/dest1b -e SYNC_OPTS=-v -e OUTPUT_LOG=1 -e HC_LOG=1 \
  -e PRE_LOG_NAME=smoke_ -e CHECK_URL="$HC/log" | tee "$WORK/out1b"
log=$(ls "$WORK"/logs/smoke_*.txt) || fail "no log file was written"
grep -q "a.txt: Copied (new)" "$log" || fail "the log file has no rclone output"
grep -q "a.txt: Copied (new)" "$WORK/out1b" || fail "the container log has no rclone output"
grep -q "finished with return code: 0" "$WORK/out1b" || fail "the sync did not succeed"
grep -qx "/log" "$WORK/pings" || fail "success ping missing"
[ "$(stat -c %u "$log")" = 1001 ] || fail "the log file is not owned by UID 1001"

echo "== 2. an empty source is skipped and reported as a failure"
run_once -e SYNC_SRC=/w/empty -e SYNC_DEST=/w/dest1 -e CHECK_URL="$HC/empty" | tee "$WORK/out2"
grep -q "Source directory is empty" "$WORK/out2" || fail "the empty source was not detected"
[ -f "$WORK/dest1/a.txt" ] || fail "an empty source deleted the destination"
grep -qx "/empty/fail" "$WORK/pings" || fail "the empty source was not reported as a failure"

echo "== 3. a slow boot sync: health check, run lock, CRON_ABORT, then cron keeps running"
docker run -d --name "$NAME" --network host -v "$WORK/config:/config" -v "$WORK:/w" \
  -e UID=1001 -e GID=1001 -e SYNC_SRC=/w/src -e SYNC_DEST=/w/dest3 -e SYNC_OPTS="-v --bwlimit 20k" \
  -v "$WORK/logs:/logs" -e OUTPUT_LOG=1 -e HC_LOG=1 -e PRE_LOG_NAME=slow_ \
  -e CRON="0 0 1 1 *" -e FORCE_SYNC=1 -e CHECK_URL="$HC/slow" "$IMAGE" >/dev/null
wait_for 30 docker exec "$NAME" test -f /tmp/sync.pid || fail "the boot sync did not start"
docker exec "$NAME" /healthcheck.sh || fail "unhealthy during the boot sync"
docker exec -u 1001 "$NAME" /sync.sh | tee "$WORK/out3"
grep -q "previous run is still going" "$WORK/out3" || fail "a second sync was not blocked by the lock"
docker exec "$NAME" /sync-abort.sh
wait_for 30 grep -qx "/slow/fail" "$WORK/pings" || fail "the abort was not reported as a failure"
docker logs "$NAME" 2>&1 | grep -q "Stop requested" || fail "sync.sh did not handle the stop"
wait_for 30 docker exec "$NAME" pgrep -x crond || fail "crond did not start after the aborted boot sync"
[ "$(docker inspect -f '{{.State.Running}}' "$NAME")" = true ] || fail "the container exited after the abort"
docker exec "$NAME" /healthcheck.sh || fail "unhealthy while crond runs"
docker exec "$NAME" test ! -f /tmp/sync.pid || fail "sync.pid was left behind"
docker exec "$NAME" pgrep -x rclone >/dev/null && fail "rclone still runs after the abort"
docker exec "$NAME" pgrep -x tee >/dev/null && fail "tee still runs after the abort"
ls "$WORK"/logs/slow_*.txt >/dev/null || fail "the aborted sync wrote no log file"

echo "== 4. VERIFY_CRON: check and cryptcheck pass on a fresh backup and fail on a damaged one"
docker rm -f "$NAME" >/dev/null
# A crypt remote over a local folder, like a crypt remote over a cloud one.
pass=$(docker run --rm --entrypoint rclone "$IMAGE" obscure smoke-password)
cat >"$WORK/config/rclone/rclone.conf" <<CONF
[enc]
type = crypt
remote = /w/encdest
password = $pass
CONF
echo '*.tmp' >"$WORK/config/rclone/exclude.txt"
echo skip >"$WORK/src/skip.tmp"
docker run -d --name "$NAME" --network host -v "$WORK/config:/config" -v "$WORK:/w" -v "$WORK/logs:/logs" \
  -e UID=1001 -e GID=1001 -e SYNC_SRC=/w/src -e SYNC_DEST=enc:/Music \
  -e SYNC_OPTS="--exclude-from /config/rclone/exclude.txt --delete-excluded --max-delete 500 -v" \
  -e CRON="0 0 1 1 *" -e FORCE_SYNC=1 -e VERIFY_CRON=@monthly -e VERIFY_CMD=cryptcheck \
  -e VERIFY_CHECK_URL="$HC/verify" -e OUTPUT_LOG=1 -e PRE_LOG_NAME=enc_ "$IMAGE" >/dev/null
wait_for 30 docker exec "$NAME" pgrep -x crond || fail "crond did not start"
docker exec "$NAME" crontab -l | tee "$WORK/crontab"
grep -qF "0 0 1 * * su sync-u1001 -c '/sync.sh verify' >>/proc/1/fd/1 2>&1" "$WORK/crontab" || fail "the verify is not scheduled"
grep -qF "0 0 1 1 * su sync-u1001 -c /sync.sh >>/proc/1/fd/1 2>&1" "$WORK/crontab" || fail "the sync is not scheduled"
docker exec "$NAME" sh -c 'echo cron-output-marker >>/proc/1/fd/1'
wait_for 10 sh -c "docker logs $NAME 2>&1 | grep -q cron-output-marker" || fail "cron output does not reach the container log"
docker exec "$NAME" test ! -e /tmp/sync.log || fail "/tmp/sync.log is still created"

docker exec -u 1001 "$NAME" /sync.sh verify | tee "$WORK/out4a" || true
grep -q "cryptcheck finished with return code: 0" "$WORK/out4a" || fail "cryptcheck failed on a fresh backup"
grep -qx "/verify" "$WORK/pings" || fail "verify success ping missing"
ls "$WORK"/logs/enc_verify_*.txt >/dev/null || fail "the verify wrote no log file"

# Damage one encrypted file: same size, so only the hash comparison can catch it.
docker exec -u 1001 "$NAME" sh -c 'f=$(find /w/encdest -type f -size +1000k | head -n 1) &&
  printf X | dd of="$f" bs=1 seek=100000 conv=notrunc 2>/dev/null' || fail "could not damage an encrypted file"
docker exec -u 1001 "$NAME" /sync.sh verify | tee "$WORK/out4b" || true
grep -q "cryptcheck finished with return code: 1" "$WORK/out4b" || fail "cryptcheck did not catch the damaged file"
grep -qx "/verify/fail" "$WORK/pings" || fail "the failed verify was not reported"

echo "== 5. VERIFY_CMD=check on a plain destination"
docker rm -f "$NAME" >/dev/null
docker run -d --name "$NAME" --network host -v "$WORK/config:/config" -v "$WORK:/w" \
  -e UID=1001 -e GID=1001 -e SYNC_SRC=/w/src -e SYNC_DEST=/w/dest5 -e CRON="0 0 1 1 *" -e FORCE_SYNC=1 \
  -e VERIFY_CRON="0 10 1 * *" -e VERIFY_CHECK_URL="$HC/plain" "$IMAGE" >/dev/null
wait_for 30 docker exec "$NAME" pgrep -x crond || fail "crond did not start"
docker exec -u 1001 "$NAME" /sync.sh verify | tee "$WORK/out5a"
grep -q "check finished with return code: 0" "$WORK/out5a" || fail "check failed on a fresh backup"
docker exec -u 1001 "$NAME" sh -c 'echo changed >/w/dest5/a.txt'
docker exec -u 1001 "$NAME" /sync.sh verify | tee "$WORK/out5b" || true
grep -q "check finished with return code: 1" "$WORK/out5b" || fail "check did not catch the changed file"
grep -qx "/plain/fail" "$WORK/pings" || fail "the failed check was not reported"

echo "== 6. an unsupported VERIFY_CMD stops the container"
docker run --rm -v "$WORK/config:/config" -e SYNC_SRC=/w/src -e SYNC_DEST=/w/x -e CRON=@daily \
  -e VERIFY_CRON=@monthly -e VERIFY_CMD=bogus "$IMAGE" >"$WORK/out6" 2>&1 && fail "VERIFY_CMD=bogus was accepted" || true
grep -q "VERIFY_CMD 'bogus' is not supported" "$WORK/out6" || fail "no message for an unsupported VERIFY_CMD"

echo "== all smoke tests passed"
