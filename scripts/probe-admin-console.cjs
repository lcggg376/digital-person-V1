// Real Chromium acceptance against a disposable local BFF and PostgreSQL schema.
// Run after scripts/build-admin-release.ps1, with the project database started.
const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const readline = require('node:readline');
const { setTimeout: delay } = require('node:timers/promises');
const { parseArgs } = require('node:util');

const root = path.resolve(__dirname, '..');
const primary = 'admin-probe-primary.md';
const retry = 'admin-probe-retry.md';
const oldQuestion = '验收旧站的同址会话';
const oldReply = '这条回复用于验证旧站会话保留。';
const primaryText = '固定验收资料。应能在索引完成后阅读正文。';
const reviewTitle = '验收知识点：索引后的原文';
const modes = ['知识管线', 'Agent', '学习', '语音', '人格'];
const terminal = new Set(['succeeded', 'partially_succeeded', 'failed', 'cancelled']);

function cli() {
  return parseArgs({ options: {
    'legacy-build': { type: 'string' },
    'learning-build': { type: 'string' },
    'admin-build': { type: 'string' },
    'browser': { type: 'string' },
    'python': { type: 'string' },
    'help': { type: 'boolean' },
  } }).values;
}

async function exists(file) {
  try { await fs.access(file); return true; } catch { return false; }
}

async function getBuilds(options) {
  const learning = path.resolve(options['learning-build'] || path.join(root, 'digital-client/build/web'));
  const admin = path.resolve(options['admin-build'] || path.join(root, 'digital-admin/dist'));
  const legacy = path.resolve(options['legacy-build'] || path.join(root, '.cache/admin-legacy-web'));
  assert.notEqual(legacy, learning, 'Use a separate previous Flutter build for legacy acceptance');
  for (const file of [
    path.join(legacy, 'index.html'), path.join(legacy, 'sqlite3.wasm'), path.join(legacy, 'drift_worker.js'),
    path.join(learning, 'index.html'), path.join(admin, 'index.html'), path.join(admin, 'conversation_bridge.dart.js'),
  ]) {
    assert.ok(await exists(file), `Missing ${file}. Build the release or provide an existing build directory.`);
  }
  return { legacy, learning, admin };
}

async function browserExecutable(explicit) {
  const roots = [process.env.PROGRAMFILES, process.env['PROGRAMFILES(X86)']].filter(Boolean);
  const defaults = roots.flatMap((directory) => [
    path.join(directory, 'Google/Chrome/Application/chrome.exe'),
    path.join(directory, 'Microsoft/Edge/Application/msedge.exe'),
  ]);
  for (const file of [explicit, process.env.CHROMIUM_EXECUTABLE, ...defaults].filter(Boolean)) {
    if (await exists(file)) return file;
  }
  return undefined;
}

async function waitForSite(origin, pathname, status) {
  const deadline = Date.now() + 20_000;
  while (Date.now() < deadline) {
    try {
      const response = await fetch(origin + pathname, { signal: AbortSignal.timeout(1800) });
      if (response.status === status) return;
    } catch { /* The fixture process may still be binding its listener. */ }
    await delay(150);
  }
  throw new Error(`The fixture site did not return ${status} for ${pathname}`);
}

async function fixture(options, builds, directory) {
  const python = options.python || process.env.ADMIN_PROBE_PYTHON || path.join(
    root, process.platform === 'win32' ? 'digital-backend/.venv/Scripts/python.exe' : 'digital-backend/.venv/bin/python',
  );
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.toUpperCase().startsWith('DIGITAL_')));
  env.PYTHONPATH = path.join(root, 'digital-backend');
  const args = ['-u', path.join(__dirname, 'admin-release-test-support.py'),
    '--runtime', directory, '--legacy-build', builds.legacy, '--learning-build', builds.learning,
    '--admin-build', builds.admin];
  if (options.voiceText) args.push('--voice-text', options.voiceText);
  const processHandle = spawn(python, args, { cwd: root, env, windowsHide: true });
  processHandle.stdin.on('error', () => {});
  let recentErrors = '';
  processHandle.stderr.on('data', (chunk) => { recentErrors = (recentErrors + chunk.toString()).slice(-7000); });
  const exited = new Promise((resolve) => {
    processHandle.once('exit', (code) => resolve({ code }));
    processHandle.once('error', (error) => resolve({ error }));
  });
  const lines = readline.createInterface({ input: processHandle.stdout });
  const ready = new Promise((resolve) => {
    lines.on('line', (line) => {
      try {
        const message = JSON.parse(line);
        if (message.event === 'starting') resolve(message);
      } catch { /* Worker output is diagnostic only. */ }
    });
  });
  async function close() {
    processHandle.stdin.end('stop\n');
    const timeout = 60_000;
    const outcome = await Promise.race([exited, delay(timeout, null, { ref: false })]);
    if (outcome === null) {
      processHandle.kill();
      throw new Error(`The test fixture did not shut down within ${timeout / 1000} seconds`);
    }
    if (outcome.error || outcome.code !== 0) {
      throw new Error(`Fixture process exited unsuccessfully\n${recentErrors}`, { cause: outcome.error });
    }
  }
  const start = await Promise.race([ready, exited, delay(90_000, null, { ref: false })]);
  if (!start?.origin) {
    processHandle.stdin.end('stop\n');
    throw new Error(`Could not start the isolated fixture\n${recentErrors}`, { cause: start?.error });
  }
  async function requestFixture(command, event, timeout = 20_000) {
    let listener;
    const received = new Promise((resolve) => {
      listener = (line) => {
        try {
          const message = JSON.parse(line);
          if (message.event === event) resolve(message);
        } catch { /* Worker output is diagnostic only. */ }
      };
      lines.on('line', listener);
    });
    processHandle.stdin.write(`${command}\n`);
    try {
      const message = await Promise.race([received, delay(timeout, null, { ref: false })]);
      if (message?.error) throw new Error(`Fixture ${command} failed: ${message.error}`);
      return message;
    } finally { lines.off('line', listener); }
  }
  return {
    origin: start.origin,
    databaseDiagnostics() {
      return recentErrors.split(/\r?\n/).filter((line) => line.startsWith('Fixture database failure:'));
    },
    async activate() {
      processHandle.stdin.write('release\n');
      await waitForSite(start.origin, '/admin/', 200);
    },
    async sampleMemory() {
      return (await requestFixture('sample', 'memory', 5000))?.peak_bytes ?? null;
    },
    async seedReview(documentId) {
      const suggestion = await requestFixture(`seed-review ${documentId}`, 'seed-review');
      assert.ok(suggestion?.id && suggestion.block_id, 'The isolated suggestion was not published');
      return suggestion;
    },
    close,
  };
}

function menu(page, resource = '') {
  const pathname = resource ? `/admin/${resource}` : '/admin/';
  return page.locator(`a[href="${pathname}"]`).first();
}

function action(page, name) {
  return page.getByRole('link', { name, exact: true });
}

function button(page, name) {
  return page.getByRole('button', { name, exact: true });
}

async function readWithRetry(page, expected) {
  const retry = button(page, '重试读取').first();
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const loaded = await expected.waitFor({ timeout: 5000 }).then(() => true, () => false);
    if (loaded) return;
    if (await retry.isVisible()) await retry.click();
  }
  await expected.waitFor();
}

async function getWhenAvailable(page, url) {
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const response = await page.request.get(url);
    if (response.status() !== 503 || attempt === 2) return response;
    await delay(1000);
  }
}

function taskPath(id) { return `/admin/jobs/${id}/show`; }

async function taskStatus(page, id, expected, timeout = 70_000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const response = await page.request.get(`/api/v1/admin/jobs/${id}`);
    if (response.status() === 503) {
      await delay(1000);
      continue;
    }
    assert.equal(response.status(), 200);
    const job = await response.json();
    if (terminal.has(job.status)) {
      if (job.status !== expected) {
        const items = await page.request.get(`/api/v1/admin/jobs/${id}/items`);
        const entries = items.ok() ? (await items.json()).items : [];
        const errors = entries.filter((item) => item.error).map((item) => ({ module: item.module, error: item.error }));
        throw new Error(`Task ${id} returned ${job.status} rather than ${expected}\n${JSON.stringify({ error: job.error, items: errors })}`);
      }
      return job;
    }
    await delay(500);
  }
  throw new Error(`Task ${id} did not reach ${expected}`);
}

async function waitForLegacyHome(page) {
  await page.locator('flt-glass-pane').waitFor({ state: 'attached', timeout: 60_000 });
  const semantics = page.locator('flt-semantics-placeholder');
  if (await semantics.count()) await semantics.evaluate((element) => element.click());
  await page.getByRole('button', { name: '新建会话', exact: true })
    .and(page.locator(':not([aria-disabled="true"]):not([disabled])')).waitFor({ timeout: 60_000 });
}

async function seedConversation(page, origin) {
  await page.goto(`${origin}/`);
  await waitForLegacyHome(page);
  await page.getByRole('button', { name: /^(?:文字输入|也可以打字和小七聊)/ }).click();
  const input = page.locator('textarea');
  const send = page.getByRole('button', { name: /^发送(?: 发送)?$/ });
  const readyToSend = send.and(page.locator(':not([aria-disabled="true"]):not([disabled])'));
  for (let attempt = 0; attempt < 2; attempt += 1) {
    if (await input.inputValue() !== oldQuestion) {
      await input.click();
      await page.keyboard.press(process.platform === 'darwin' ? 'Meta+A' : 'Control+A');
      await page.keyboard.insertText(oldQuestion);
    }
    try {
      await readyToSend.waitFor({ timeout: 15_000 });
      assert.equal(await input.inputValue(), oldQuestion);
      break;
    } catch (error) {
      if (attempt === 1 || await input.inputValue() === oldQuestion) throw error;
    }
  }
  await send.click();
  const reply = page.getByText(oldReply, { exact: false }).first();
  await reply.waitFor({ timeout: 45_000 });
  await page.getByText('正在保存消息…', { exact: true }).waitFor({ state: 'hidden', timeout: 30_000 });
  await page.reload();
  await waitForLegacyHome(page);
  const archivedReply = page.getByRole('group', { name: `小七 ${oldReply}`, exact: true });
  if (!await archivedReply.isVisible()) {
    const openHistory = page.getByRole('button', { name: '对话记录', exact: true });
    if (await openHistory.isVisible()) await openHistory.click();
  }
  await archivedReply.waitFor({ timeout: 45_000 });
}

async function verifyOldConversation(page, origin) {
  await page.goto(`${origin}/admin/conversations`);
  const conversation = page.getByRole('row').filter({ hasText: oldQuestion });
  const persistedReply = page.getByText(oldReply, { exact: true });
  let phase = 'list';
  try {
    await readWithRetry(page, conversation);
    await conversation.click();
    phase = 'detail';
    await readWithRetry(page, persistedReply);
    const deepLink = page.url();
    phase = 'reload';
    await page.reload();
    await readWithRetry(page, persistedReply);
    assert.equal(page.url(), deepLink);
    return deepLink;
  }
  catch (error) {
    const diagnostic = await page.evaluate(async ({ expectedReply, list }) => {
      const started = Date.now();
      const bridge = window.xiaoqiAdminConversations;
      if (!bridge) return { bridge: 'unavailable', isolated: crossOriginIsolated };
      const retry = list ? bridge.listConversations({ page: 1, perPage: 25 })
        : bridge.readConversation(location.pathname.split('/').at(-2));
      const result = await Promise.race([retry, new Promise((resolve) => setTimeout(resolve, 12_000))]);
      return { elapsedMs: Date.now() - started, isolated: crossOriginIsolated,
        error: result?.error, total: result?.total, turns: result?.turns?.length,
        hasReply: result?.turns?.some((turn) => turn.assistantText === expectedReply),
        timedOut: result === undefined };
    }, { expectedReply: oldReply, list: phase === 'list' }).catch((failure) => ({ attempted: false, error: failure.message }));
    throw new Error(`Old conversation ${phase} failed: ${JSON.stringify(diagnostic)}`, { cause: error });
  }
}

async function chooseUpload(page, name) {
  await menu(page, 'documents').click();
  await action(page, '导入资料').click();
  await page.locator('input[type=file]').setInputFiles({
    name, mimeType: 'text/markdown', buffer: Buffer.from(`# ${name}\n\n${primaryText}\n`),
  });
}

async function upload(page, name) {
  await chooseUpload(page, name);
  const receipt = page.waitForResponse((response) => new URL(response.url()).pathname === '/api/v1/admin/jobs/ingestion'
    && response.request().method() === 'POST');
  await button(page, '提交导入').click();
  const response = await receipt;
  assert.equal(response.status(), 202);
  const job = await response.json();
  await page.waitForURL(`**${taskPath(job.id)}`);
  return job;
}

async function ingestWithRecovery(page, origin) {
  const ingestion = `${origin}/api/v1/admin/jobs/ingestion`;
  const keys = [];
  let id;
  let polls = 0;
  const poll = async (route) => {
    polls += 1;
    if (polls === 2) await route.abort('connectionreset');
    else await route.continue();
  };
  const lost = async (route) => {
    keys.push((await route.request().allHeaders())['idempotency-key']);
    if (keys.length > 1) return route.continue();
    const response = await route.fetch();
    assert.equal(response.status(), 202);
    id = (await response.json()).id;
    await page.route(`${origin}/api/v1/admin/jobs/${id}`, poll);
    await route.abort('connectionreset');
  };
  await page.route(ingestion, lost);
  try {
    await chooseUpload(page, primary);
    await button(page, '提交导入').click();
    await page.getByText(/提交结果待确认/).waitFor();
    await button(page, '提交导入').click();
    await page.waitForURL((url) => id && url.pathname === taskPath(id));
    await page.getByText(/已显示上次读取的结果/).waitFor({ timeout: 12_000 });
    const loadedAt = page.url();
    await button(page, '重试读取').click();
    const job = await taskStatus(page, id, 'succeeded');
    assert.equal(page.url(), loadedAt);
    assert.equal(keys.length, 2);
    assert.ok(keys[0]);
    assert.equal(keys[0], keys[1]);
    await page.reload();
    await readWithRetry(page, action(page, '查看资料'));
    await action(page, '查看资料').click();
    await readWithRetry(page, page.getByText(primaryText, { exact: true }));
    return { id, documentId: job.target.document_id, lostAckRecovered: true, interruptedPollRecovered: true };
  } finally {
    await page.unroute(ingestion, lost);
    if (id) await page.unroute(`${origin}/api/v1/admin/jobs/${id}`, poll);
  }
}

async function reviewKnowledge(page, server, documentId) {
  const suggestion = await server.seedReview(documentId);
  const suggestionPath = `/admin/organization-suggestions/${suggestion.id}/show`;
  const suggestionApi = `/api/v1/admin/organization-suggestions/${suggestion.id}`;
  const reviewedBody = '验收核对后保留这条知识点和已查阅的原文。';

  await action(page, '整理建议').click();
  const suggestionRow = page.getByRole('row').filter({ hasText: reviewTitle });
  await readWithRetry(page, suggestionRow);
  await suggestionRow.click();
  await page.waitForURL((url) => url.pathname === suggestionPath);
  await readWithRetry(page, action(page, '查看原文'));
  await action(page, '查看原文').click();
  await page.waitForURL((url) => url.pathname === `/admin/documents/${documentId}/show`
    && url.searchParams.get('blockId') === suggestion.block_id && url.searchParams.has('parseVersion'));
  await readWithRetry(page, page.getByText(primaryText, { exact: true }));
  await action(page, '返回').click();
  await page.waitForURL((url) => url.pathname === suggestionPath);

  // An unavailable source record should send the user back to the filtered list.
  await readWithRetry(page, action(page, '查看原文'));
  await action(page, '查看原文').click();
  await page.waitForURL((url) => url.searchParams.has('blockId'));
  const expiredSource = async (route) => route.fulfill({
    status: 404, json: { error: { code: 'SUGGESTION_NOT_FOUND', message: '整理建议不存在' } },
  });
  const sourceRequest = server.origin + suggestionApi;
  await page.route(sourceRequest, expiredSource, { times: 1 });
  await action(page, '返回').click();
  await page.waitForURL((url) => url.pathname === '/admin/organization-suggestions'
    && JSON.parse(url.searchParams.get('filter') ?? '{}').document_id === documentId);
  await readWithRetry(page, suggestionRow);
  await suggestionRow.click();
  await page.waitForURL((url) => url.pathname === suggestionPath);

  await readWithRetry(page, action(page, '查看原文'));
  await action(page, '查看原文').click();
  await page.waitForURL((url) => url.searchParams.has('blockId'));
  let releaseLookup;
  const holdLookup = new Promise((resolve) => { releaseLookup = resolve; });
  const slowSource = async (route) => {
    await holdLookup;
    await route.abort().catch(() => {});
  };
  await page.route(sourceRequest, slowSource, { times: 1 });
  try {
    const checking = page.waitForRequest(sourceRequest);
    const cancelled = page.waitForEvent('requestfailed', {
      predicate: (request) => request.url() === sourceRequest,
    });
    await action(page, '返回').click();
    await checking;
    await menu(page, 'organization-suggestions').click();
    await cancelled;
    await page.waitForURL((url) => url.pathname === '/admin/organization-suggestions');
  } finally {
    releaseLookup();
    await page.unroute(sourceRequest, slowSource);
  }
  await readWithRetry(page, suggestionRow);
  await suggestionRow.click();
  await page.waitForURL((url) => url.pathname === suggestionPath);

  await readWithRetry(page, button(page, '修改并确认'));
  await button(page, '修改并确认').click();
  await page.getByRole('textbox', { name: '内容', exact: true }).fill(reviewedBody);
  const receipt = page.waitForResponse((response) => new URL(response.url()).pathname === suggestionApi
    && response.request().method() === 'PATCH');
  await button(page, '修改并确认').click();
  const response = await receipt;
  assert.equal(response.status(), 200);
  await readWithRetry(page, page.getByText('已确认', { exact: true }));
  const persistedBody = page.getByText(reviewedBody, { exact: true });
  await readWithRetry(page, persistedBody);
  await page.reload();
  await readWithRetry(page, persistedBody);

  await action(page, '查看操作审计').click();
  await page.waitForURL((url) => url.pathname === '/admin/audit-events'
    && JSON.parse(url.searchParams.get('filter') ?? '{}').object_id === suggestion.id);
  const auditRow = page.getByRole('row').filter({ hasText: 'organization.review' });
  await readWithRetry(page, auditRow);
  await auditRow.click();
  await page.waitForURL(/\/admin\/audit-events\/[^/]+\/show$/);
  const auditId = new URL(page.url()).pathname.split('/').at(-2);
  const auditResponse = await getWhenAvailable(page, `/api/v1/admin/audit-events/${auditId}`);
  assert.ok(auditResponse.ok());
  const audit = await auditResponse.json();
  assert.equal(audit.action, 'organization.review');
  assert.equal(audit.object_id, suggestion.id);
  assert.equal(audit.status, 'succeeded');
  await readWithRetry(page, action(page, '查看操作对象'));
  await action(page, '查看操作对象').click();
  await page.waitForURL((url) => url.pathname === suggestionPath);
  return { documentId, suggestionId: suggestion.id, auditId, sourceBlockId: suggestion.block_id };
}

async function retryFromDashboard(page) {
  const first = await upload(page, retry);
  await taskStatus(page, first.id, 'failed');
  await menu(page).click();
  await readWithRetry(page, page.getByText('近期失败', { exact: true }));
  await page.getByText('近期失败', { exact: true }).locator('..').getByRole('link', { name: '查看' }).click();
  const failedTask = page.getByRole('row').filter({ hasText: first.id });
  const indexingError = page.getByText(/受控的索引阶段故障/).first();
  await readWithRetry(page, failedTask);
  await failedTask.click();
  await readWithRetry(page, indexingError);
  const receipt = page.waitForResponse((response) => new URL(response.url()).pathname === `/api/v1/admin/jobs/${first.id}/retry`
    && response.request().method() === 'POST');
  await button(page, '提交索引重试').click();
  const response = await receipt;
  assert.equal(response.status(), 202);
  const second = await response.json();
  assert.notEqual(second.id, first.id);
  assert.equal(second.target.document_id, first.target.document_id);
  await page.waitForURL(`**${taskPath(second.id)}`);
  await taskStatus(page, second.id, 'succeeded');
  if (await action(page, '查看原失败任务').count()) await action(page, '查看原失败任务').click();
  else await action(page, '返回').click();
  await page.waitForURL(`**${taskPath(first.id)}`);
  await readWithRetry(page, indexingError);
  return { oldId: first.id, retryId: second.id, documentId: second.target.document_id };
}

async function rebuildSelected(page, documentIds) {
  await menu(page, 'documents').click();
  const firstDocument = page.getByRole('checkbox', { name: `选择资料 ${primary}`, exact: true });
  await readWithRetry(page, firstDocument);
  await firstDocument.check();
  await page.getByRole('checkbox', { name: `选择资料 ${retry}`, exact: true }).check();
  await action(page, '重建所选资料（2）').click();
  await page.getByText('待重建资料（2）', { exact: true }).waitFor();
  const receipt = page.waitForResponse((response) => new URL(response.url()).pathname === '/api/v1/admin/jobs/rebuild'
    && response.request().method() === 'POST');
  await button(page, '提交重建').click();
  const response = await receipt;
  assert.equal(response.status(), 202);
  const { id } = await response.json();
  await page.waitForURL(`**${taskPath(id)}`);
  await taskStatus(page, id, 'succeeded');
  const items = await getWhenAvailable(page, `/api/v1/admin/jobs/${id}/items`);
  const result = await items.json();
  assert.equal(result.total, 2);
  assert.deepEqual(new Set(result.items.map((row) => row.document_id)), new Set(documentIds));
  assert.ok(result.items.every((row) => row.status === 'succeeded' && row.parse_version));
  await readWithRetry(page, action(page, '查看资料').first());
  return { id, documentIds };
}

async function observeIngestion(page, adminId) {
  const response = await page.request.post('/api/v1/admin/jobs/ingestion', {
    headers: { Origin: new URL(page.url()).origin, 'Idempotency-Key': randomUUID(), 'X-Admin-Request': '1' },
    multipart: { file: { name: 'admin-probe-concurrent.md', mimeType: 'text/markdown',
      buffer: Buffer.from('# 并行入库\n\n整体评测时仍可处理本份固定资料。\n') } },
  });
  assert.equal(response.status(), 202);
  const receipt = await response.json();
  const samples = [];
  const deadline = Date.now() + 70_000;
  while (Date.now() < deadline) {
    const [ingestResponse, adminResponse, healthResponse] = await Promise.all([
      page.request.get(`/api/v1/admin/jobs/${receipt.id}`),
      page.request.get(`/api/v1/admin/jobs/${adminId}`),
      page.request.get('/api/v1/admin/runtime-health/current'),
    ]);
    const statuses = [ingestResponse.status(), adminResponse.status(), healthResponse.status()];
    assert.ok(statuses.every((status) => status === 200 || status === 503), `Unexpected concurrent read status ${statuses}`);
    if (statuses.includes(503)) {
      await delay(1000);
      continue;
    }
    const [ingest, management, health] = await Promise.all([
      ingestResponse.json(), adminResponse.json(), healthResponse.json(),
    ]);
    samples.push({ at: new Date().toISOString(), management: management.status,
      ingestion: ingest.status, stage: ingest.stage,
      worker: health.services.find((service) => service.id === 'worker')?.status ?? null });
    if (terminal.has(ingest.status)) {
      assert.equal(ingest.status, 'succeeded', JSON.stringify(ingest.error));
      return {
        id: receipt.id, managementTaskId: adminId, samples,
        observedProgressDuringManagement: samples.some((sample) =>
          ['queued', 'running'].includes(sample.management) && sample.worker === 'ok'
          && ['running', 'succeeded'].includes(sample.ingestion)),
      };
    }
    await delay(650);
  }
  throw new Error('Concurrent ingestion did not reach a terminal state');
}

async function evaluateModules(page, selection, { observe = false } = {}) {
  await menu(page, 'evaluation-reports').click();
  await action(page, '发起整体评测').click();
  for (const name of modes) {
    const checkbox = page.getByRole('checkbox', { name, exact: true });
    assert.equal(await checkbox.isChecked(), true, `Default module ${name} should be selected`);
    if (selection && !selection.includes(name)) await checkbox.uncheck();
  }
  await page.getByText('受控模式', { exact: true }).waitFor();
  const receipt = page.waitForResponse((response) => new URL(response.url()).pathname === '/api/v1/admin/jobs/evaluation'
    && response.request().method() === 'POST');
  await button(page, '发起整体评测').click();
  const response = await receipt;
  assert.equal(response.status(), 202);
  const { id } = await response.json();
  await page.waitForURL(`**${taskPath(id)}`);
  const [job, concurrentIngestion] = await Promise.all([
    taskStatus(page, id, 'succeeded', 240_000),
    observe ? observeIngestion(page, id) : Promise.resolve(null),
  ]);
  assert.equal(job.target.model_mode, 'controlled');
  await readWithRetry(page, action(page, '查看评测报告'));
  await action(page, '查看评测报告').click();
  await readWithRetry(page, page.getByText('模块与用例', { exact: true }));
  const record = await getWhenAvailable(page, `/api/v1/admin/evaluation-reports/${job.result.report_id}`);
  const report = await record.json();
  assert.equal(report.job_id, id);
  assert.deepEqual(report.modules.map((item) => item.module), job.target.modules);
  assert.equal(report.modules.length, selection?.length ?? modes.length);
  await action(page, '查看执行任务').click();
  await page.waitForURL(`**${taskPath(id)}`);
  return { id, reportId: report.id, modules: job.target.modules, concurrentIngestion };
}

async function verifyDeleteReadback(page, server, documentId) {
  const documentPath = `/api/v1/admin/documents/${documentId}`;
  const cleanupPath = `/api/v1/admin/deletion-cleanups/${documentId}`;
  await page.goto(`/admin/documents/${documentId}/show`);
  const remove = button(page, '删除此资料');
  await readWithRetry(page, remove);
  await page.route(server.origin + documentPath, async (route) => {
    if (route.request().method() !== 'DELETE') return route.fallback();
    assert.ok((await route.fetch()).ok());
    await route.abort('connectionreset');
  });
  await remove.click();
  await button(page, '确认删除').click();
  const pending = page.getByText('请求结果待确认，请先核对状态。', { exact: true });
  await pending.waitFor();
  assert.ok(await remove.isDisabled());
  await page.route(server.origin + cleanupPath, async (route) => route.fulfill({
    status: 503, json: { error: { code: 'KNOWLEDGE_STORAGE', message: '暂时无法核对清理状态' } },
  }), { times: 1 });
  await button(page, '核对状态').click();
  await page.getByText(/核对清理状态失败/).waitFor();
  assert.ok(await pending.isVisible());
  assert.ok(await remove.isDisabled());
  await button(page, '核对状态').click();
  await page.waitForURL(`**/admin/deletion-cleanups/${documentId}/show`);
  const cleanup = await getWhenAvailable(page, cleanupPath);
  assert.ok(cleanup.ok());
  return { documentId, lostAckRecovered: true, readbackFailureRecovered: true };
}

async function run() {
  const options = cli();
  if (options.help) {
    console.log('node scripts/probe-admin-console.cjs [--legacy-build DIR] [--learning-build DIR] [--admin-build DIR] [--browser EXE] [--python EXE]');
    console.log('Start the local PostgreSQL and build the combined release first. Save its offline Flutter predecessor at .cache/admin-legacy-web or supply --legacy-build.');
    console.log('Set ADMIN_RELEASE_TEST_CONNECTION_FILE to a project-local connection file to use another loopback PostgreSQL.');
    return;
  }
  const builds = await getBuilds(options);
  const runFolder = path.join(root, '.cache/admin-release-probe', randomUUID());
  await fs.mkdir(runFolder, { recursive: true });
  console.log(`Admin acceptance evidence ${runFolder}`);
  const { chromium } = require(process.env.PLAYWRIGHT_MODULE || path.join(os.homedir(), '.codex/skills/gstack/node_modules/playwright'));
  const server = await fixture(options, builds, runFolder);
  let browser;
  let page;
  let usingLegacy = true;
  let failure;
  const browserDiagnostics = [];
  try {
    await waitForSite(server.origin, '/health', 200);
    await waitForSite(server.origin, '/admin/', 404);
    browser = await chromium.launchPersistentContext(path.join(runFolder, 'profile'), {
      executablePath: await browserExecutable(options.browser), headless: true,
      baseURL: server.origin, viewport: { width: 1440, height: 960 },
      serviceWorkers: 'block', args: ['--disable-background-networking'],
    });
    await browser.route('**/*', async (route) => {
      const url = new URL(route.request().url());
      if (url.origin === server.origin) return route.continue();
      if (usingLegacy && /^http:\/\/(127\.0\.0\.1|localhost):8000$/.test(url.origin) && url.pathname.startsWith('/api/')) {
        const headers = await route.request().allHeaders();
        delete headers.host;
        headers.origin = server.origin;
        const response = await route.fetch({ url: server.origin + url.pathname + url.search, headers });
        return route.fulfill({ response, headers: { ...response.headers(), 'access-control-allow-origin': server.origin } });
      }
      return route.abort('blockedbyclient');
    });
    const oldPage = browser.pages()[0] ?? await browser.newPage();
    page = oldPage;
    oldPage.setDefaultTimeout(20_000);
    await seedConversation(oldPage, server.origin);
    const releasePage = await browser.newPage();
    page = releasePage;
    usingLegacy = false;
    await server.activate();
    page.setDefaultTimeout(20_000);
    page.on('dialog', (dialog) => dialog.accept());
    page.on('pageerror', (error) => browserDiagnostics.push(error.message));
    page.on('console', (message) => {
      if (message.type() === 'error' || message.text().startsWith('history trace:')) {
        browserDiagnostics.push(message.text());
      }
    });
    page.on('requestfailed', (request) => {
      if (new URL(request.url()).origin === server.origin) {
        browserDiagnostics.push(`${request.method()} ${request.url()} ${request.failure()?.errorText}`);
      }
    });
    page.on('response', (response) => {
      const { pathname } = new URL(response.url());
      if (pathname === '/sqlite3.wasm' || pathname === '/drift_worker.js' || pathname === '/admin/conversation_bridge.dart.js') {
        browserDiagnostics.push(`${response.status()} ${pathname} ${response.headers()['content-type']}`);
      }
    });

    console.log('Checking previously saved browser history');
    const historyFailures = [];
    const checkHistory = async (stage) => {
      try { return await verifyOldConversation(page, server.origin); }
      catch (error) {
        browserDiagnostics.push(`${stage}: ${error.message}`);
        historyFailures.push(`${stage}: ${error.message}`);
        console.error(historyFailures.at(-1));
        return null;
      }
    };
    const conversation = await checkHistory('old tab open');
    // The first check reads SQLite and survives a reload before the writer tab is closed.
    console.log('Checking retained browser history after closing the old tab');
    await oldPage.close();
    const closedLegacyConversation = await checkHistory('old tab closed');
    if (conversation && closedLegacyConversation) assert.equal(closedLegacyConversation, conversation);
    console.log('Checking ingestion and recovery');
    const ingestion = await ingestWithRecovery(page, server.origin);
    console.log('Checking knowledge review and object-linked audit navigation');
    const knowledgeReview = await reviewKnowledge(page, server, ingestion.documentId);
    const retryResult = await retryFromDashboard(page);
    console.log('Checking selected batch rebuild');
    const batch = await rebuildSelected(page, [ingestion.documentId, retryResult.documentId]);
    console.log('Checking selected and complete controlled evaluation');
    const selectedEvaluation = await evaluateModules(page, ['Agent']);
    const beforeCompleteEvaluation = await server.sampleMemory();
    const completeEvaluation = await evaluateModules(page, undefined, { observe: true });
    const afterCompleteEvaluation = await server.sampleMemory();
    console.log('Checking deletion recovery after a lost receipt and failed readback');
    const deletion = await verifyDeleteReadback(page, server, retryResult.documentId);
    await fs.writeFile(path.join(runFolder, 'result.json'), JSON.stringify({
      origin: server.origin, builds, conversation, ingestion, knowledgeReview, retry: retryResult, batch,
      selectedEvaluation, completeEvaluation, deletion,
      closedLegacyConversation, historyFailures,
      databaseDiagnostics: server.databaseDiagnostics(),
      peakWorkingSet: {
        scope: 'Fixture BFF and its in-process Workers, excluding ingestion child processes',
        beforeCompleteEvaluation, afterCompleteEvaluation,
      },
    }, null, 2));
    assert.deepEqual(historyFailures, [], 'Both release history reads must pass');
  } catch (error) {
    failure = error;
    if (page) {
      await page.screenshot({ path: path.join(runFolder, 'failure.png') }).catch(() => {});
      const snapshot = await page.locator('body').ariaSnapshot({ timeout: 3000 }).catch(() => '');
      const diagnostics = [...browserDiagnostics, ...server.databaseDiagnostics()];
      await fs.writeFile(path.join(runFolder, 'failure.txt'), `${error.stack}\n\n${snapshot}\n\n${diagnostics.join('\n')}`);
    }
    throw error;
  } finally {
    await browser?.close();
    await server.close().catch((error) => {
      if (!failure) throw error;
      console.error(error.message);
    });
  }
}

module.exports = { browserExecutable, fixture, waitForLegacyHome };

if (require.main === module) {
  run().catch((error) => { console.error(error); process.exitCode = 1; });
}
