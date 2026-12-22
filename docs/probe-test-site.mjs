// Probe the TEST site only: login -> today -> punch OUT -> today.
// Self-signed cert on the test IP, so TLS checks are disabled for this process only.
process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';

// Address and sample account come from ../.env.test (git-ignored; see .env.test.example).
process.loadEnvFile(new URL('../.env.test', import.meta.url));
const BASE = process.env.HR_BASE_URL;
const EMAIL = process.env.HR_EMAIL;
const PASSWORD = process.env.HR_PASSWORD;
if (!BASE || !EMAIL || !PASSWORD) throw new Error('Missing HR_BASE_URL / HR_EMAIL / HR_PASSWORD in .env.test');

async function call(method, path, token, body) {
  const res = await fetch(BASE + path, {
    method,
    headers: {
      'content-type': 'application/json',
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  let json;
  try { json = JSON.parse(text); } catch { json = text; }
  return { status: res.status, json };
}

const summary = (t) => ({
  in: t.day?.in, out: t.day?.out, am: t.day?.am, pm: t.day?.pm,
  early: t.day?.early, worked: t.day?.worked, nowMin: t.nowMin,
  place: t.place,
  punches: (t.punches ?? []).map((p) => `${p.kind}@${p.minute} ${p.method}`),
});

const login = await call('POST', '/auth/login', null, { email: EMAIL, password: PASSWORD, rememberMe: true });
console.log('login', login.status, Object.keys(login.json?.tokens ?? {}));
const token = login.json.tokens.accessToken;

const before = await call('GET', '/attendance/today', token);
console.log('today(before)', before.status, JSON.stringify(summary(before.json)));

const punch = await call('POST', '/attendance/punch', token, { kind: 'OUT' });
console.log('punch OUT', punch.status, JSON.stringify(summary(punch.json)));

const after = await call('GET', '/attendance/today', token);
console.log('today(after)', after.status, JSON.stringify(summary(after.json)));

// Error shapes, read-only: bad kind and missing token (no write happens on either).
const bad = await call('POST', '/attendance/punch', token, { kind: 'NOPE' });
console.log('punch bad kind', bad.status, JSON.stringify(bad.json));
const noAuth = await call('GET', '/attendance/today', null);
console.log('today no token', noAuth.status, JSON.stringify(noAuth.json));
