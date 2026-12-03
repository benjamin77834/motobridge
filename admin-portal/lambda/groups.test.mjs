import { test } from 'node:test';
import assert from 'node:assert/strict';
import { ALPHABET, generateNip, hashNip, createGroup, deactivate, renew, listGroups, ValidationError } from './groups.mjs';

const T0 = 1_700_000_000;
const DAY = 86400;

test('generateNip: 10 chars del alfabeto', () => {
  for (let i = 0; i < 200; i++) {
    const n = generateNip();
    assert.equal(n.length, 10);
    for (const c of n) assert.ok(ALPHABET.includes(c));
  }
});

test('generateNip: unicidad practica', () => {
  const s = new Set();
  for (let i = 0; i < 500; i++) s.add(generateNip());
  assert.equal(s.size, 500);
});

test('createGroup: hash con sal, vence en 7 dias, view sin hash ni sal', () => {
  const { state, nip, group } = createGroup({ groups: [] }, { name: ' Casa ' }, T0);
  const g = state.groups[0];
  assert.equal(g.hash, hashNip(g.salt, nip));
  assert.equal(g.expires, T0 + 7 * DAY);
  assert.equal(g.max, 6);
  assert.equal(g.name, 'Casa');
  assert.equal(group.status, 'active');
  assert.ok(!('hash' in group) && !('salt' in group));
  assert.ok(!JSON.stringify(state).includes(nip));
});

test('createGroup: tope 6 y validacion', () => {
  assert.equal(createGroup({}, { name: 'a', max: 10 }, T0).group.max, 6);
  assert.equal(createGroup({}, { name: 'a', max: 3 }, T0).group.max, 3);
  assert.throws(() => createGroup({}, { name: 'a', max: 0 }, T0), ValidationError);
  assert.throws(() => createGroup({}, { name: 'a', max: 2.5 }, T0), ValidationError);
  assert.throws(() => createGroup({}, { name: '' }, T0), ValidationError);
  assert.throws(() => createGroup({}, { name: 'x'.repeat(41) }, T0), ValidationError);
  assert.throws(() => createGroup({}, { name: 5 }, T0), ValidationError);
});

test('createGroup: reintenta si el NIP ya existe', () => {
  const first = createGroup({ groups: [] }, { name: 'a' }, T0, () => 0);
  assert.equal(first.nip, 'AAAAAAAAAA');
  let calls = 0;
  const rand = () => (calls++ < 10 ? 0 : 1);
  const second = createGroup(first.state, { name: 'b' }, T0, rand);
  assert.equal(second.nip, 'BBBBBBBBBB');
});

test('deactivate y renew', () => {
  const { state, group } = createGroup({ groups: [] }, { name: 'a' }, T0);
  const d = deactivate(state, group.id, T0 + 10);
  assert.equal(d.group.status, 'inactive');
  const r = renew(d.state, group.id, T0 + 3 * DAY);
  assert.equal(r.group.status, 'active');
  assert.equal(r.group.expires, T0 + 10 * DAY);
  assert.throws(() => deactivate(state, 'nope', T0), ValidationError);
  assert.throws(() => renew(state, 'nope', T0), ValidationError);
});

test('listGroups: vencidos', () => {
  const { state } = createGroup({ groups: [] }, { name: 'a' }, T0);
  assert.equal(listGroups(state, T0 + 7 * DAY - 1)[0].status, 'active');
  assert.equal(listGroups(state, T0 + 7 * DAY)[0].status, 'expired');
});
