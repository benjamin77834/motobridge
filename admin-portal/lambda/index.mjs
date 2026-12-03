// Handler para API Gateway HTTP API (payload v2). Autenticacion: JWT authorizer de Cognito.
import { SecretsManagerClient, GetSecretValueCommand, PutSecretValueCommand } from '@aws-sdk/client-secrets-manager';
import { createGroup, deactivate, renew, listGroups, ValidationError } from './groups.mjs';

const sm = new SecretsManagerClient({});
const SECRET_ID = process.env.SECRET_ID;
const RETRIES = 3;

const reply = (status, body) => ({
  statusCode: status,
  headers: { 'content-type': 'application/json', 'cache-control': 'no-store' },
  body: JSON.stringify(body),
});

async function load() {
  const r = await sm.send(new GetSecretValueCommand({ SecretId: SECRET_ID }));
  let state = { groups: [] };
  if (r.SecretString && r.SecretString.trim()) {
    state = JSON.parse(r.SecretString);
    if (!Array.isArray(state.groups)) state.groups = [];
  }
  return { state, versionId: r.VersionId };
}

// Lectura-modificacion-escritura: solo escribe si el VersionId no cambio desde la lectura.
async function modify(fn) {
  for (let i = 0; i < RETRIES; i++) {
    const { state, versionId } = await load();
    const out = fn(state);
    const cur = await sm.send(new GetSecretValueCommand({ SecretId: SECRET_ID }));
    if (cur.VersionId !== versionId) continue;
    await sm.send(new PutSecretValueCommand({
      SecretId: SECRET_ID,
      SecretString: JSON.stringify(out.state),
    }));
    return out;
  }
  throw new Error('conflicto de escritura');
}

function parseBody(event) {
  if (!event.body) return {};
  const raw = event.isBase64Encoded ? Buffer.from(event.body, 'base64').toString('utf8') : event.body;
  try {
    const b = JSON.parse(raw);
    if (b === null || typeof b !== 'object' || Array.isArray(b)) throw new Error();
    return b;
  } catch {
    throw new ValidationError('JSON invalido');
  }
}

export async function handler(event) {
  const now = Math.floor(Date.now() / 1000);
  try {
    const id = event.pathParameters?.id;
    if (id !== undefined && !/^[0-9a-f]{16}$/.test(id)) throw new ValidationError('id invalido');
    switch (event.routeKey) {
      case 'GET /groups': {
        const { state } = await load();
        return reply(200, { groups: listGroups(state, now) });
      }
      case 'POST /groups': {
        const body = parseBody(event);
        const out = await modify((s) => createGroup(s, { name: body.name, max: body.max }, now));
        return reply(201, { group: out.group, nip: out.nip }); // unica vez que se devuelve el NIP
      }
      case 'POST /groups/{id}/deactivate': {
        const out = await modify((s) => deactivate(s, id, now));
        return reply(200, { group: out.group });
      }
      case 'POST /groups/{id}/renew': {
        const out = await modify((s) => renew(s, id, now));
        return reply(200, { group: out.group });
      }
      default:
        return reply(404, { error: 'ruta no encontrada' });
    }
  } catch (e) {
    if (e instanceof ValidationError) return reply(400, { error: e.message });
    console.error('error', e?.name); // sin datos del secreto
    return reply(500, { error: 'error interno' });
  }
}
