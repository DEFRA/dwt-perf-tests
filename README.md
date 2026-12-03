# dwt-perf-tests

k6 performance tests for Digital Waste Tracking, designed to run on the CDP Platform.

## Overview

This suite runs k6 performance profiles for Digital Waste Tracking. Set `PROFILE` to choose which tests run.

## Technology Stack

- **Grafana k6** for load testing and performance measurement
- **Docker** image based on `grafana/k6` with AWS CLI for CDP Portal S3 report publishing

## Test Coverage

| Profile | Description |
|---------|-------------|
| `external-api` | Public API: create + update movements under baseline, load, spike, and stress (8 scenarios) |
| `client-sync` | dwt-client-sync: GET one waste-movement-external-api client by a random id under baseline, load, spike, and stress (4 scenarios). Each scenario loads the client catalogue in `setup()`, before its virtual users start. |
| `beta-2` | Two baselines, 1 user and 1 iteration each: `with-delivery-id` and `without-delivery-id` |
| `nfr-cap-10` | Capacity NFR: 300 VUs, 5m ramp + 25m hold; every iteration creates, ~10% of VUs also update |
| `bulk-upload` | Backend bulk API: create + create/update with **250** movements per request; baseline 1 / load 2 / stress 3 VUs; spike 1→3→1 (8 scenarios) |
| `e2e` | End-to-end user journey: **1000** VUs, 5m ramp + 15m hold (~**20 minutes**); **90%** direct org API / **10%** UI (of which **75%** spreadsheet upload, **25%** API page) |
| `all` | Runs every scenario from `external-api`, `nfr-cap-10`, `bulk-upload`, `e2e`, `beta-2`, and `client-sync` in sequence (24 scenarios). Needs credentials for all profiles; long wall-clock time. |

Scripts live under `scenarios/{profile}/`. Shared helpers are in `scenarios/lib/`.

E2E data files live under `scenarios/e2e/data/`: `apiCodes.csv` (shared sequential org API codes for the direct API branch) and `Test1-no-errors-500WM.xlsx` (spreadsheet for the UI upload branch).

### Pass / fail

- **`external-api`:** each scenario fails if any request exceeds that shape’s max latency threshold, or if check pass rate is ≤ 99%.
- **`client-sync`:** fails if a GET client exceeds that shape’s max latency (baseline **2s**, load **3s**, stress **5s**, spike **8s**), or if the check pass rate is ≤ 99%. VUs are baseline **1**, load **50** (1m ramp + 9m hold), stress **100** (1m ramp + 9m hold), and spike **10 → 75 → 10**. Each iteration checks GET client **200** and that `clientId` matches the id requested. Each scenario GETs the client list once in `setup()`, before its virtual users start, and that call is not part of the latency threshold. Each VU then picks a random client id immediately before every GET.
- **`beta-2`:** each baseline fails if any request exceeds **2s**, or if check pass rate is ≤ 99%. `with-delivery-id` checks movement **201** + `movementId`, collection **201**, delivery **201** + a new `deliveryId`, and receipt **201** returning that delivery id. `without-delivery-id` checks **201** and a minted `deliveryId`. Uses the same Cognito client and `API_CODE` as `external-api`. `apiCode` is the `x-api-code` header.
- **`nfr-cap-10`:** fails if more than 1% of requests take ≥ 5s (`p(99)<5000`), or if check pass rate is ≤ 99%. Checks are create **201** + `wasteTrackingId`, and update **200** where update runs.
- **`bulk-upload`:** fails if any request exceeds **30s**, or if check pass rate is ≤ 99%. Create expects **201**, first `wasteTrackingId`, and **250** movements; update expects **200**.
- **`e2e`:** fails if any request exceeds **8s**, or if check pass rate is ≤ 99%. Exact status codes per step (e.g. login 302s, create user 201, org GET 200). Think time **15–60s** before each request. Full run is about **20 minutes** of load (plus Docker build time locally).
- **`all`:** each scenario uses that profile’s own pass/fail rules. The suite fails if any scenario fails.

### Reports

Each scenario exports a k6 HTML dashboard with graphs. Use `reports/index.html` for pass/fail status; open the linked per-scenario HTML files for latency/VU graphs only (they do not highlight threshold failure).

## Configuration

| Variable | Required | Description |
|----------|----------|-------------|
| `PROFILE` | Yes | `external-api`, `beta-2`, `nfr-cap-10`, `bulk-upload`, `e2e`, `client-sync`, or `all` |
| `ENVIRONMENT` | Yes | Target CDP env: `local`, `dev`, `test`, `perf-test`, or `ext-test` |
| `COGNITO_CLIENT_ID` | For external-api / nfr-cap-10 / beta-2 | Cognito app client id |
| `COGNITO_CLIENT_SECRET` | For external-api / nfr-cap-10 / beta-2 | Cognito app client secret |
| `COGNITO_OAUTH_BASE_URL` | For external-api / nfr-cap-10 / beta-2 | Cognito domain (no trailing slash) |
| `API_CODE` | For external-api / nfr-cap-10 / beta-2 | Organisation API code. Phase 1 sends it in the body. Beta-2 sends it as `x-api-code`. |
| `SERVICE_AUTH_WASTE_ORGANISATION_BACKEND` | For bulk-upload | Basic auth token (value after `Basic `) |
| `SERVICE_AUTH_WASTE_MOVEMENT_EXTERNAL_API` | For e2e | Basic auth token for waste-organisation-backend direct API calls (value after `Basic `) |
| `CDP_API_KEY` | For local/ephemeral bulk-upload, e2e, and client-sync | `x-api-key` value. Not sent when `CI=true` |
| `CLIENT_SYNC_STS_AUDIENCE` | No | Set to `dwt-client-sync` to call dwt-client-sync with STS tokens instead of basic auth. Tokens last at most 15 minutes, so `entrypoint.sh` refreshes one in the background and serves it on localhost, where each VU re-reads it every minute. Needs the suite's role (`dwt-perf-tests`) in dwt-client-sync's `STS_ALLOWED_CALLERS`, so it's for CDP only |
| `CLIENT_SYNC_STS_TOKEN_SECONDS`, `CLIENT_SYNC_STS_REFRESH_SECONDS`, `CLIENT_SYNC_STS_TOKEN_MAX_AGE_SECONDS` | No | How long each STS token lasts (899), how often a new one is fetched (300, or every 30 seconds after a failure), and how often each VU re-reads it (60). Only for testing the refresh |
| `SERVICE_AUTH_DWT_CLIENT_SYNC` | For client-sync, unless `CLIENT_SYNC_STS_AUDIENCE` is set | Basic auth token for dwt-client-sync (value after `Basic `) |
| `DWT_CLIENT_SYNC_BASE_URL` | No | Override dwt-client-sync base URL |
| `ORG_BACKEND_SERVICE_ENDPOINT` | For e2e (optional) | Override org-backend host (default `waste-organisation-backend.{env}.cdp-int.defra.cloud`) |
| `CI` | No | `true` on CDP for the direct bulk-backend and client-sync hosts; omit/false for the local/ephemeral gateway |
| `WASTE_MOVEMENT_EXTERNAL_API_BASE_URL` | No | Override public API base URL |
| `WASTE_MOVEMENT_BACKEND_BASE_URL` | No | Override waste-movement backend base URL |
| `RUN_ID` | No | Run identifier (CDP sets this; local default `local`) |

Copy `.env.example` to `.env` for local runs. CDP Portal injects secrets/env at runtime.

## Running Tests

### Via CDP Portal

1. Navigate to **Test Suites** in the CDP Portal
2. Select this suite and set `PROFILE` plus the secrets for that profile
3. Execute against the target environment
4. Open the HTML reports from the portal when the run finishes

Start with `index.html` for pass/fail; use the linked scenario reports for graphs.

### Locally with Docker

**Prerequisites:** Docker

```bash
cp .env.example .env
# fill in values for the profile you will run

PROFILE=external-api ./run-perf-test.sh
# or
PROFILE=beta-2 ./run-perf-test.sh
# or
PROFILE=nfr-cap-10 ./run-perf-test.sh
# or
PROFILE=bulk-upload ./run-perf-test.sh
# or
PROFILE=e2e ./run-perf-test.sh
# or
PROFILE=client-sync ./run-perf-test.sh
# or
PROFILE=all ./run-perf-test.sh
```

For `PROFILE=all`, fill in env/secrets for every profile (Cognito, API code, bulk auth, e2e auth, client-sync auth, CDP API key).

Reports are written to `./reports/` on the host (`index.html` for pass/fail, per-scenario HTML for graphs).

### Build only

```bash
docker build -t dwt-perf-tests .
```

## Build / publish (CDP)

On push to `main`, [.github/workflows/publish.yml](.github/workflows/publish.yml) builds and publishes the Docker image via `DEFRA/cdp-build-action/build@main`.

## Licence

THIS INFORMATION IS LICENSED UNDER THE CONDITIONS OF THE OPEN GOVERNMENT LICENCE found at:

<http://www.nationalarchives.gov.uk/doc/open-government-licence/version/3>

The following attribution statement MUST be cited in your products and applications when using this information.

> Contains public sector information licensed under the Open Government licence v3

### About the licence

The Open Government Licence (OGL) was developed by the Controller of Her Majesty's Stationery Office (HMSO) to enable
information providers in the public sector to license the use and re-use of their information under a common open
licence.

It is designed to encourage use and re-use of information freely and flexibly, with only a few conditions.
