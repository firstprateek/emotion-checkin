#!/bin/sh
# Deploy the app to ~/apps/checkin, (re)start its launchd service and make sure Tailscale Serve
# :8443 proxies to it. Data lives in ~/apps/checkin-data. It never runs from the checkout itself:
# macOS blocks background services from reading ~/Documents, and the checkout may live there.
#
# Safe build: dependencies are installed and the tests run in a staging copy (~/apps/checkin-staging).
# Only when they pass is the staging copy synced to the live ~/apps/checkin and the service restarted.
set -eu
SRC="$(cd "$(dirname "$0")/.." && pwd)"
STAGE="$HOME/apps/checkin-staging"
DEST="$HOME/apps/checkin"
DATA="$HOME/apps/checkin-data"
PLIST="$HOME/Library/LaunchAgents/local.checkin.server.plist"
SERVE_PORT=8443
APP_PORT=8790

die() { echo "deploy: $*" >&2; exit 1; }

for tool in node npm rsync curl; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found"
done
[ -x /opt/homebrew/bin/node ] || die "/opt/homebrew/bin/node not found (the launch agent runs it)"
if command -v tailscale >/dev/null 2>&1; then
  TAILSCALE="$(command -v tailscale)"
elif [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
  TAILSCALE=/Applications/Tailscale.app/Contents/MacOS/Tailscale
else
  die "tailscale CLI not found"
fi

# 1. Stage: copy the source, install dependencies from the lockfile, run the tests.
mkdir -p "$STAGE" "$DEST" "$DATA" "$HOME/Library/LaunchAgents"
rsync -a --delete --exclude .git --exclude node_modules --exclude data --exclude '*.html.bak' \
  "$SRC/package.json" "$SRC/package-lock.json" "$SRC/server" "$SRC/public" "$SRC/test" "$STAGE/"
(cd "$STAGE" && npm ci --no-audit --no-fund --loglevel=error && npm test >/dev/null) \
  || die "install or tests failed in $STAGE; live app not touched"

# 2. Go live: sync the tested copy (without the tests) to ~/apps/checkin.
rsync -a --delete --exclude test "$STAGE/package.json" "$STAGE/package-lock.json" \
  "$STAGE/server" "$STAGE/public" "$STAGE/node_modules" "$DEST/"

# The app's origin, used as the VAPID contact URL. Override with VAPID_SUBJECT=...
if [ -z "${VAPID_SUBJECT:-}" ]; then
  DNS="$("$TAILSCALE" status --json | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>process.stdout.write(JSON.parse(s).Self.DNSName.replace(/\.$/,"")))')"
  [ -n "$DNS" ] || die "could not read the tailnet name; set VAPID_SUBJECT"
  VAPID_SUBJECT="https://$DNS:$SERVE_PORT"
fi
sed -e "s#__HOME__#$HOME#g" -e "s#__VAPID_SUBJECT__#$VAPID_SUBJECT#g" \
  "$SRC/deploy/local.checkin.server.plist" > "$PLIST"
launchctl bootout "gui/$(id -u)/local.checkin.server" 2>/dev/null || true
# bootout returns before the old service is fully gone, so bootstrap can fail at first; retry.
for i in 1 2 3 4 5; do
  launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null && break
  [ "$i" = 5 ] && die "launchctl bootstrap failed"
  sleep 1
done

# 3. Tailscale Serve: tailnet-only HTTPS on :8443 -> the local server. Never take over a port
# that already points somewhere else.
SERVE_STATUS="$("$TAILSCALE" serve status 2>&1 || true)"
if printf '%s\n' "$SERVE_STATUS" | grep -qE "https://[^[:space:]]+:$SERVE_PORT([[:space:]]|\$)"; then
  if printf '%s\n' "$SERVE_STATUS" | awk -v p="$SERVE_PORT" -v t="http://127.0.0.1:$APP_PORT" '
    index($0, "https://") == 1 { in_block = ($0 ~ (":" p "([ ]|$)")) ; next }
    in_block && index($0, t) { ok = 1 }
    END { exit(ok ? 0 : 1) }
  '; then
    echo "Tailscale Serve :$SERVE_PORT already active."
  else
    die "Tailscale Serve :$SERVE_PORT is bound to another target; check 'tailscale serve status'"
  fi
else
  "$TAILSCALE" serve --bg --https=$SERVE_PORT "http://127.0.0.1:$APP_PORT" >/dev/null \
    || die "tailscale serve failed"
  echo "Tailscale Serve :$SERVE_PORT -> 127.0.0.1:$APP_PORT set up."
fi

for i in 1 2 3 4 5 6 7 8 9 10; do
  if curl -fsS "http://127.0.0.1:$APP_PORT/api/health" >/dev/null 2>&1; then
    echo "Server is up. Open https://<this Mac's tailnet name>:$SERVE_PORT on the phone."
    exit 0
  fi
  sleep 1
done
die "server did not answer; see ~/Library/Logs/checkin-server.log"
