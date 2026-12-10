// Run from the repository after loading scripts/dev-env.ps1.
// Uses the installed gstack Playwright and Chrome; no dependency installation.
// Real loopback HTTP is essential: reader.test mock routes are not a secure
// context and silently disable the cross-origin isolation under test.
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const evidence = path.join(root, '.cache', 'original-reader-embedding');
fs.mkdirSync(evidence, { recursive: true });
const { chromium } = require(path.join(
  process.env.USERPROFILE, '.codex', 'skills', 'gstack', 'node_modules', 'playwright',
));
const python = path.join(root, 'digital-backend', '.venv', 'Scripts', 'python.exe');
const fixtureCode = String.raw`
import asyncio
import base64
import json
from pathlib import Path
from uuid import UUID

from pypdf import PdfWriter
from app.admin.deployment import ReleaseFiles
from app.knowledge.api import KnowledgeService, original_pdf, original_reader
from app.knowledge.files import KnowledgeFiles
from app.knowledge.repository import KnowledgeError, PROJECT_ROOT

folder = PROJECT_ROOT / ".cache/original-reader-embedding/fixtures"
files = KnowledgeFiles(folder)
text_id = UUID("d40306f1-a50e-460c-bb4f-55d169b98a31")
pdf_id = UUID("971aa584-794c-4524-b9a9-9b28db719cf2")
documents = {
    text_id: {"id": text_id, "format": "markdown", "display_name": "原文嵌入回归", "original_name": "sample.md"},
    pdf_id: {"id": pdf_id, "format": "pdf", "display_name": "PDF 嵌入回归", "original_name": "sample.pdf"},
}
text_path = files.original(text_id, "markdown")
text_path.parent.mkdir(parents=True, exist_ok=True)
text_path.write_text("# 原文嵌入回归\n\n" + "\n\n".join(
    f"第{i}段：" + "完整正文应在保留隔离策略的页面里正常展示。" * 8 for i in range(50)
) + "\n\n最后一段原文。", encoding="utf-8")
pdf_path = files.original(pdf_id, "pdf")
pdf_path.parent.mkdir(parents=True, exist_ok=True)
pdf = PdfWriter()
for _ in range(3):
    pdf.add_blank_page(width=595, height=842)
pdf.write(pdf_path)

class Repository:
    def get_document(self, identity):
        if identity not in documents:
            raise KnowledgeError("DOCUMENT_NOT_FOUND", "资料不存在或已删除", 404)
        return documents[identity]

service = KnowledgeService(Repository(), files)
text = original_reader(text_id, service)
pdf_reader = original_reader(pdf_id, service)
original = original_pdf(pdf_id, service)
missing = original_reader(UUID(int=1), service)
# Get the real release response headers rather than copying policy literals.
release = ReleaseFiles(PROJECT_ROOT / "digital-client/build/web")
response = asyncio.run(release.get_response("index.html", {
    "type": "http", "method": "GET", "path": "/index.html", "headers": [],
}))
app_headers = {key: value for key, value in response.headers.items()
               if key.startswith("cross-origin-")}
print(json.dumps({
    "app_headers": app_headers,
    "text": {"body": text.body.decode(), "headers": dict(text.headers)},
    "pdf_reader": {"body": pdf_reader.body.decode(), "headers": dict(pdf_reader.headers)},
    "pdf": {"body": base64.b64encode(pdf_path.read_bytes()).decode(), "headers": dict(original.headers)},
    "missing": {"body": missing.body.decode(), "headers": dict(missing.headers)},
    "pdf_path": f"/api/v1/knowledge/documents/{pdf_id}/original",
}))
`;
const fixture = JSON.parse(execFileSync(python, ['-c', fixtureCode], {
  cwd: root,
  env: { ...process.env, PYTHONPATH: path.join(root, 'digital-backend') },
  encoding: 'utf8',
  maxBuffer: 8 * 1024 * 1024,
}));

function respond(res, data, binary = false) {
  // The body is emitted directly; let Node set its own transport length.
  for (const [key, value] of Object.entries(data.headers)) {
    if (key !== 'content-length') res.setHeader(key, value);
  }
  res.end(binary ? Buffer.from(data.body, 'base64') : data.body);
}

function handler(req, res) {
  const url = new URL(req.url, 'http://127.0.0.1');
  if (url.pathname === fixture.pdf_path) return respond(res, fixture.pdf, true);
  const key = url.pathname.slice(1);
  if (['text', 'pdf_reader', 'missing'].includes(key)) return respond(res, fixture[key]);
  res.setHeader('Content-Type', 'text/html; charset=utf-8');
  for (const [name, value] of Object.entries(fixture.app_headers)) res.setHeader(name, value);
  const target = ['text', 'pdf_reader', 'missing'].includes(url.searchParams.get('document'))
    ? url.searchParams.get('document') : 'text';
  const crossPort = url.searchParams.get('crossPort') === '1';
  const origin = crossPort ? `http://127.0.0.1:${readerServer.address().port}` : '';
  // Same-origin cases intentionally omit this attribute to guard the response
  // header fix. The separate-port case mirrors Flutter's credentialless iframe.
  const attribute = crossPort ? ' credentialless' : '';
  res.end(`<iframe id="reader" title="完整原文阅读器"${attribute} src="${origin}/${target}" style="border:0;width:100%;height:950px"></iframe>`);
}
const server = http.createServer(handler);
const readerServer = http.createServer(handler);

(async () => {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  await new Promise(resolve => readerServer.listen(0, '127.0.0.1', resolve));
  let browser;
  const result = [];
  try {
    browser = await chromium.launch({
      headless: true,
      executablePath: 'C:/Program Files/Google/Chrome/Application/chrome.exe',
    });
    const scenarios = [
      ...['text', 'pdf_reader', 'missing'].map(document => ({ document, crossPort: false })),
      { document: 'text', crossPort: true },
    ];
    for (const { document, crossPort } of scenarios) {
      const page = await browser.newPage({ viewport: { width: 1280, height: 1000 } });
      const blocked = [];
      page.on('requestfailed', request => {
        const error = request.failure()?.errorText || '';
        if (error.includes('ERR_BLOCKED_BY_RESPONSE')) blocked.push({ url: request.url(), error });
      });
      await page.goto(`http://127.0.0.1:${server.address().port}/shell?document=${document}&crossPort=${crossPort ? 1 : 0}`);
      assert.equal(await page.evaluate(() => crossOriginIsolated), true,
        'The parent must really be cross-origin isolated for this regression test');
      const frameConfig = await page.locator('#reader').evaluate(frame => ({
        credentialless: frame.credentialless,
        crossPort: new URL(frame.src).port !== location.port,
      }));
      assert.deepEqual(frameConfig, { credentialless: crossPort, crossPort },
        'The separate-port scenario must use a real second origin and credentialless iframe');
      const reader = page.frameLocator('#reader');
      if (document === 'missing') {
        await reader.getByText('资料不存在或已删除', { exact: true }).waitFor({ timeout: 5000 });
      } else {
        await reader.locator('#page-status').getByText(/第 1 \/ \d+ 页/).waitFor({ timeout: 5000 });
        await reader.getByRole('button', { name: '下一页', exact: true }).click();
        assert.match(await reader.locator('#page-status').textContent(), /^第 2 \/ \d+ 页$/);
        if (document === 'text') {
          await reader.getByRole('button', { name: '末页', exact: true }).click();
          const body = reader.frameLocator('#document');
          const last = await body.getByText('最后一段原文。', { exact: true }).boundingBox();
          assert(last && last.x >= 0 && last.x < 1280, 'The actual source iframe must reach the final paragraph');
        } else {
          await page.waitForTimeout(1200);
          assert(page.frames().some(frame => frame.url().includes(fixture.pdf_path)),
            'The native PDF embed must load, rather than chrome-error://chromewebdata/');
        }
      }
      assert.deepEqual(blocked, [], 'The browser must not block any original-document response');
      const name = document + (crossPort ? '-cross-port' : '');
      await page.screenshot({ path: path.join(evidence, `${name}.png`) });
      result.push({ document, crossPort, iframeCredentialless: crossPort,
        crossOriginIsolated: true, status: 'passed' });
      await page.close();
    }
    fs.writeFileSync(path.join(evidence, 'result.json'), JSON.stringify(result, null, 2));
    console.log(JSON.stringify(result));
  } finally {
    await browser?.close();
    await new Promise(resolve => server.close(resolve));
    await new Promise(resolve => readerServer.close(resolve));
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
