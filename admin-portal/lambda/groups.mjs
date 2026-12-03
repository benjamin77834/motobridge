// Funciones puras para grupos del relay. Formato del secreto (FEAT-001):
// {"groups":[{"id","name","salt","hash","max","created","expires","active"}]}
// hash = sha256(salt + NIP) hex; tiempos en epoch segundos.
import { createHash, randomBytes, randomInt } from 'node:crypto';

export const ALPHABET = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
export const NIP_LENGTH = 10;
export const MAX_MEMBERS = 6;
export const TTL_SECONDS = 7 * 24 * 3600;
export const MAX_NAME = 40;

export class ValidationError extends Error {}

export function generateNip(rand = randomInt) {
  let nip = '';
  for (let i = 0; i < NIP_LENGTH; i++) nip += ALPHABET[rand(ALPHABET.length)];
  return nip;
}

export function hashNip(salt, nip) {
  return createHash('sha256').update(salt + nip).digest('hex');
}

function cleanMax(max) {
  if (max === undefined || max === null) return MAX_MEMBERS;
  if (!Number.isInteger(max) || max < 1) throw new ValidationError('max invalido');
  return Math.min(max, MAX_MEMBERS);
}

function cleanName(name) {
  if (typeof name !== 'string') throw new ValidationError('nombre invalido');
  const n = name.trim();
  if (n.length < 1 || n.length > MAX_NAME) throw new ValidationError('nombre invalido');
  return n;
}

export function createGroup(state, { name, max } = {}, now, rand = randomInt) {
  const cleanedName = cleanName(name);
  const cap = cleanMax(max);
  const groups = state.groups ?? [];
  const salt = randomBytes(16).toString('hex');
  let nip;
  do { // el NIP no debe coincidir con ningun grupo existente
    nip = generateNip(rand);
  } while (groups.some((g) => hashNip(g.salt, nip) === g.hash));
  const group = {
    id: randomBytes(8).toString('hex'),
    name: cleanedName,
    salt,
    hash: hashNip(salt, nip),
    max: cap,
    created: now,
    expires: now + TTL_SECONDS,
    active: true,
  };
  return { state: { ...state, groups: [...groups, group] }, nip, group: view(group, now) };
}

function update(state, id, now, fn) {
  const groups = state.groups ?? [];
  const i = groups.findIndex((g) => g.id === id);
  if (i < 0) throw new ValidationError('grupo no encontrado');
  const next = groups.slice();
  next[i] = fn(groups[i]);
  return { state: { ...state, groups: next }, group: view(next[i], now) };
}

export function deactivate(state, id, now) {
  return update(state, id, now, (g) => ({ ...g, active: false }));
}

// Renovar: vence 7 dias despues de ahora y reactiva el grupo.
export function renew(state, id, now) {
  return update(state, id, now, (g) => ({ ...g, active: true, expires: now + TTL_SECONDS }));
}

export function view(g, now) {
  const status = !g.active ? 'inactive' : now >= g.expires ? 'expired' : 'active';
  return { id: g.id, name: g.name, max: g.max, created: g.created, expires: g.expires, active: g.active, status };
}

export function listGroups(state, now) {
  return (state.groups ?? []).map((g) => view(g, now));
}
