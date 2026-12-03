'use strict';
// config.json lo genera deploy.sh: { region, clientId, apiUrl, relayServer }
const $ = (id) => document.getElementById(id);
let cfg;
let token = null; // solo en memoria
let session = null;
let username = '';

function show(id, on) { $(id).hidden = !on; }

async function cognito(target, body) {
  const r = await fetch(`https://cognito-idp.${cfg.region}.amazonaws.com/`, {
    method: 'POST',
    headers: { 'content-type': 'application/x-amz-json-1.1', 'x-amz-target': `AWSCognitoIdentityProviderService.${target}` },
    body: JSON.stringify(body),
  });
  const data = await r.json();
  if (!r.ok) throw new Error(data.message || data.__type || 'error de autenticación');
  return data;
}

function afterAuth(res) {
  if (res.ChallengeName === 'NEW_PASSWORD_REQUIRED') {
    session = res.Session;
    show('login-form', false);
    show('newpass-form', true);
    return;
  }
  if (!res.AuthenticationResult) throw new Error('desafío no soportado');
  token = res.AuthenticationResult.IdToken;
  session = null;
  $('pass').value = ''; $('newpass').value = '';
  show('login', false);
  show('app', true);
  refresh();
}

async function api(method, path, body) {
  const r = await fetch(cfg.apiUrl + path, {
    method,
    headers: { authorization: token, 'content-type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined,
  });
  const data = await r.json().catch(() => ({}));
  if (r.status === 401) { logout(); throw new Error('sesión vencida'); }
  if (!r.ok) throw new Error(data.error || 'error');
  return data;
}

function fmt(ts) { return new Date(ts * 1000).toLocaleString('es-MX'); }

function row(g) {
  const li = document.createElement('li');
  const t = document.createElement('div');
  t.textContent = `${g.name} · hasta ${g.expires ? fmt(g.expires) : ''} · máx. ${g.max} · ${g.status}`;
  const a = document.createElement('div');
  a.className = 'actions';
  const renew = document.createElement('button');
  renew.textContent = 'Renovar +7 días';
  renew.onclick = () => act(`/groups/${g.id}/renew`);
  a.appendChild(renew);
  if (g.status === 'active') {
    const off = document.createElement('button');
    off.textContent = 'Desactivar';
    off.onclick = () => act(`/groups/${g.id}/deactivate`);
    a.appendChild(off);
  }
  li.append(t, a);
  return li;
}

async function act(path) {
  try { await api('POST', path); await refresh(); } catch (e) { $('app-msg').textContent = e.message; }
}

async function refresh() {
  try {
    const { groups } = await api('GET', '/groups');
    $('active').replaceChildren(...groups.filter((g) => g.status === 'active').map(row));
    $('inactive').replaceChildren(...groups.filter((g) => g.status !== 'active').map(row));
    $('app-msg').textContent = '';
  } catch (e) { $('app-msg').textContent = e.message; }
}

function drawQr(text) {
  const qr = qrcode(0, 'M');
  qr.addData(text);
  qr.make();
  $('qr').innerHTML = qr.createSvgTag({ cellSize: 5, margin: 0, scalable: true });
}

function logout() {
  token = null; session = null;
  $('created').hidden = true;
  $('nip').textContent = ''; $('qr').replaceChildren();
  show('app', false); show('login', true);
  show('login-form', true); show('newpass-form', false);
}

async function init() {
  cfg = await (await fetch('config.json', { cache: 'no-store' })).json();
  show('login', true);

  $('login-form').onsubmit = async (e) => {
    e.preventDefault();
    $('login-msg').textContent = '';
    username = $('user').value.trim();
    try {
      afterAuth(await cognito('InitiateAuth', {
        AuthFlow: 'USER_PASSWORD_AUTH', ClientId: cfg.clientId,
        AuthParameters: { USERNAME: username, PASSWORD: $('pass').value },
      }));
    } catch (err) { $('login-msg').textContent = err.message; }
  };

  $('newpass-form').onsubmit = async (e) => {
    e.preventDefault();
    $('login-msg').textContent = '';
    try {
      afterAuth(await cognito('RespondToAuthChallenge', {
        ChallengeName: 'NEW_PASSWORD_REQUIRED', ClientId: cfg.clientId, Session: session,
        ChallengeResponses: { USERNAME: username, NEW_PASSWORD: $('newpass').value },
      }));
    } catch (err) { $('login-msg').textContent = err.message; }
  };

  $('create-form').onsubmit = async (e) => {
    e.preventDefault();
    $('app-msg').textContent = '';
    try {
      const { nip } = await api('POST', '/groups', { name: $('gname').value, max: Number($('gmax').value) });
      $('nip').textContent = nip;
      drawQr(`${cfg.relayServer}\n${nip}`);
      show('created', true);
      $('gname').value = '';
      await refresh();
    } catch (err) { $('app-msg').textContent = err.message; }
  };

  $('logout').onclick = logout;
}

init().catch(() => { $('login-msg').textContent = 'No se pudo cargar la configuración'; show('login', true); });
