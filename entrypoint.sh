#!/bin/sh
# CDP / Docker entrypoint.
# PROFILE selects which scenario scripts to run.

set -eu

echo "run_id: ${RUN_ID:-local} in ${ENVIRONMENT:-unset}"

if [ -n "${CDP_HTTP_PROXY:-}" ]; then
  export HTTP_PROXY="$CDP_HTTP_PROXY"
  export HTTPS_PROXY="${CDP_HTTPS_PROXY:-$CDP_HTTP_PROXY}"
  export NO_PROXY=".cdp-int.defra.cloud"
fi

if [ -z "${PROFILE:-}" ]; then
  echo "PROFILE is not set. Set PROFILE=external-api, beta-2, nfr-cap-10, bulk-upload, e2e, client-sync, or all"
  exit 1
fi

PROFILE=$(echo "$PROFILE" | tr '[:upper:]' '[:lower:]')

EXTERNAL_API_SCRIPTS="
scenarios/external-api/create/baseline.js
scenarios/external-api/create/load.js
scenarios/external-api/create/spike.js
scenarios/external-api/create/stress.js
scenarios/external-api/update/baseline.js
scenarios/external-api/update/load.js
scenarios/external-api/update/spike.js
scenarios/external-api/update/stress.js
"
NFR_CAP_10_SCRIPTS="scenarios/nfr-cap-10/load.js"
BULK_UPLOAD_SCRIPTS="
scenarios/bulk-upload/create/baseline.js
scenarios/bulk-upload/create/load.js
scenarios/bulk-upload/create/spike.js
scenarios/bulk-upload/create/stress.js
scenarios/bulk-upload/update/baseline.js
scenarios/bulk-upload/update/load.js
scenarios/bulk-upload/update/spike.js
scenarios/bulk-upload/update/stress.js
"
E2E_SCRIPTS="scenarios/e2e/perf.js"
BETA_2_SCRIPTS="
scenarios/beta-2/with-delivery-id/baseline.js
scenarios/beta-2/without-delivery-id/baseline.js
"
CLIENT_SYNC_SCRIPTS="
scenarios/client-sync/baseline.js
scenarios/client-sync/load.js
scenarios/client-sync/spike.js
scenarios/client-sync/stress.js
"

case "$PROFILE" in
  external-api)
    SCRIPTS="$EXTERNAL_API_SCRIPTS"
    ;;
  nfr-cap-10)
    SCRIPTS="$NFR_CAP_10_SCRIPTS"
    ;;
  bulk-upload)
    SCRIPTS="$BULK_UPLOAD_SCRIPTS"
    ;;
  e2e)
    SCRIPTS="$E2E_SCRIPTS"
    ;;
  beta-2)
    SCRIPTS="$BETA_2_SCRIPTS"
    ;;
  client-sync)
    SCRIPTS="$CLIENT_SYNC_SCRIPTS"
    ;;
  all)
    # Sequential run of every scenario across all profiles
    SCRIPTS="$EXTERNAL_API_SCRIPTS
$NFR_CAP_10_SCRIPTS
$BULK_UPLOAD_SCRIPTS
$E2E_SCRIPTS
$BETA_2_SCRIPTS
$CLIENT_SYNC_SCRIPTS
"
    ;;
  *)
    echo "Unknown PROFILE: $PROFILE (supported: external-api, beta-2, nfr-cap-10, bulk-upload, e2e, client-sync, all)"
    exit 1
    ;;
esac

mkdir -p /reports
rm -f /reports/metrics.json /reports/index.html /reports/*.html /reports/metrics-*.json /reports/suite-status.txt

SUITE_EXIT=0
: > /reports/metrics.json
: > /reports/suite-status.txt

# k6 built-in HTML report with graphs (export-only, no live UI)
export K6_WEB_DASHBOARD=true
export K6_WEB_DASHBOARD_PORT=-1
export K6_WEB_DASHBOARD_PERIOD="${K6_WEB_DASHBOARD_PERIOD:-1s}"

SCRIPT_COUNT=0
for _ in $SCRIPTS; do
  SCRIPT_COUNT=$((SCRIPT_COUNT + 1))
done

echo "Running profile: $PROFILE ($SCRIPT_COUNT scenario(s))"

# dwt-client-sync takes STS tokens, which last at most 15 minutes, so a
# background loop keeps a current one and serves it on localhost, where each
# VU re-reads it every CLIENT_SYNC_STS_TOKEN_MAX_AGE_SECONDS (60 by default).
# One STS call per refresh, however many VUs. Refreshing every 5 minutes, and
# retrying every 30 seconds after a failure, leaves room for several failures
# before a token runs out. Without CLIENT_SYNC_STS_AUDIENCE, the client-sync
# scenarios use basic auth.
STS_TOKEN_SECONDS="${CLIENT_SYNC_STS_TOKEN_SECONDS:-899}"
STS_REFRESH_SECONDS="${CLIENT_SYNC_STS_REFRESH_SECONDS:-300}"
STS_RETRY_SECONDS=30
STS_TOKEN_PORT=8099
STS_TOKEN_DIR=""
STS_PIDS=""

fetch_sts_token() {
  token=$(aws sts get-web-identity-token \
    --region "${AWS_REGION:-eu-west-2}" \
    --cli-connect-timeout 10 \
    --cli-read-timeout 10 \
    --audience "$CLIENT_SYNC_STS_AUDIENCE" \
    --signing-algorithm RS256 \
    --duration-seconds "$STS_TOKEN_SECONDS" \
    --query WebIdentityToken \
    --output text) || return 1
  case "$token" in "" | None) return 1 ;; esac
  # Written then renamed, so a VU never reads half a token
  printf '%s' "$token" > "$STS_TOKEN_DIR/token.tmp"
  mv "$STS_TOKEN_DIR/token.tmp" "$STS_TOKEN_DIR/token"
}

start_sts_token_server() {
  STS_TOKEN_DIR=$(mktemp -d)
  fetch_sts_token || return 1
  (
    wait_seconds="$STS_REFRESH_SECONDS"
    while sleep "$wait_seconds"; do
      if fetch_sts_token; then
        echo "$(date -u +%H:%M:%S) Refreshed the STS token for dwt-client-sync"
        wait_seconds="$STS_REFRESH_SECONDS"
      else
        echo "$(date -u +%H:%M:%S) Failed to refresh the STS token for dwt-client-sync, still serving the previous one, retrying in ${STS_RETRY_SECONDS}s"
        wait_seconds="$STS_RETRY_SECONDS"
      fi
    done
  ) &
  STS_PIDS="$!"
  python3 -m http.server "$STS_TOKEN_PORT" --bind 127.0.0.1 --directory "$STS_TOKEN_DIR" > /dev/null 2>&1 &
  STS_PIDS="$STS_PIDS $!"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if wget -Y off -q -O /dev/null "http://127.0.0.1:${STS_TOKEN_PORT}/token"; then
      export CLIENT_SYNC_STS_TOKEN_URL="http://127.0.0.1:${STS_TOKEN_PORT}/token"
      return 0
    fi
    sleep 1
  done
  return 1
}

stop_sts_token_server() {
  [ -n "$STS_PIDS" ] && kill $STS_PIDS 2> /dev/null || true
}
trap stop_sts_token_server EXIT

case "$SCRIPTS" in
  *scenarios/client-sync/*)
    if [ -n "${CLIENT_SYNC_STS_AUDIENCE:-}" ] && ! start_sts_token_server; then
      echo "Failed to get an STS token for dwt-client-sync"
      stop_sts_token_server
      CLIENT_SYNC_SCRIPTS_FAILED=true
    fi
    ;;
esac

for script in $SCRIPTS; do
  name=$(echo "$script" | sed 's|^scenarios/||; s|/|-|g; s|\.js$||')
  metrics_file="/reports/metrics-${name}.json"
  report_file="/reports/${name}.html"

  echo ""
  echo "========================================"
  echo "Running: $script"
  echo "HTML report: $report_file"
  echo "========================================"

  export K6_WEB_DASHBOARD_EXPORT="$report_file"

  case "$script" in
    scenarios/client-sync/*)
      if [ "${CLIENT_SYNC_SCRIPTS_FAILED:-}" = true ]; then
        echo "FAILED|${name}|" | tee -a /reports/suite-status.txt
        SUITE_EXIT=1
        continue
      fi
      ;;
  esac

  set +e
  k6 run --out "json=${metrics_file}" "$script"
  k6_exit=$?
  set -e

  if [ -f "$metrics_file" ]; then
    cat "$metrics_file" >> /reports/metrics.json
  fi

  if [ -f "$report_file" ]; then
    report_link="${name}.html"
  else
    report_link=""
    echo "WARNING: k6 HTML report was not generated for ${name} (run may have been too short)"
  fi

  if [ "$k6_exit" -ne 0 ]; then
    echo "FAILED|${name}|${report_link}" | tee -a /reports/suite-status.txt
    SUITE_EXIT=1
  else
    echo "PASSED|${name}|${report_link}" | tee -a /reports/suite-status.txt
  fi
done

# Portal landing page linking to each k6 graph report
{
  echo '<!DOCTYPE html>'
  echo '<html lang="en"><head><meta charset="UTF-8">'
  echo "<title>k6 Report: ${PROFILE}</title>"
  echo '<style>
    body{font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;margin:24px;background:#f5f5f5;color:#333}
    .wrap{max-width:900px;margin:0 auto;background:#fff;padding:24px;border-radius:8px;box-shadow:0 2px 4px rgba(0,0,0,.08)}
    h1{border-bottom:3px solid #3498db;padding-bottom:8px}
    table{width:100%;border-collapse:collapse;margin-top:16px}
    th,td{padding:10px 12px;border-bottom:1px solid #eee;text-align:left}
    th{background:#3498db;color:#fff}
    .pass{color:#27ae60;font-weight:700}
    .fail{color:#e74c3c;font-weight:700}
    .meta{color:#888;font-size:14px}
  </style></head><body><div class="wrap">'
  echo "<h1>k6 Performance Reports: ${PROFILE}</h1>"
  echo "<p class=\"meta\">run_id: ${RUN_ID:-local} &middot; environment: ${ENVIRONMENT:-unset} &middot; generated: $(date -u '+%Y-%m-%d %H:%M:%S UTC')</p>"
  echo '<p>Each scenario has a standard k6 HTML report with graphs.</p>'
  echo '<table><thead><tr><th>Scenario</th><th>Status</th><th>Report</th></tr></thead><tbody>'

  while IFS='|' read -r status name report_link; do
    [ -z "$status" ] && continue
    if [ "$status" = "PASSED" ]; then
      cls="pass"
    else
      cls="fail"
    fi
    if [ -n "$report_link" ] && [ -f "/reports/${report_link}" ]; then
      link_html="<a href=\"${report_link}\">${report_link}</a>"
    else
      link_html="<span class=\"meta\">(not generated)</span>"
    fi
    echo "<tr><td><strong>${name}</strong></td><td class=\"${cls}\">${status}</td><td>${link_html}</td></tr>"
  done < /reports/suite-status.txt

  echo '</tbody></table>'
  # Combined raw metrics.json is very big, so disabling to stop large uploads to CDP
  # echo '<p class="meta"><a href="metrics.json">Download combined raw metrics (JSON)</a></p>'
  echo '</div></body></html>'
} > /reports/index.html

# Publish results to S3 for CDP Portal
if [ -n "${RESULTS_OUTPUT_S3_PATH:-}" ]; then
  if [ ! -f /reports/index.html ]; then
    echo "index.html not found"
    exit 1
  fi

  aws --endpoint-url="${S3_ENDPOINT}" s3 cp /reports/index.html "$RESULTS_OUTPUT_S3_PATH/index.html"
  # Combined raw metrics.json is very big, so disabling to stop large uploads to CDP
  # aws --endpoint-url="${S3_ENDPOINT}" s3 cp /reports/metrics.json "$RESULTS_OUTPUT_S3_PATH/metrics.json"

  for f in /reports/*.html; do
    [ -f "$f" ] || continue
    base=$(basename "$f")
    [ "$base" = "index.html" ] && continue
    aws --endpoint-url="${S3_ENDPOINT}" s3 cp "$f" "$RESULTS_OUTPUT_S3_PATH/$base"
  done

  echo "Reports published to $RESULTS_OUTPUT_S3_PATH"
fi

if [ "$SUITE_EXIT" -ne 0 ]; then
  echo "K6 REPORTED FAILURES, EXITING NON-ZERO"
  exit 1
fi

echo "Profile ${PROFILE} completed successfully"
