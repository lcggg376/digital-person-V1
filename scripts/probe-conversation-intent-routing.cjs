// Chromium acceptance of the learning entry point against an isolated release BFF.
// Scoped generation uses a deterministic browser stub. Candidate selection, scope
// validation, the original question, and persisted task state use the real BFF.
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { parseArgs } = require('node:util');
const { browserExecutable, fixture, waitForLegacyHome } = require('./probe-admin-console.cjs');

const root = path.resolve(__dirname, '..');
const title = '意图冒烟资料.md';
const originalText = '固定验收原文：先准备好资料，再选择明确范围。';
const ordinary = '用一句话介绍纸飞机';
const ordinaryAnswer = '这条回复用于验证旧站会话保留。';
const question = '请根据《意图冒烟资料.md》回答，并给原文出处';
const lessonRequest = '带我学《意图冒烟资料.md》';
const sourceQuestion = '引用哪一句';
const pauseLesson = '先聊会儿';
const resumeLesson = '接着刚才学';
const draftAnswer = '我选 B';
const oralDraft = '复核前要先确认资料范围。';
const examQuestion = '复核前需要先确认什么？';
const task = '重建这份资料的索引';
const confirmTask = '请重建《意图冒烟资料.md》的索引';
const recordedReply = '验收回答：检索前应选择明确范围。';
const routePath = '/api/v1/chat/intent';
const replyPath = '/api/v1/chat/respond';
const scopePath = '/api/v1/knowledge/scopes/validate';
const rebuildPath = '/api/v1/admin/jobs/rebuild';
const safeMethod = /^(?:GET|HEAD|OPTIONS)$/;

async function seedMaterial(request, origin) {
  const submitted = await request.post('/api/v1/admin/jobs/ingestion', {
    headers: { Origin: origin, 'X-Admin-Request': '1', 'Idempotency-Key': randomUUID() },
    multipart: {
      file: { name: title, mimeType: 'text/markdown', buffer: Buffer.from(originalText) },
    },
  });
  assert.equal(submitted.status(), 202, await submitted.text());
  const job = await submitted.json();
  const deadline = Date.now() + 60_000;
  for (;;) {
    const response = await request.get(`/api/v1/admin/jobs/${job.id}`);
    assert.ok(response.ok(), await response.text());
    const current = await response.json();
    if (current.status === 'succeeded') {
      const material = await request.get(`/api/v1/admin/documents/${job.target.document_id}/content`);
      assert.ok(material.ok(), await material.text());
      const block = (await material.json()).items.find(({ text }) => text === originalText);
      assert.ok(block, 'Expected indexed paragraph in the isolated fixture');
      return {
        document_id: block.document_id,
        parse_version: block.parse_version,
        block_id: block.id,
        display_name: title,
        locator: block.locator,
      };
    }
    assert.ok(['queued', 'running'].includes(current.status) && Date.now() < deadline,
      `Fixture material did not become ready: ${JSON.stringify(current.error)}`);
    await delay(500);
  }
}

function button(page, name) {
  return page.getByRole('button', { name, exact: typeof name === 'string' }).first();
}

function rebuildPreview(page) {
  return page.getByText(/^重建索引 · 打开资料详情后/).and(page.locator('span'));
}

async function sendQuestion(page, text, { assessment = false } = {}) {
  const toggle = button(page, /^文字输入|^也可以打字和小七聊/);
  if (await toggle.isVisible()) await toggle.click();
  const input = assessment
    ? page.getByRole('textbox', { name: /可以追问，答案将在题卡确认/ })
    : page.locator('textarea').first();
  await input.waitFor({ state: 'attached' });
  await input.click();
  await page.keyboard.press(process.platform === 'darwin' ? 'Meta+A' : 'Control+A');
  await page.keyboard.insertText(text);
  const send = page.getByRole('button', { name: /^发送(?: 发送)?$/ })
    .and(page.locator(':not([aria-disabled="true"]):not([disabled])')).first();
  assert.equal(await (assessment ? page.locator('textarea:focus') : input).inputValue(), text);
  await send.waitFor();
  const started = performance.now();
  await send.click();
  return started;
}

async function checkSource(page, anchor, waitForResponse) {
  const [decision] = await Promise.all([
    waitForResponse(routePath), sendQuestion(page, sourceQuestion),
  ]);
  assert.equal((await decision.json()).action, 'chat.source');
  const source = button(page, /^意图冒烟资料\.md/);
  const content = `/api/v1/knowledge/documents/${anchor.document_id}/content`;
  const [read] = await Promise.all([waitForResponse(content), source.click()]);
  assert.ok(read.ok(), await read.text());
  const locator = new URL(read.url()).searchParams;
  assert.equal(locator.get('blockId'), anchor.block_id);
  assert.equal(locator.get('parseVersion'), anchor.parse_version);
  await page.getByText('资料原文', { exact: true }).waitFor();
  await page.getByText(originalText, { exact: true }).first().waitFor();
  await button(page, '关闭').click();
  await page.keyboard.press('Escape');
  await source.waitFor({ state: 'hidden' });
}

async function openLearning(page, origin) {
  await page.goto(origin);
  await waitForLegacyHome(page);
}

async function showRebuildPreview(page, text) {
  const [response] = await Promise.all([
    page.waitForResponse((response) => new URL(response.url()).pathname === routePath),
    sendQuestion(page, text),
  ]);
  const result = await response.json();
  assert.equal(result.action, 'task.prepare', JSON.stringify(result));
  assert.equal(result.decision, 'preview', JSON.stringify(result));
  await rebuildPreview(page).waitFor();
}

async function confirmRebuild(context, server, anchor) {
  const page = await context.newPage();
  await page.setViewportSize({ width: 1440, height: 900 });
  await openLearning(page, server.origin);
  await button(page, /^文字输入|^也可以打字和小七聊/).waitFor();
  await showRebuildPreview(page, confirmTask);
  const [admin] = await Promise.all([
    context.waitForEvent('page'), button(page, title).click(),
  ]);
  const detail = `/admin/documents/${anchor.document_id}/show`;
  await admin.waitForURL((url) => url.pathname === detail);
  const mutations = [];
  admin.on('request', (request) => {
    const pathname = new URL(request.url()).pathname;
    if (pathname.startsWith('/api/v1/admin/') && !safeMethod.test(request.method())) {
      mutations.push(pathname);
    }
  });
  await admin.getByRole('link', { name: '重建此资料', exact: true }).click();
  await admin.getByText('待重建资料（1）', { exact: true }).waitFor();
  await admin.getByText(title).first().waitFor();
  assert.deepEqual(mutations, []);
  const [receipt] = await Promise.all([
    admin.waitForResponse((response) => new URL(response.url()).pathname === rebuildPath &&
      response.request().method() === 'POST'),
    button(admin, '提交重建').click(),
  ]);
  assert.equal(receipt.status(), 202, await receipt.text());
  const { id, type } = await receipt.json();
  assert.equal(type, 'knowledge_rebuild');
  assert.ok(id);
  assert.deepEqual(receipt.request().postDataJSON().document_ids, [anchor.document_id]);
  assert.deepEqual(mutations, [rebuildPath]);
  await admin.waitForURL((url) => url.pathname === `/admin/jobs/${id}/show`);
  const persisted = await admin.request.get(`/api/v1/admin/jobs/${id}`);
  assert.ok(persisted.ok(), await persisted.text());
  assert.equal((await persisted.json()).id, id);
  await admin.getByText(id, { exact: true }).first().waitFor();
  await admin.close();
  await page.close();
  return id;
}

async function checkVoiceRoute(page, expected) {
  const result = await page.evaluate(async () => {
    const endpoint = new URL('/api/v1/realtime', location.href);
    endpoint.protocol = endpoint.protocol === 'https:' ? 'wss:' : 'ws:';
    const socket = new WebSocket(endpoint);
    const conversation = crypto.randomUUID();
    const turn = crypto.randomUUID();
    let sequence = 0;
    let sentAt;
    const events = [];
    let decision;
    const send = (event, payload = {}, session = null) => socket.send(JSON.stringify({
      version: 1, event, session_id: session, conversation_id: conversation,
      turn_id: session ? turn : null, seq: ++sequence, command_id: crypto.randomUUID(), payload,
    }));
    return new Promise((resolve, reject) => {
      const timeout = setTimeout(() => fail(new Error('Timed out waiting for the voice decision')), 5000);
      const fail = (error) => {
        clearTimeout(timeout);
        socket.close();
        reject(error);
      };
      socket.addEventListener('error', () => fail(new Error('Voice socket failed')));
      socket.addEventListener('open', () => send('session.init', { capabilities: ['intent_routing'] }));
      socket.addEventListener('message', ({ data }) => {
        const message = JSON.parse(data);
        const { event, payload } = message;
        events.push(event);
        if (event === 'session.ready') {
          if (!payload.capabilities.includes('intent_routing')) {
            fail(new Error('Voice intent was not negotiated'));
            return;
          }
          send('voice.start', {}, message.session_id);
        } else if (event === 'capture.resume') {
          const bytes = new Uint8Array(32 + 1024);
          bytes.set([68, 80, 48, 49]);
          const hex = turn.replaceAll('-', '');
          for (let index = 0; index < 16; index++) {
            bytes[4 + index] = Number.parseInt(hex.slice(index * 2, index * 2 + 2), 16);
          }
          new DataView(bytes.buffer).setUint32(28, 1024);
          sentAt = performance.now();
          socket.send(bytes);
        } else if (event === 'intent.result') {
          decision = payload;
        } else if (event === 'turn.completed') {
          clearTimeout(timeout);
          const elapsedMs = Math.round(performance.now() - sentAt);
          socket.close();
          resolve({ decision, events, elapsedMs });
        } else if (event.endsWith('.error') || event === 'command.rejected') {
          fail(new Error(JSON.stringify(message)));
        }
      });
    });
  });
  assert.deepEqual(result.decision, { text: lessonRequest, ...expected });
  assert.deepEqual(result.events, [
    'session.ready', 'capture.resume', 'vad.speech_end', 'turn.input_committed',
    'capture.pause', 'intent.result', 'turn.completed',
  ]);
  return result.elapsedMs;
}

async function checkLearningRoute(browser, server, anchor, viewport) {
  const context = await browser.newContext({ baseURL: server.origin, serviceWorkers: 'block' });
  try {
    await context.route('**/*', (route) => new URL(route.request().url()).origin === server.origin
      ? route.continue() : route.abort('blockedbyclient'));
    const page = await context.newPage();
    await page.setViewportSize(viewport);
    await openLearning(page, server.origin);
    await button(page, /^文字输入|^也可以打字和小七聊/).waitFor();
    const [response] = await Promise.all([
      page.waitForResponse((reply) => new URL(reply.url()).pathname === routePath),
      sendQuestion(page, lessonRequest),
    ]);
    const decision = await response.json();
    assert.equal(decision.action, 'teach.start');
    assert.equal(decision.options[0].document_id, anchor.document_id);
    await page.getByText('请选择要学习的资料。', { exact: true }).first().waitFor();
    return await checkVoiceRoute(page, decision);
  } finally {
    await context.close();
  }
}

async function checkLearningAssessment(context, server, anchor, viewport) {
  const page = await context.newPage();
  await page.setViewportSize(viewport);
  page.setDefaultTimeout(12_000);
  const assessments = [];
  const dictations = [];
  const route = (text) => page.waitForResponse((response) =>
    new URL(response.url()).pathname === routePath &&
    response.request().postDataJSON()?.user_text === text);
  const question = { id: randomUUID(), type: '概念', number: 3, text: examQuestion };
  const recordsPath = '/api/v1/learning/records';
  let saved;
  let opens = 0;
  const reads = [];
  await page.routeWebSocket((url) => url.pathname === '/api/v1/realtime', (socket) => {
    const sessionId = randomUUID();
    let sequence = 0;
    socket.onMessage((message) => {
      if (typeof message !== 'string') return;
      const command = JSON.parse(message);
      const send = (event, payload = {}) => socket.send(JSON.stringify({
        event,
        payload,
        version: 1,
        seq: ++sequence,
        session_id: sessionId,
        conversation_id: command.conversation_id,
        turn_id: command.turn_id,
      }));
      if (command.event === 'session.init') {
        send('session.ready', {
          capabilities: ['sentence_cues', 'document_qa', 'assessment_dictation', 'intent_routing'],
        });
      } else if (command.event === 'voice.start') {
        dictations.push(command.payload.dictation);
        send('asr.final', { text: oralDraft });
        send('turn.completed');
      }
    });
  });
  await page.route('**/*', async (requestRoute) => {
    const request = requestRoute.request();
    const url = new URL(request.url());
    if (url.origin !== server.origin) return requestRoute.abort('blockedbyclient');
    if (url.pathname === '/api/v1/learning/whole-documents' && request.method() === 'POST') {
      opens++;
      const actual = await requestRoute.fetch();
      if (!actual.ok()) return requestRoute.fulfill({ response: actual });
      const result = await actual.json();
      saved = {
        ...result.record,
        source_available: true,
        state: {
          ...result.record.state,
          phase: 'question',
          assessment: { current_question: question, completed: 2 },
        },
      };
      return requestRoute.fulfill({ response: actual, json: { ...result, record: saved } });
    }
    if (saved && url.pathname === `${recordsPath}/${saved.id}` && request.method() === 'GET') {
      reads.push(saved.id);
      return requestRoute.fulfill({ json: saved });
    }
    if (saved && url.pathname === `${recordsPath}/${saved.id}/actions` && request.method() === 'POST') {
      const payload = request.postDataJSON();
      if (payload.action === 'document-answer') {
        assessments.push(payload);
        saved = {
          ...saved,
          revision: saved.revision + 1,
          state: {
            ...saved.state,
            phase: 'feedback',
            assessment: {
              current_question: question, completed: 3,
              feedback: { question_id: question.id, submitted_answer: payload.text },
            },
          },
        };
        return requestRoute.fulfill({ json: { record: saved } });
      }
    }
    return requestRoute.continue();
  });
  try {
    await openLearning(page, server.origin);
    const [learned] = await Promise.all([route(lessonRequest), sendQuestion(page, lessonRequest)]);
    assert.equal((await learned.json()).options[0].document_id, anchor.document_id);
    await button(page, /^意图冒烟资料\.md/).click();
    const submit = button(page, '提交答案');
    const visibleQuestion = page.getByRole('group', {
      name: `已评阅 2 / 5 ${examQuestion}`, exact: true,
    });
    await visibleQuestion.waitFor();
    await submit.waitFor();
    const recordId = saved.id;
    const revision = saved.revision;

    const [paused] = await Promise.all([route(pauseLesson), sendQuestion(page, pauseLesson, { assessment: true })]);
    assert.equal((await paused.json()).action, 'teach.return_to_chat');
    assert.equal(paused.request().postDataJSON().learning.record_id, recordId);
    await submit.waitFor({ state: 'hidden' });
    const [continued] = await Promise.all([route(resumeLesson), sendQuestion(page, resumeLesson)]);
    assert.equal(continued.request().postDataJSON().paused_record_id, recordId);
    const resume = await continued.json();
    assert.equal(resume.action, 'teach.resume');
    assert.equal(resume.entity.record_id, recordId);
    assert.equal(resume.entity.revision, revision);
    await visibleQuestion.waitFor();
    await submit.waitFor();
    assert.ok(reads.includes(recordId));
    assert.equal(opens, 1);

    const [draft] = await Promise.all([route(draftAnswer), sendQuestion(page, draftAnswer, { assessment: true })]);
    assert.equal((await draft.json()).constraints.answer_mode, 'draft');
    await page.getByRole('textbox', { name: /作答/ }).first().waitFor();
    assert.deepEqual(assessments, []);
    const microphone = button(page, /^语音录入答案(?: 语音录入答案)?$/);
    await microphone.click();
    for (let attempt = 0; dictations.length === 0 && attempt < 100; attempt++) {
      await delay(50);
    }
    assert.deepEqual(dictations, [{ record_id: recordId, revision, question_id: question.id }]);
    await microphone.waitFor();
    assert.deepEqual(assessments, []);
    await submit.click();
    await page.getByRole('banner', { name: /^已评阅 3 \/ 5/ }).waitFor();
    assert.equal(assessments.length, 1);
    assert.equal(assessments[0].question_id, question.id);
    assert.equal(assessments[0].text, `${draftAnswer}\n${oralDraft}`);
    assert.equal(assessments[0].revision, revision);
    await page.close();
    return { resumedRecordId: recordId, questionId: question.id,
      dictatedDrafts: dictations.length, submittedAttempts: assessments.length };
  } catch (error) {
    const snapshot = await page.locator('body').ariaSnapshot({ timeout: 2000 }).catch(() => '');
    console.error({ viewport, opens, reads, saved, snapshot });
    throw error;
  }
}

async function checkLayout(context, server, anchor, viewport) {
  const page = await context.newPage();
  await page.setViewportSize(viewport);
  page.setDefaultTimeout(25_000);
  const requests = [];
  const errors = [];
  const responses = [];
  page.on('pageerror', (error) => errors.push(error.message));
  page.on('request', (request) => {
    const url = new URL(request.url());
    if (url.origin === server.origin && url.pathname.startsWith('/api/v1/') &&
        !safeMethod.test(request.method())) {
      requests.push({ path: url.pathname, data: request.postDataJSON() });
    }
  });
  page.on('response', (response) => {
    const url = new URL(response.url());
    if (url.origin === server.origin && url.pathname.startsWith('/api/v1/')) {
      responses.push(`${response.status()} ${url.pathname}`);
    }
  });
  await page.route('**/*', (route) => {
    const url = new URL(route.request().url());
    if (url.origin !== server.origin) return route.abort('blockedbyclient');
    if (url.pathname === replyPath && route.request().postDataJSON()?.scope) {
      return route.fulfill({
        json: {
          assistant_text: recordedReply,
          speech_text: recordedReply,
          citations: [anchor],
          segments: [{ text: recordedReply, citations: [0], kind: 'supported' }],
          answer_status: 'answered',
        },
      });
    }
    return route.continue();
  });

  await openLearning(page, server.origin);

  function waitForResponse(pathname) {
    return page.waitForResponse((response) => new URL(response.url()).pathname === pathname);
  }

  try {
    const [ordinaryReply, ordinaryStart] = await Promise.all([
      waitForResponse(replyPath), sendQuestion(page, ordinary),
    ]);
    assert.equal((await ordinaryReply.json()).assistant_text, ordinaryAnswer);
    await page.getByText(ordinaryAnswer, { exact: false }).first().waitFor();
    const ordinaryVisibleMs = Math.round(performance.now() - ordinaryStart);

    const [candidateReply, candidateStart] = await Promise.all([
      waitForResponse(routePath), sendQuestion(page, question),
    ]);
    const candidate = await candidateReply.json();
    const candidateResponseMs = Math.round(candidateReply.request().timing().responseEnd);
    assert.ok(candidateResponseMs >= 0, 'Expected a completed candidate response timing');
    assert.equal(candidate.decision, 'show_candidates');
    const choice = button(page, /^意图冒烟资料\.md/);
    await choice.waitFor();
    const candidateVisibleMs = Math.round(performance.now() - candidateStart);
    assert.equal(requests.filter(({ path }) => path === replyPath).length, 1);

    const [scopedReply] = await Promise.all([waitForResponse(replyPath), choice.click()]);
    const scope = scopedReply.request().postDataJSON().scope;
    assert.deepEqual(scope.documents.map(({ document_id, parse_version }) =>
      ({ document_id, parse_version })), [
      { document_id: anchor.document_id, parse_version: anchor.parse_version },
    ]);
    assert.ok(requests.some(({ path }) => path === scopePath));
    await page.getByText(recordedReply, { exact: false }).first().waitFor();
    await checkSource(page, anchor, waitForResponse);

    await showRebuildPreview(page, task);
    await button(page, '取消').click();
    await rebuildPreview(page).waitFor({ state: 'hidden' });

    assert.deepEqual(requests.filter(({ path }) => path === replyPath)
      .map(({ data }) => data.user_text), [ordinary, question]);
    assert.deepEqual(requests.filter(({ path }) => path === routePath)
      .map(({ data }) => data.user_text), [ordinary, question, sourceQuestion, task]);
    assert.ok(!requests.some(({ path }) =>
      path.startsWith('/api/v1/admin/') ||
      /\/(?:reindex|organization\/[^/]+\/jobs|learning\/whole-documents)$/.test(path)),
    'Cancelling a task preview must not send any write request');
    assert.deepEqual(errors, []);
    await page.close();
    return {
      viewport, ordinaryVisibleMs, candidateVisibleMs, candidateResponseMs,
      classificationCalls: requests.filter(({ path }) => path === routePath).length,
      answerCalls: 2, validatedScope: true, openedOriginal: true,
      writesOnCancel: 0,
    };
  } catch (error) {
    console.error({ viewport, errors, responses, requests });
    throw error;
  }
}

async function run() {
  const { values: options } = parseArgs({ options: {
    'learning-build': { type: 'string' }, 'admin-build': { type: 'string' },
    browser: { type: 'string' }, python: { type: 'string' },
  }});
  const learning = path.resolve(options['learning-build'] || path.join(root, 'digital-client/build/web'));
  const admin = path.resolve(options['admin-build'] || path.join(root, 'digital-admin/dist'));
  for (const build of [learning, admin]) await fs.access(path.join(build, 'index.html'));
  const runFolder = path.join(root, '.cache/admin-release-probe', `intent-${randomUUID()}`);
  await fs.mkdir(runFolder, { recursive: true });
  const { chromium } = require(process.env.PLAYWRIGHT_MODULE ||
    path.join(os.homedir(), '.codex/skills/gstack/node_modules/playwright'));
  const server = await fixture(
    { ...options, voiceText: lessonRequest }, { learning, admin, legacy: learning }, runFolder,
  );
  let browser;
  try {
    await server.activate();
    browser = await chromium.launch({
      executablePath: await browserExecutable(options.browser), headless: true,
      args: ['--disable-background-networking', '--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream'],
    });
    const api = await browser.newContext({ baseURL: server.origin, serviceWorkers: 'block' });
    const anchor = await seedMaterial(api.request, server.origin);
    await api.close();
    const outcomes = [];
    const failures = [];
    for (const viewport of [{ width: 1440, height: 900 }, { width: 412, height: 860 }]) {
      const context = await browser.newContext({ baseURL: server.origin, serviceWorkers: 'block' });
      try {
        const outcome = await checkLayout(context, server, anchor, viewport);
        outcome.voiceDecisionMs = await checkLearningRoute(browser, server, anchor, viewport);
        const assessmentContext = await browser.newContext({
          baseURL: server.origin, serviceWorkers: 'block', permissions: ['microphone'],
        });
        try {
          outcome.assessment = await checkLearningAssessment(assessmentContext, server, anchor, viewport);
        } finally {
          await assessmentContext.close();
        }
        outcomes.push(outcome);
        console.log(JSON.stringify(outcome));
      } catch (error) {
        const page = context.pages()[0];
        if (page) {
          await page.screenshot({ path: path.join(runFolder, `failure-${viewport.width}.png`) })
            .catch(() => {});
          const snapshot = await page.locator('body').ariaSnapshot({ timeout: 3000 }).catch(() => '');
          await fs.writeFile(path.join(runFolder, `failure-${viewport.width}.txt`),
            `${error.stack}\n\n${snapshot}\n`);
        }
        failures.push(error);
      } finally {
        await context.close();
      }
    }
    const confirmation = await browser.newContext({ baseURL: server.origin, serviceWorkers: 'block' });
    await confirmation.route('**/*', (route) => new URL(route.request().url()).origin === server.origin
      ? route.continue() : route.abort('blockedbyclient'));
    let rebuildId;
    try {
      rebuildId = await confirmRebuild(confirmation, server, anchor);
    } catch (error) {
      for (const [index, page] of confirmation.pages().entries()) {
        await page.screenshot({ path: path.join(runFolder, `failure-confirm-${index}.png`) })
          .catch(() => {});
        const snapshot = await page.locator('body').ariaSnapshot({ timeout: 3000 }).catch(() => '');
        await fs.writeFile(path.join(runFolder, `failure-confirm-${index}.txt`),
          `${error.stack}\n\n${page.url()}\n${snapshot}\n`);
      }
      failures.push(error);
    } finally {
      await confirmation.close();
    }
    await fs.writeFile(path.join(runFolder, 'result.json'), JSON.stringify({
      outcomes, rebuildId, scopedGeneration: 'controlled browser stub',
      failures: failures.map((error) => error.message),
    }, null, 2));
    if (failures.length) throw new AggregateError(failures, `Intent routing acceptance failed: ${runFolder}`);
    console.log(`Intent routing browser acceptance: ${runFolder}`);
  } finally {
    await browser?.close();
    await server.close();
  }
}

run().catch((error) => { console.error(error); process.exitCode = 1; });
