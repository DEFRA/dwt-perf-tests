import { fail } from 'k6';
import { getClients } from '../api/client-sync-api.js';
import {
  getClientSyncBaseUrl,
  getEnv,
  requireEnv,
  requireEnvironment,
} from '../env.js';

/**
 * @param {import('k6/http').RefinedResponse} res
 * @returns {string[]}
 */
function extractClientIds(res) {
  try {
    const body = res.json();
    if (!Array.isArray(body)) {
      return [];
    }
    return body.map((client) => client && client.clientId).filter((id) => !!id);
  } catch (e) {
    return [];
  }
}

/**
 * Authorization header value for dwt-client-sync: the STS token that
 * entrypoint.sh fetches when CLIENT_SYNC_STS_AUDIENCE is set, otherwise
 * basic auth.
 * @returns {string}
 */
function clientSyncAuthorization() {
  const stsToken = getEnv('CLIENT_SYNC_STS_TOKEN');
  if (stsToken) {
    console.log('Client sync auth: STS token');
    return `Bearer ${stsToken}`;
  }
  console.log('Client sync auth: basic');
  return `Basic ${requireEnv('SERVICE_AUTH_DWT_CLIENT_SYNC')}`;
}

/**
 * Shared setup for client-sync profile scripts.
 * Runs once per scenario, before any VU starts, and loads the client list.
 * @param {string} testType - Baseline | Load | Stress | Spike
 * @returns {{ authorization: string, apiKey: string, baseUrl: string, clientIds: string[], environment: string, testType: string }}
 */
export function setupClientSyncTest(testType) {
  const environment = requireEnvironment();
  const baseUrl = getClientSyncBaseUrl(environment);
  const authorization = clientSyncAuthorization();
  const apiKey = getEnv('CDP_API_KEY');

  console.log(`client-sync ${testType} — environment: ${environment}`);
  console.log(`Client sync base URL: ${baseUrl}`);

  const res = getClients(baseUrl, authorization, apiKey, {
    environment,
    testType,
  });
  const clientIds = extractClientIds(res);

  if (res.status !== 200 || clientIds.length === 0) {
    fail(
      `List clients failed: status=${res.status} clientIds=${clientIds.length}`
    );
  }

  console.log(`Loaded ${clientIds.length} client IDs`);

  return {
    authorization,
    apiKey,
    baseUrl,
    clientIds,
    environment,
    testType,
  };
}
