import http from 'node:http';
import { pathToFileURL } from 'node:url';

// Single device per loopback server. Store comparisons in memory, never print payloads.
export function playground() {
  let phase = 'idle', owner, second, failedAt;
  const attempts = new Map();
  function advance(next) {
    phase = next;
    console.log('Playground:', next);
  }
  function fail() {
    advance('failed');
    return 400;
  }
  function event(path, value) {
    if (phase === 'idle') return 200;
    const token = value.firebase?.registration_token;
    const user = value.user_id;
    const name = value.event_data?.name;
    if (value.event_type === 'fcm_registration_token_registered') {
      if (!token?.trim() || path !== '/api/channels/push/events') return fail();
      if (token === 'playground-offline') {
        if (phase !== 'offline' || user !== owner) return fail();
        advance('clear');
        return 503;
      }
      if (token === 'playground-token') {
        if (phase !== 'register' || user !== owner) return fail();
        advance('blank');
      }
      return 200;
    }
    if (typeof name !== 'string' || !name.startsWith('lab_')) return 200;
    const step = name.slice(4);
    if (!user || step !== phase) return fail();
    const sk = ['switch', 'reset'].includes(step);
    if (path !== (sk ? '/collect/rn-example-sk' : '/collect/rn-example')) return fail();
    if (step === 'consent') owner = user;
    if (!sk && user !== owner) return fail();
    if (step === 'blank' ? token !== 'playground-token' : token != null) return fail();
    const count = (attempts.get(step) ?? 0) + 1;
    attempts.set(step, count);
    switch (step) {
      case 'consent': advance('register'); break;
      case 'blank': advance('offline'); break;
      case 'clear': advance('reject'); break;
      case 'reject': advance('retry'); return 400;
      case 'retry':
        if (count === 1) return 503;
        advance('cooldown');
        break;
      case 'cooldown':
        if (count === 1) {
          failedAt = Date.now();
          return 429;
        }
        if (Date.now() - failedAt < 2000) return fail();
        advance('switch');
        break;
      case 'switch':
        if (user === owner) return fail();
        second = user;
        advance('reset');
        break;
      case 'reset':
        if (user === second || user === owner) return fail();
        advance('passed');
        break;
      default: return fail();
    }
    return 200;
  }
  return {
    event,
    control(path, res) {
      if (!['/__start', '/__step'].includes(path)) return false;
      if (path === '/__start') {
        attempts.clear();
        advance('consent');
      }
      res.writeHead(200, { 'Cache-Control': 'no-store', 'Content-Type': 'text/plain' });
      res.end(phase);
      return true;
    },
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const lab = playground();
  http.createServer(async (req, res) => {
    if (lab.control(req.url, res)) return;
    if (req.method !== 'POST' || !/^\/(collect\/[^/]+|api\/channels\/push\/events)$/.test(req.url)) {
      res.writeHead(404).end('{}');
      return;
    }
    try {
      let body = '';
      req.setEncoding('utf8');
      for await (const chunk of req) {
        body += chunk;
        if (body.length > 262144) throw Error();
      }
      const data = JSON.parse(body);
      const events = Array.isArray(data) ? data : data.events ?? [data];
      let code = 200;
      for (const item of events) {
        code = lab.event(req.url, item);
        if (code !== 200) break;
      }
      if (code === 429) res.setHeader('Retry-After', '2');
      res.writeHead(code, { 'Content-Type': 'application/json' }).end('{"ok":true}');
    } catch {
      res.writeHead(400).end('{}');
    }
  }).listen(8787, '127.0.0.1');
}
