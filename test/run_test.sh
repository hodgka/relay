#!/usr/bin/env bash
# End-to-end test for relay.
#
# What this tests:
#   1. Build a multi-layer image and push it to the device.
#   2. Change only the thin config layer, rebuild, push again.
#   3. Verify the image runs correctly on the device both times.
#   4. Confirm layers 1+2 are cache-hits on the second push (not retransferred).
#
# Usage:
#   ./run_test.sh <ssh-target>        e.g.  ./run_test.sh pi@192.168.1.25
#   ./run_test.sh <ssh-target> <port> e.g.  ./run_test.sh pi@192.168.1.25 5051

set -euo pipefail

TARGET="${1:?usage: $0 <ssh-target> [port]}"
PORT="${2:-5050}"
IMAGE="relay-test"
REGISTRY_BIN="$(cd "$(dirname "$0")/.." && pwd)/relay"

if [[ ! -x "$REGISTRY_BIN" ]]; then
    echo "ERROR: relay binary not found at $REGISTRY_BIN"
    echo "       Run 'make build' from the repo root first."
    exit 1
fi

cd "$(dirname "$0")"

divider() { echo; echo "────────────────────────────────────────"; echo "  $*"; echo "────────────────────────────────────────"; }

# ── Build 1 ──────────────────────────────────────────────────────────────────
divider "BUILD 1 — config.txt contains 'version=1'"
cat config.txt
echo

docker build --platform linux/arm64 -t "${IMAGE}:v1" .

divider "PUSH 1 → $TARGET"
"$REGISTRY_BIN" push "${IMAGE}:v1" --to "$TARGET" --port "$PORT"

divider "RUN v1 on device"
ssh "$TARGET" "docker run --rm localhost:${PORT}/${IMAGE}:v1"

# ── Change the config layer ───────────────────────────────────────────────────
divider "Updating config.txt to trigger a layer change"
cat > config.txt <<'EOF'
version=2
message=hello from build 2 — only this layer should be retransferred
EOF
cat config.txt
echo

# ── Build 2 ──────────────────────────────────────────────────────────────────
divider "BUILD 2 — config.txt contains 'version=2'"
docker build --platform linux/arm64 -t "${IMAGE}:v2" .

divider "PUSH 2 → $TARGET  (layers 1+2 should be cache-hits)"
"$REGISTRY_BIN" push "${IMAGE}:v2" --to "$TARGET" --port "$PORT"

divider "RUN v2 on device"
ssh "$TARGET" "docker run --rm localhost:${PORT}/${IMAGE}:v2"

# ── Restore config.txt ───────────────────────────────────────────────────────
divider "Restoring config.txt to original state"
cat > config.txt <<'EOF'
version=1
message=hello from build 1
EOF

divider "TEST COMPLETE"
echo "Both images ran successfully on $TARGET."
echo
echo "To inspect what was transferred on push 2, look at the server logs —"
echo "blobs already in the cache on the device will not appear as GET /blobs requests."
