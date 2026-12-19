import http from 'node:http';
import { pathToFileURL } from 'node:url';

// A second survey trigger must select the lower-priority message in the same session.
const uuid = n => n.toString().repeat(8) + '-1111-4111-8111-111111111111';
export function interactionMessages(port = 8787) {
  const image = {assetId: uuid(8), version: 1, url: 'http://127.0.0.1:' + port + '/__cover.png'};
  const common = {
    version: 1, format: 'modal', contentHtml: '', priority: 1,
    trigger: {type: 'event', name: 'playground_survey', delaySeconds: 0},
    frequencyCap: {limit: 1, period: 'session'},
    conditions: {mode: 'all', rules: []}, requiredProfileAttributes: [],
    usesProfile: false, isEnabled: true
  };
  return [
    {...common, id: uuid(4), surveyId: uuid(9), survey: {
      id: uuid(9), name: 'Playground', version: 1, successMessage: 'Answer received',
      steps: [{id: 'first', questions: [{id: 'choice', key: 'choice', type: 'single_choice',
        label: 'Choose Demo', required: true, options: [{key: 'demo', label: 'Demo'}]}]}]
    }},
    {...common, id: uuid(5), priority: 0, contentHtml: '<button data-mpt-close>Session cap reached</button>'},
    {...common, id: uuid(6), format: 'inline', placement: 'playground_stories',
      trigger: {type: 'event', name: 'playground_stories', delaySeconds: 0},
      storyCollection: {groups: [{id: uuid(7), title: 'Demo story', cover: image,
        stories: [{id: uuid(3), image, accessibilityLabel: 'Demo', durationSeconds: 3}]}]}}
  ];
}

// Single device per loopback server. Store comparisons in memory, never print payloads.
export function playground() {
  let phase = 'idle', owner, second, replacement, failedAt;
  let replayed = false;
  const attempts = new Map();
  function advance(next) {
    phase = next;
    console.log('Playground:', next);
  }
  function fail() {
    advance('failed');
    return 400;
  }
  const interactions = new Set();
  let participant;
  function event(path, value) {
    const data = value.event_data;
    const id = data?.message_id;
    if ([uuid(4), uuid(5), uuid(6)].includes(id)) {
      const key = JSON.stringify([path, value.user_id, value.session_id]);
      participant ??= key;
      if (!value.user_id || !value.session_id || participant !== key) interactions.add('failed');
      if (value.event_type === 'in_app_message_impression') {
        if (id === uuid(4) && interactions.has('survey')) interactions.add('failed');
        if (id === uuid(4)) interactions.add('survey');
        if (id === uuid(5) && interactions.has('answer')) interactions.add('cap');
      }
      if (id === uuid(4) && value.event_type === 'survey_answer' && interactions.has('survey') &&
          data.survey_id === uuid(9) && data.answers?.[0]?.question_key === 'choice' &&
          data.answers[0].answer_string === 'demo') interactions.add('answer');
      if (id === uuid(6) && value.event_type === 'in_app_story_group_open' &&
          data.group_id === uuid(7)) interactions.add('open');
      if (id === uuid(6) && value.event_type === 'in_app_story_view' &&
          data.story_id === uuid(3)) interactions.add('view');
      if (id === uuid(6) && value.event_type === 'in_app_story_complete' &&
          data.story_id === uuid(3)) interactions.add('complete');
    }
    if (phase === 'idle') return 200;
    const token = value.firebase?.registration_token;
    const user = value.user_id;
    const name = value.event_data?.name;
    if (value.event_type === 'in_app_message_impression' && phase === 'inline') {
      const offer = value.event_data;
      if (user !== owner || path !== '/collect/rn-example' ||
          offer?.message_id !== '11111111-1111-4111-8111-111111111111' ||
          offer.format !== 'inline' || offer.placement !== 'home_promotion') return fail();
      advance('register');
      return 200;
    }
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
    if (step === 'switch' && phase === 'reset') {
      if (user !== second || path !== '/collect/rn-example-sk' || token != null || replayed) return fail();
      replayed = true;
      if (replacement) advance('passed');
      return 200;
    }
    if (step === 'resume' && phase === 'passed') {
      if (path !== '/collect/rn-example-sk' || user !== replacement || token != null) return fail();
      advance('restored');
      return 200;
    }
    if (!user || step !== phase) return fail();
    const sk = ['switch', 'reset'].includes(step);
    if (path !== (sk ? '/collect/rn-example-sk' : '/collect/rn-example')) return fail();
    if (step === 'consent') owner = user;
    if (!sk && user !== owner) return fail();
    if (step === 'blank' ? token !== 'playground-token' : token != null) return fail();
    const count = (attempts.get(step) ?? 0) + 1;
    attempts.set(step, count);
    switch (step) {
      case 'consent': advance('inline'); break;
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
        return 503;
      case 'reset':
        if (user === second || user === owner) return fail();
        if (replacement) return fail();
        replacement = user;
        if (replayed) advance('passed');
        break;
      default: return fail();
    }
    return 200;
  }
  return {
    event,
    control(path, res) {
      if (path === '/__cover.png') {
        res.writeHead(200, {'Content-Type': 'image/png'});
        res.end(Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=', 'base64'));
        return true;
      }
      if (path === '/__interactions') {
        res.writeHead(200, {'Cache-Control': 'no-store', 'Content-Type': 'application/json'});
        res.end(JSON.stringify([...interactions]));
        return true;
      }
      if (!['/__start', '/__step'].includes(path)) return false;
      if (path === '/__start') {
        attempts.clear();
        owner = second = replacement = undefined;
        replayed = false;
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
    const url = new URL(req.url, 'http://localhost');
    if (url.pathname === '/wbs') {
      const match = url.searchParams.get('attribute') === 'ps_meiro_user_id' &&
        !!url.searchParams.get('value') && url.searchParams.get('segment') === '7';
      res.writeHead(200, {'Content-Type': 'application/json'}).end(JSON.stringify({
        status: 'ok', returned_attributes: {tier: 'gold'}, data: {segment: match}
      }));
      return;
    }
    if (url.pathname.startsWith('/in-app-messaging/')) {
      const message = {
        id: '11111111-1111-4111-8111-111111111111', version: 1, format: 'inline',
        placement: 'home_promotion', contentHtml: '<p>Playground offer</p>',
        trigger: {type: 'screen_view', name: 'home', delaySeconds: 0},
        priority: 0, frequencyCap: {limit: 100, period: 'session'},
        conditions: {mode: 'all', rules: []}, requiredProfileAttributes: [],
        usesProfile: false, isEnabled: true
      };
      const result = url.pathname.endsWith('/frequency')
        ? {decision: 'notEnforced', committed: true} : {schemaVersion: 2, messages: [message, ...interactionMessages()]};
      res.writeHead(200, {'Content-Type': 'application/json'}).end(JSON.stringify(result));
      return;
    }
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
