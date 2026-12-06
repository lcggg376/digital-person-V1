// Real Chromium, isolated PostgreSQL, background workers and local embeddings.
// Build Flutter with --no-web-resources-cdn --dart-define=API_URL=same-origin.
const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const { browserExecutable, fixture, waitForLegacyHome } = require('./probe-admin-console.cjs');

const root = path.resolve(__dirname, '..');
const api = '/api/v1/knowledge';
const samples = [
  {
    name: 'admin-probe-primary.md', mimeType: 'text/markdown', tag: '天文', state: '在学',
    status: 'in_progress', heading: '观测方法', query: '银梭星图',
    text: '银梭星图用于在薄暮定位彗星。记录时间应统一使用世界时。',
    file(title, heading, text) { return Buffer.from(`# ${title}\n\n## ${heading}\n\n${text}\n`); },
    title: '彗星观测笔记',
  },
  {
    name: 'library-probe-tides.html', mimeType: 'text/html', tag: '海洋', state: '没学',
    status: 'not_started', heading: '测量周期', query: '蓝湾潮标',
    text: '蓝湾潮标每十五分钟记录一次潮位。测量结果按当地高程基准归档。',
    file(title, heading, text) { return Buffer.from(`<html><body><h1>${title}</h1><h2>${heading}</h2><p>${text}</p></body></html>`); },
    title: '潮汐观测规程',
  },
];

function button(page, name) {
  return page.getByRole('button', { name: typeof name === 'string' ? new RegExp(`^${name}(?: ${name})?$`) : name }).first();
}

function row(page, name, status = '') {
  return button(page, new RegExp(`^${name.replaceAll('.', '\\.')}[\\s\\S]*${status}`));
}

function waitsFor(page, pathname, method) {
  const receipt = page.waitForResponse((response) => new URL(response.url()).pathname === pathname && response.request().method() === method);
  receipt.catch(() => {}); // The action can fail before its receipt is awaited.
  return receipt;
}

async function json(response, expected = 200) {
  assert.equal(response.status(), expected, await response.text());
  return response.json();
}

async function fill(page, name, value) {
  const field = page.getByRole('textbox', { name }).first();
  await field.click();
  await field.fill(value);
}

async function waitForSnapshot(page, expected, timeout = 15_000) {
  const deadline = Date.now() + timeout;
  let snapshot = '';
  do {
    snapshot = await page.locator('body').ariaSnapshot();
    if (typeof expected === 'string' ? snapshot.includes(expected) : expected.test(snapshot)) return snapshot;
    await delay(250);
  } while (Date.now() < deadline);
  throw new Error(`Expected ${expected} in the accessibility tree:\n${snapshot}`);
}

async function openLibrary(page) {
  await waitForLegacyHome(page);
  await button(page, '知识库').click();
  await waitForSnapshot(page, '健康检查');
}

async function setLearningStatus(page, current, next) {
  await button(page, new RegExp(`学习状态[\\s：:]*${current}|^${current}$`)).click();
  await page.getByRole('menuitem', { name: next, exact: true }).click();
}

async function upload(page, sample, directory) {
  const chooser = page.waitForEvent('filechooser');
  await button(page, '导入资料').click();
  await (await chooser).setFiles({
    name: sample.name, mimeType: sample.mimeType, buffer: sample.file(sample.title, sample.heading, sample.text),
  });
  await fill(page, /标签/, sample.tag);
  if (sample.state !== '没学') await setLearningStatus(page, '没学', sample.state);

  const documents = `**${api}/documents`;
  const showProgress = sample === samples[0];
  let releaseUpload;
  const pausedUpload = new Promise((resolve) => { releaseUpload = resolve; });
  const gate = (route) => route.request().method() === 'POST'
    ? pausedUpload.then(() => route.continue()) : route.fallback();
  if (showProgress) await page.route(documents, gate);
  const response = waitsFor(page, `${api}/documents`, 'POST');
  await button(page, '开始上传').click();
  if (showProgress) {
    try {
      await button(page, '导入资料').and(page.locator('[aria-disabled="true"], [disabled]')).waitFor({ timeout: 10_000 });
      await page.screenshot({ path: path.join(directory, 'upload.png') });
    } finally {
      releaseUpload();
    }
  }
  const submitted = await json(await response, 201);
  if (showProgress) await page.unroute(documents, gate);
  assert.ok(['queued', 'running'].includes(submitted.status), JSON.stringify(submitted));
  if (showProgress) await row(page, sample.name, '(?:待处理|处理中|排队)').waitFor();
  const ready = row(page, sample.name, '就绪');
  await ready.waitFor({ timeout: 70_000 });
  const document = await json(await page.request.get(`${api}/documents/${submitted.id}`));
  assert.equal(document.status, 'ready');
  assert.equal(document.original_name, sample.name);
  assert.deepEqual(document.tags, [sample.tag]);
  assert.equal(document.learning_status, sample.status);
  assert.ok(document.chunk_count > 0);
  assert.ok(Number.isFinite(Date.parse(document.updated_at)));
  const metadata = await ready.ariaSnapshot();
  assert.match(metadata, new RegExp(`${document.chunk_count}\\s*(?:个)?\\s*(?:chunk|片段|分块)`, 'i'));
  assert.ok(metadata.includes(sample.tag), metadata);
  assert.ok(metadata.includes(sample.state), metadata);
  const year = new Date(document.updated_at).getFullYear();
  assert.ok(metadata.includes(String(year)), metadata);
  return { id: document.id, name: sample.name, before: submitted.status,
    status: document.status, tags: document.tags, learningStatus: document.learning_status,
    chunks: document.chunk_count, updatedAt: document.updated_at };
}

async function editAndReindex(page, document) {
  await row(page, document.name, '就绪').click();
  await button(page, '编辑元数据').click();
  await fill(page, /标签/, '天文, 待复习');
  await setLearningStatus(page, '在学', '已学');
  const metadata = waitsFor(page, `${api}/documents/${document.id}`, 'PATCH');
  await button(page, '保存').click();
  const edited = await json(await metadata);
  assert.deepEqual(edited.tags, ['天文', '待复习']);
  assert.equal(edited.learning_status, 'completed');

  const endpoint = `${api}/documents/${document.id}/reindex`;
  const enqueue = waitsFor(page, endpoint, 'POST');
  await button(page, '重新索引').click();
  const accepted = await enqueue;
  assert.ok(accepted.ok(), await accepted.text());
  const { job } = await accepted.json();
  assert.ok(['queued', 'running'].includes(job.status), JSON.stringify(job));
  await waitForSnapshot(page, /重新索引排队中|正在重新索引|重新索引完成/);
  await waitForSnapshot(page, '重新索引完成', 70_000);
  const finished = (await json(await page.request.get(endpoint))).job;
  assert.equal(finished.id, job.id);
  assert.equal(finished.status, 'succeeded');
  await button(page, '返回资料列表').click();
  const updated = await row(page, document.name, '就绪').ariaSnapshot();
  assert.match(updated, /待复习/);
  assert.match(updated, /已学/);
  return { id: job.id, submittedStatus: job.status, status: finished.status, finalStage: finished.stage };
}

async function verifySearch(page) {
  const verified = [];
  for (const sample of samples) {
    await button(page, '检索调试').click();
    await page.getByRole('textbox', { name: '输入关键词或问题', exact: true }).click();
    const editor = page.locator('textarea:focus, input:focus');
    await editor.waitFor();
    await page.keyboard.press(process.platform === 'darwin' ? 'Meta+A' : 'Control+A');
    await page.keyboard.insertText(sample.query);
    assert.equal(await editor.inputValue(), sample.query);
    const found = waitsFor(page, `${api}/search/debug`, 'POST');
    await button(page, '检索').click();
    const { items } = await json(await found);
    const hit = items.find((item) => item.original_name === sample.name && item.text.includes(sample.text));
    assert.ok(hit, JSON.stringify(items));
    assert.ok(Number.isFinite(hit.score));
    const snapshot = await waitForSnapshot(page, sample.text, 40_000);
    assert.match(snapshot, new RegExp(`${sample.name.replaceAll('.', '\\.')} 标题路径：[^\\n]*${sample.heading}[^\\n]*分数 \\d`));
    verified.push({ query: sample.query, source: sample.name, heading: sample.heading, score: hit.score });
    if (sample !== samples.at(-1)) {
      await page.reload({ waitUntil: 'commit' });
      await openLibrary(page);
    }
  }
  return verified;
}

async function verifyDeletion(page, document) {
  await row(page, document.name, '就绪').click();
  await button(page, '删除资料').click();
  await button(page, '确认删除').waitFor();
  await button(page, '取消').click();
  assert.equal((await page.request.get(`${api}/documents/${document.id}`)).status(), 200);
  await button(page, '删除资料').click();
  const deleted = waitsFor(page, `${api}/documents/${document.id}`, 'DELETE');
  await button(page, '确认删除').click();
  assert.ok((await deleted).ok());
  await row(page, document.name).waitFor({ state: 'hidden' });
  assert.equal((await page.request.get(`${api}/documents/${document.id}/content`)).status(), 404);
}

async function verifyFailure(page, directory) {
  const documents = new RegExp(`${api}/documents(?:\\?|$)`);
  const capabilities = `**${api}/capabilities`;
  const fail = (route) => route.fulfill({
    status: 503, json: { error: { code: 'KNOWLEDGE_STORAGE', message: '验收：知识库暂时不可用', retryable: true } },
  });
  await page.route(documents, fail);
  await button(page, '刷新资料').click();
  await waitForSnapshot(page, '资料读取失败：验收：知识库暂时不可用');
  await page.unroute(documents, fail);
  await page.route(capabilities, fail);
  await button(page, '重试检查').click();
  await waitForSnapshot(page, /健康检查[^\n]*知识库服务不可用/);
  await page.screenshot({ path: path.join(directory, 'failure-banner.png') });
  await page.unroute(capabilities, fail);
  await button(page, '重试检查').click();
  await waitForSnapshot(page, '数据库与文档处理服务正常');
  await row(page, samples[0].name, '就绪').waitFor();
}

async function run() {
  const learning = path.resolve(process.argv[2] || path.join(root, 'digital-client/build/web'));
  await fs.access(path.join(learning, 'index.html'));
  const directory = path.join(root, '.cache/admin-release-probe', `library-${randomUUID()}`);
  await fs.mkdir(directory, { recursive: true });
  const { chromium } = require(process.env.PLAYWRIGHT_MODULE || path.join(os.homedir(), '.codex/skills/gstack/node_modules/playwright'));
  const server = await fixture({}, { legacy: learning, learning, admin: path.join(root, 'digital-admin/dist') }, directory);
  let browser;
  let page;
  let failed = false;
  const exceptions = [];
  console.log(`Library acceptance evidence: ${directory}`);
  try {
    await server.activate();
    browser = await chromium.launchPersistentContext(path.join(directory, 'profile'), {
      executablePath: await browserExecutable(), headless: true, baseURL: server.origin,
      viewport: { width: 1440, height: 1080 },
      serviceWorkers: 'block', args: ['--disable-background-networking'],
    });
    await browser.route('**/*', (route) => new URL(route.request().url()).origin === server.origin
      ? route.continue() : route.abort('blockedbyclient'));
    page = browser.pages()[0] ?? await browser.newPage();
    page.setDefaultTimeout(15_000);
    page.on('pageerror', (error) => exceptions.push(error.message));
    await page.goto(server.origin, { waitUntil: 'commit', timeout: 45_000 });
    await openLibrary(page);
    const materials = [];
    for (const sample of samples) {
      console.log(`Checking upload and index readiness for ${sample.name}`);
      materials.push(await upload(page, sample, directory));
    }
    await page.screenshot({ path: path.join(directory, 'ready.png') });
    console.log('Checking metadata changes and background reindex');
    const reindex = await editAndReindex(page, materials[0]);
    console.log('Checking real retrieval results');
    const search = await verifySearch(page);
    await page.screenshot({ path: path.join(directory, 'search.png') });
    console.log('Checking confirmed deletion and API failure recovery');
    await verifyDeletion(page, materials[1]);
    await verifyFailure(page, directory);
    assert.deepEqual(exceptions, []);
    await fs.writeFile(path.join(directory, 'result.json'), JSON.stringify({ materials, reindex, search,
      confirmedDeletion: true, apiFailureRecovery: true, exceptions }, null, 2));
    console.log('Library workflow passed.');
  } catch (error) {
    failed = true;
    if (page) {
      await page.screenshot({ path: path.join(directory, 'failure.png') }).catch(() => {});
      const aria = await page.locator('body').ariaSnapshot({ timeout: 3000 }).catch(() => '');
      await fs.writeFile(path.join(directory, 'failure.txt'), `${error.stack}\n\n${aria}\n\n${exceptions.join('\n')}\n${server.databaseDiagnostics().join('\n')}`);
    }
    throw error;
  } finally {
    await browser?.close();
    await server.close().catch((error) => {
      if (!failed) throw error;
      console.error(error.message);
    });
  }
}

run().catch((error) => { console.error(error); process.exitCode = 1; });
