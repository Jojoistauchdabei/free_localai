// Run with node --test test/web_client_recovery.test.mjs (Node 18+).
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const html = readFileSync(new URL('../assets/web_client.html', import.meta.url), 'utf8');
const script = html.split('<script type="module">')[1].split('</script>')[0];

const past = [{ role: 'user', content: 'one' }, { role: 'assistant', content: '1' }];
const draft = '  two\n  ';
const prompt = { role: 'user', content: 'two' };
const token = 'data: {"choices":[{"delta":{"content":"2"}}]}\n\n';
const done = 'data: [DONE]\n\n';

function stream(...parts) {
  return { ok: true, body: { getReader: () => ({
    async read() {
      if (!parts.length) return { done: true };
      return { value: new TextEncoder().encode(parts.shift()) };
    },
  }) } };
}

// Execute the bundled module through its own button and keyboard handlers.
// Only the same-origin server and the browser APIs used by Master are faked.
let probes = null; // overrides the readiness reply
function client(...responses) {
  const element = () => ({
    value: '', textContent: '', style: {}, classList: { add() {}, remove() {}, toggle() {} },
    querySelector() {}, appendChild() {}, focus() {},
    addEventListener(name, fn) { this[name] = fn; },
  });
  const ui = Object.fromEntries([...html.matchAll(/ id="([^"]+)"/g)].map(m => [m[1], element()]));
  const document = { getElementById: id => ui[id], createElement: element };
  const saved = new Map([['plm.hist.master', JSON.stringify(past)]]);
  const storage = { getItem: key => saved.get(key) ?? null, setItem: (key, val) => saved.set(key, val) };
  const posts = [];
  const urls = [];
  const attempts = [];
  const fetch = async (url, opts) => {
    urls.push(url);
    if (url === '/v1/models' && probes) return probes(opts);
    if (url === '/v1/models') return { json: async () => ({ data: [{ id: 'mock' }] }) };
    posts.push(JSON.parse(opts.body).messages);
    attempts.push(opts.headers['X-PrivateLM-Attempt']);
    return responses.shift()(opts.signal);
  };
  new Function('document', 'localStorage', 'fetch', 'console', script)(
    document, storage, fetch, { error() {} },
  );
  ui.input.value = draft;
  return { ui, posts, urls, attempts, history: () => JSON.parse(saved.get('plm.hist.master')) };
}

test('disconnected Master keeps draft and history; manual retry sends one turn', async () => {
  const { ui, posts, urls, history } = client(
    () => { throw new TypeError('network'); },
    () => stream(token, done),
  );
  await ui.send.onclick();
  await new Promise(resolve => setTimeout(resolve, 0));
  assert.deepEqual(history(), past);
  assert.equal(ui.status.innerHTML, 'Local model unreachable');
  assert.equal(ui.input.value, draft);
  assert.equal(posts.length, 1);
  assert.equal(ui.recovery.hidden, false);
  const retry = ui.retry.onclick();
  ui.retry.onclick();
  ui.input.keydown({ key: 'Enter', preventDefault() {} });
  await retry;
  assert.deepEqual(posts, [[...past, prompt], [...past, prompt]]);
  assert.deepEqual(history(), [...past, prompt, { role: 'assistant', content: '2' }]);
  assert.equal(ui.recovery.hidden, true);
  assert.ok(urls.every(url => ['/v1/models', '/v1/chat/completions'].includes(url)));
});

for (const [status, error, title] of [
  [429, 'Model is busy', 'Server busy'],
  [400, 'No local model loaded. Load a GGUF or LiteRT-LM model first.', 'Local model unreachable'],
  [503, 'Unavailable', 'Local model unreachable'],
  [400, 'invalid prompt', 'Request failed (HTTP 400)'],
  [401, 'Unauthorized', 'Request failed (HTTP 401)'],
]) {
  test('cancel after ' + status + ' ' + error + ' does not resend', async () => {
    const { ui, posts, history } = client(() => ({ ok: false, status, json: async () => ({ error }) }));
    await ui.send.onclick();
    assert.equal(ui.status.innerHTML, title);
    ui.cancel.onclick();
    ui.retry.onclick();
    assert.equal(ui.recovery.hidden, true);
    assert.deepEqual(history(), past);
    assert.equal(ui.input.value, draft);
    assert.equal(posts.length, 1);
  });
}

// Answers nothing until Stop.
const hang = signal => new Promise((_, reject) => {
  signal.addEventListener('abort', () => reject(new Error('stopped')));
});
const fail = () => { throw new TypeError('network'); };
const answered = (...texts) => texts.flatMap((t, i) => [{ role: i % 2 ? 'assistant' : 'user', content: t }]);

test('a lost connection keeps the partial answer and the newer draft', async () => {
  const { ui, posts, history } = client(() => stream(token), () => stream(token, token, done));
  const pending = ui.send.onclick();
  ui.input.value = 'three';
  await pending;
  assert.equal(ui.status.innerHTML, 'Local model unreachable');
  assert.deepEqual(history(), [...past, ...answered('two', '2')]);
  assert.equal(ui.input.value, 'three');
  assert.equal(ui.retry.textContent, 'Retry answer');
  await ui.retry.onclick();
  assert.deepEqual(posts[1], [...past, prompt], 'the partial turn is not sent as context');
  assert.deepEqual(history(), [...past, ...answered('two', '22')], 'one turn, not two');
  assert.equal(ui.input.value, 'three');
  assert.equal(ui.recovery.hidden, true);
});

test('a retry that gets no further restores the earlier partial answer', async () => {
  const { ui, history } = client(() => stream(token, token), fail, () => stream(token));
  await ui.send.onclick();
  for (let i = 0; i < 2; i++) {
    await ui.retry.onclick();
    assert.deepEqual(history(), [...past, ...answered('two', '22')]);
    assert.equal(ui.retry.textContent, 'Retry answer');
    assert.equal(ui.input.value, '');
  }
});

test('stopping a retry before its first token restores the partial answer', async () => {
  const { ui, posts, history } = client(() => stream(token), hang, () => stream(token, done));
  await ui.send.onclick();
  const retry = ui.retry.onclick();
  ui.retry.onclick();
  ui.send.onclick();
  await retry;
  assert.equal(posts.length, 2);
  assert.deepEqual(history(), [...past, ...answered('two', '2')]);
  ui.cancel.onclick();
  assert.equal(ui.recovery.hidden, true);
  ui.input.value = 'next';
  await ui.send.onclick();
  assert.deepEqual(posts[2], [...past, ...answered('two', '2', 'next')]);
});

test('streamed server error is a request failure and keeps the partial answer', async () => {
  const { ui, history } = client(() => stream(token, 'data: {"error":{"message":"bad request"}}\n\n'));
  await ui.send.onclick();
  assert.equal(ui.status.innerHTML, 'Request failed');
  assert.deepEqual(history(), [...past, ...answered('two', '2')]);
});

test('sending a newer draft keeps the older one until it is sent or discarded', async () => {
  const { ui, posts, history } = client(fail, () => stream(token, done), () => stream(token, done));
  const pending = ui.send.onclick();
  ui.input.value = 'three';
  await pending;
  assert.equal(ui.previous.textContent, draft);
  await ui.send.onclick();
  assert.deepEqual(posts[1], [...past, { role: 'user', content: 'three' }]);
  assert.equal(ui.recovery.hidden, false);
  assert.equal(ui.previous.textContent, draft);
  await ui.retry.onclick();
  assert.deepEqual(history(), [...past, ...answered('three', '2', 'two', '2')]);
  assert.equal(ui.recovery.hidden, true);
});

test('several waiting drafts stay in order and are discarded one by one', async () => {
  const { ui, posts } = client(fail, fail, fail);
  let pending = ui.send.onclick();
  ui.input.value = 'three';
  await pending;
  pending = ui.send.onclick();
  ui.input.value = 'four';
  await pending;
  assert.equal(ui.previous.textContent, draft);
  await ui.retry.onclick(); // fails again: still first in line
  assert.equal(ui.previous.textContent, draft);
  assert.equal(ui.cancel.textContent, 'Discard message');
  ui.cancel.onclick();
  assert.equal(ui.previous.textContent, 'three');
  ui.cancel.onclick();
  assert.equal(ui.recovery.hidden, true);
  assert.equal(ui.input.value, 'four');
  assert.equal(posts.length, 3);
});

test('a waiting draft survives Stop and a visit to WebGPU mode', async () => {
  const { ui, posts } = client(hang);
  const pending = ui.send.onclick();
  ui.input.value = 'three';
  ui.send.onclick();
  await pending;
  assert.equal(ui.previous.textContent, draft);
  ui['mode-webgpu'].onclick();
  assert.equal(ui.recovery.hidden, true);
  ui['mode-master'].onclick();
  assert.equal(ui.recovery.hidden, false);
  assert.equal(ui.previous.textContent, draft);
  assert.equal(posts.length, 1);
});

test('each deliberate attempt has its own id; a repeated one asks for a retry', async () => {
  const { ui, posts, attempts, history } = client(
    () => ({ ok: false, status: 409, json: async () => ({ error: 'This attempt was already received' }) }),
    () => stream(token, done),
  );
  await ui.send.onclick();
  assert.equal(ui.status.innerHTML, 'Local model unreachable');
  assert.equal(ui.input.value, draft);
  assert.equal(posts.length, 1);
  await ui.retry.onclick();
  assert.match(attempts[0], /^[0-9a-f]{32}$/);
  assert.notEqual(attempts[0], attempts[1]);
  assert.equal(history().length, past.length + 2);
});

test('Stop aborts a pending request without adding placeholders', async () => {
  const { ui, history } = client(signal => new Promise((_, reject) => {
    signal.addEventListener('abort', () => reject(new Error('stopped')));
  }));
  const pending = ui.send.onclick();
  assert.equal(ui.send.disabled, false);
  ui.send.onclick();
  await pending;
  assert.equal(ui.input.value, draft);
  assert.deepEqual(history(), past);
  assert.equal(ui.send.title, 'Send');
});

test('Enter resubmits the edited draft and clears the previous retry action', async () => {
  const { ui, posts, history } = client(
    () => ({ ok: false, status: 429 }),
    () => stream(token, done),
  );
  await ui.send.onclick();
  ui.input.value = 'edited';
  ui.input.keydown({ key: 'Enter', preventDefault() {} });
  await new Promise(resolve => setTimeout(resolve, 0));
  ui.retry.onclick();
  assert.equal(posts.length, 2);
  assert.deepEqual(posts[1], [...past, { role: 'user', content: 'edited' }]);
  assert.equal(history().length, past.length + 2);
});

test('Stop keeps an answer that already started', async () => {
  const { ui, history } = client(signal => {
    let sent = false;
    return { ok: true, body: { getReader: () => ({
      read() {
        if (!sent) { sent = true; return Promise.resolve({ value: new TextEncoder().encode(token) }); }
        return new Promise((_, reject) => signal.addEventListener('abort', () => reject(new Error('stopped'))));
      },
    }) } };
  });
  const pending = ui.send.onclick();
  await new Promise(resolve => setTimeout(resolve, 0));
  ui.send.onclick();
  await pending;
  assert.deepEqual(history(), [...past, prompt, { role: 'assistant', content: '2' }]);
  assert.equal(ui.input.value, '');
  assert.notEqual(ui.recovery.hidden, false);
});

test('the newest readiness probe wins, whatever the reply order', async () => {
  const pending = [];
  probes = opts => new Promise(resolve => pending.push([opts.headers.Authorization, resolve]));
  try {
    const { ui } = client();
    ui.key.value = 'wron';
    ui.key.oninput();
    ui.key.value = 'right';
    ui.key.oninput();
    for (const [auth, resolve] of pending) {
      resolve(auth === 'Bearer right'
        ? { status: 200, json: async () => ({ data: [{ id: 'mock' }] }) }
        : { status: 401 });
      await new Promise(done => setTimeout(done, 0));
    }
    assert.match(ui.status.innerHTML, /Master ready/);
  } finally {
    probes = null;
  }
});

test('editing the key while generating keeps the generating status', async () => {
  const { ui } = client(signal => new Promise((_, reject) => {
    signal.addEventListener('abort', () => reject(new Error('stopped')));
  }));
  const pending = ui.send.onclick();
  ui.key.oninput();
  await new Promise(resolve => setTimeout(resolve, 0));
  assert.match(ui.status.innerHTML, /Generating/);
  ui.send.onclick();
  await pending;
});

// A stand-in for the transformers.js runtime. WebGPU mode runs the real page
// code; only the import from the CDN is replaced.
async function webGpuClient({ load = async () => {}, answer }) {
  const devices = [];
  const runtime = {
    env: {},
    InterruptableStoppingCriteria: class { interrupt() { this.stopped = true; } },
    TextStreamer: class { constructor(_, opts) { this.write = opts.callback_function; } },
    pipeline: async (_, model, { device }) => {
      devices.push(device);
      await load();
      return Object.assign((_, opts) => answer(device, opts), { tokenizer: {} });
    },
  };
  const source = script.replace('await import(CDN)', 'runtime');
  assert.notEqual(source, script);
  const element = () => ({
    value: '', textContent: '', style: {}, classList: { add() {}, remove() {}, toggle() {} },
    querySelector() {}, appendChild() {}, focus() {}, addEventListener() {},
  });
  const ui = Object.fromEntries([...html.matchAll(/ id="([^"]+)"/g)].map(m => [m[1], element()]));
  ui.model.value = 'org/model';
  const saved = new Map([['plm.mode', JSON.stringify('webgpu')]]);
  new Function('document', 'localStorage', 'fetch', 'console', 'navigator', 'runtime', source)(
    { getElementById: id => ui[id], createElement: element },
    { getItem: key => saved.get(key) ?? null, setItem: (key, val) => saved.set(key, val) },
    async () => ({ json: async () => ({ data: [] }) }),
    { error() {}, warn() {}, log() {} },
    { gpu: { requestAdapter: async () => ({}) } },
    runtime,
  );
  ui.input.value = 'two';
  return { ui, devices, history: () => JSON.parse(saved.get('plm.hist.webgpu')) };
}

test('WebGPU: Stop ends a running answer', async () => {
  const { ui, history } = await webGpuClient({
    answer: async (_, { streamer, stopping_criteria }) => {
      for (let i = 0; i < 50 && !stopping_criteria.stopped; i++) {
        streamer.write('x');
        await new Promise(resolve => setTimeout(resolve, 2));
      }
    },
  });
  const pending = ui.send.onclick();
  await new Promise(resolve => setTimeout(resolve, 20));
  assert.ok(!ui.send.disabled);
  ui.send.onclick();
  await pending;
  assert.ok(history()[1].content.length < 50);
});

test('WebGPU: Stop while the model loads skips the answer', async () => {
  let loaded;
  let answers = 0;
  const { ui, history } = await webGpuClient({
    load: () => new Promise(resolve => { loaded = resolve; }),
    answer: async () => { answers++; },
  });
  const pending = ui.send.onclick();
  await new Promise(resolve => setTimeout(resolve, 5));
  ui.send.onclick();
  assert.match(ui.status.innerHTML, /Stopping/);
  loaded();
  await pending;
  assert.equal(answers, 0);
  assert.match(history()[1].content, /stopped/);
});

test('WebGPU: a failed GPU session is retried on the CPU, without its text', async () => {
  const { ui, devices, history } = await webGpuClient({
    answer: async (device, { streamer }) => {
      streamer.write(device === 'webgpu' ? 'broken' : 'fine');
      if (device === 'webgpu') throw new Error('no adapter');
    },
  });
  await ui.send.onclick();
  assert.deepEqual(devices, ['webgpu', 'wasm']);
  assert.equal(history()[1].content, 'fine');
});
