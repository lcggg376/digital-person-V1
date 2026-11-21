// Run probe-storage-server.py first. All model responses here are test data.
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const assert = require('node:assert/strict');
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || path.join(os.homedir(),'.codex/skills/gstack/node_modules/playwright'));
const evidence = path.resolve(__dirname,'../.cache/conversations');

(async () => {
  const browser = await chromium.connectOverCDP('http://127.0.0.1:9310');
  const context = await browser.newContext({viewport:{width:1280,height:720}});
  try {
    await context.route('**/api/v1/chat/respond',route=>route.fulfill({
      status:route.request().method()==='OPTIONS'?204:200,
      headers:{'access-control-allow-origin':'*','access-control-allow-headers':'content-type','access-control-allow-methods':'POST,OPTIONS'},
      body:route.request().method()==='OPTIONS'?'':JSON.stringify({assistant_text:'无 Web Locks 的持久回答'}),
    }));
    const open = async () => {
      const page = await context.newPage();
      page.on('pageerror',e=>console.log('PAGE ERROR',String(e)));
      page.on('console',m=>{if(m.type()==='error')console.log('CONSOLE',m.text());});
      page.setDefaultTimeout(20000);
      await page.goto('http://127.0.0.1:3012',{waitUntil:'commit'});
      await page.locator('flt-semantics-placeholder').waitFor({state:'attached'});
      await page.locator('flt-semantics-placeholder').evaluate(e=>e.click());
      await page.getByText('正在恢复会话…',{exact:true}).waitFor({state:'hidden'});
      return page;
    };
    const first = await open();
    assert.equal(await first.evaluate(()=>navigator.locks),undefined);
    await first.getByRole('button',{name:'文字输入',exact:true}).click();
    await first.locator('textarea').click(); await first.keyboard.insertText('无锁浏览器历史');
    await first.getByRole('button',{name:'发送',exact:true}).click();
    try { await first.getByText(/小七：无 Web Locks 的持久回答/).waitFor(); }
    catch(e) { console.log(await first.locator('body').ariaSnapshot()); throw e; }
    const second = await open();
    await second.getByText(/会话写入权由另一页面持有/).waitFor();
    await second.getByText(/小七：无 Web Locks 的持久回答/).waitFor();
    const sharedSnapshot = await second.locator('body').ariaSnapshot();
    const databases = await second.evaluate(()=>indexedDB.databases());
    assert.ok(databases.length>0);
    await first.close(); await second.close();
    // The same IndexedDB history must still open if SharedWorker is unavailable.
    await context.addInitScript(()=>Object.defineProperty(globalThis,'SharedWorker',{value:undefined}));
    const reader = await open();
    await reader.getByText(/已限制为只读/).waitFor();
    await reader.getByText(/小七：无 Web Locks 的持久回答/).waitFor();
    await reader.getByRole('button',{name:'文字输入',exact:true}).click();
    assert.equal(await reader.getByRole('button',{name:'发送',exact:true}).isEnabled(),false);
    const readonlySnapshot = await reader.locator('body').ariaSnapshot();
    await reader.screenshot({path:path.join(evidence,'unsafe-storage-read-only.png')});
    await fs.writeFile(path.join(evidence,'browser-storage-fallback.json'),JSON.stringify({kind:'real SQLite/IndexedDB; injected missing Web Locks, OPFS and then SharedWorker',databases,sharedSnapshot,readonlySnapshot},null,2));
    console.log('without Web Locks: shared persistence works; without SharedWorker: history remains readable and writes are disabled');
  } finally {
    await context.close(); await browser.close();
  }
})().catch(error=>{console.error(error);process.exit(1);});
