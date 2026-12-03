import http from 'k6/http';
import { fail } from 'k6';
import exec from 'k6/execution';
import crypto from 'k6/crypto';
import { getEnv, requireEnv } from '../env.js';

// entrypoint.sh serves a current STS token here when CLIENT_SYNC_STS_AUDIENCE
// is set, refreshing it in the background, so runs can outlast one token
const tokenUrl = getEnv('CLIENT_SYNC_STS_TOKEN_URL');
const maxAgeMs =
  Number(getEnv('CLIENT_SYNC_STS_TOKEN_MAX_AGE_SECONDS') || 60) * 1000;

// Each VU has its own copy, so each re-reads the token when its copy is old
let token = '';
let fetchedAt = 0;

function vuId() {
  try {
    return exec.vu.idInTest;
  } catch (e) {
    return 'setup';
  }
}

/**
 * Authorization header value for dwt-client-sync: a current STS token when
 * entrypoint.sh serves one, otherwise basic auth.
 * @returns {string}
 */
export function clientSyncAuthorization() {
  if (!tokenUrl) {
    return `Basic ${requireEnv('SERVICE_AUTH_DWT_CLIENT_SYNC')}`;
  }
  if (!token || Date.now() - fetchedAt > maxAgeMs) {
    const res = http.get(tokenUrl, { tags: { name: 'STS token' } });
    if (res.status === 200 && res.body) {
      if (res.body !== token && getEnv('CLIENT_SYNC_STS_TOKEN_DEBUG')) {
        const id = crypto.sha256(res.body, 'hex').slice(0, 8);
        console.log(`sts-token vu=${vuId()} token=${id}`);
      }
      token = res.body;
      fetchedAt = Date.now();
    } else if (!token) {
      fail(`Couldn't read the STS token: status=${res.status}`);
    } else {
      console.warn(`Couldn't refresh the STS token (status=${res.status}), using the previous one`);
    }
  }
  return `Bearer ${token}`;
}
