#!/usr/bin/env bash
# Build the website (npm run build:site) and serve dist/, the files the Worker deploys.
# Usage: .claude/skills/verify/scripts/web.sh <up|doctor|down> [port]
set -euo pipefail
ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
RUN="$ROOT/.verify/run"; mkdir -p "$RUN"
PORT=${2:-4174}   # 4173 belongs to `npm run test:visual`; keep them apart
URL="http://127.0.0.1:$PORT"
# A saved PID can outlive its process and be reused, so check the command too.
alive() {
  [[ -f "$RUN/web.pid" ]] || return 1
  [[ "$(ps -p "$(cat "$RUN/web.pid")" -o command= 2>/dev/null)" == *http.server*"$ROOT/dist"* ]]
}

case "${1:-}" in
up)
  if ! alive && curl -fs -o /dev/null "$URL/"; then echo "port $PORT is taken by something we did not start; pass another port" >&2; exit 1; fi
  [[ -d "$ROOT/node_modules/@tailwindcss" ]] || { echo "missing packages; run: npm ci" >&2; exit 1; }
  (cd "$ROOT" && npm run --silent build:site) > "$RUN/web-build.log" 2>&1 || { echo "site build failed; see $RUN/web-build.log" >&2; exit 1; }
  # The running server reads dist/ on each request, so it serves the new build.
  if alive; then echo "rebuilt; still serving $(cat "$RUN/web.url") (pid $(cat "$RUN/web.pid"))"; exit 0; fi
  python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$ROOT/dist" > "$RUN/web.log" 2>&1 &
  echo $! > "$RUN/web.pid"; echo "$URL" > "$RUN/web.url"
  # One evidence folder for all drives of this server, shared with a running verify app.
  kill -0 "$(cat "$RUN/app.pid" 2>/dev/null)" 2>/dev/null || date +%Y%m%d-%H%M%S > "$RUN/run_id"
  for _ in $(seq 1 40); do
    if curl -fs "$URL/catalog.json" | python3 -c 'import json,sys; assert len(json.load(sys.stdin))>0' 2>/dev/null; then
      echo "ready: $URL (pid $(cat "$RUN/web.pid"))"; exit 0
    fi
    sleep 0.25
  done
  echo "server did not serve catalog.json; see $RUN/web.log" >&2; exit 1
  ;;
doctor)
  alive || { echo "FAIL not running; run: web.sh up"; exit 1; }
  url=$(cat "$RUN/web.url")
  newer=$(cd "$ROOT" && find website Resources/catalog.json -newer dist/index.html -type f | head -3)
  [[ -z "$newer" ]] || { echo "FAIL stale build, newer sources: $newer (run web.sh up)"; exit 1; }
  code=$(curl -s -o /dev/null -w '%{http_code}' "$url/")
  n=$(curl -fs "$url/catalog.json" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')
  [[ "$code" == 200 ]] && echo "ok   $url/ -> 200, catalog.json has $n entries, pid $(cat "$RUN/web.pid")" || { echo "FAIL $url/ -> $code"; exit 1; }
  ;;
down)
  if alive; then kill "$(cat "$RUN/web.pid")"; echo "stopped web server"; fi
  rm -f "$RUN/web.pid" "$RUN/web.url"
  ;;
*) sed -n '2,3p' "$0"; exit 1 ;;
esac
