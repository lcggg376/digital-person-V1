// Uses the already-installed Playwright; browser data/evidence stay in this project.
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || path.join(os.homedir(),'.codex/skills/gstack/node_modules/playwright'));
const assert = require('node:assert/strict');
const root = path.resolve(__dirname, '..');
const evidence = path.join(root, '.cache/conversations');

(async () => {
  const connection = await chromium.connectOverCDP('http://127.0.0.1:9310');
  const context = connection.contexts()[0];
  const page = context.pages()[0];
  page.setDefaultTimeout(15000);
  const errors = [];
  page.on('pageerror', error => { errors.push(String(error)); console.log('PAGE ERROR',String(error)); });
  page.on('requestfailed', request => errors.push(request.url() + ': ' + request.failure()?.errorText));
  if (process.argv.includes('--inspect')) {
    console.log(JSON.stringify({ url: page.url(), inputs: await page.locator('input,textarea,[role="textbox"]').evaluateAll(elements=>elements.map(e=>e.outerHTML)), snapshot: await page.locator('body').ariaSnapshot() }));
    await page.screenshot({path: path.join(evidence, 'loading.png')});
    await connection.close();
    return;
  }
  await page.setViewportSize({ width: 1280, height: 720 });
  if (process.argv.includes('--open')) await page.goto(process.env.PROBE_URL || 'http://127.0.0.1:3011', {waitUntil: 'commit'});
  await page.waitForSelector('flt-glass-pane', { state: 'attached', timeout: 60000 });
  const semantics = page.locator('flt-semantics-placeholder');
  if (await semantics.count()) await semantics.evaluate(element => element.click());
  if (process.argv.includes('--conflicts')) {
    const click = name => page.getByRole('button',{name,exact:true}).click();
    if (await page.getByRole('alertdialog').count()) await click('返回');
    await click('管理会话'); await click('新建会话');
    await page.getByRole('alertdialog').waitFor({state:'hidden'});
    await click('设置');
    const autoSpeak = page.getByRole('switch');
    if (await autoSpeak.getAttribute('aria-checked') === 'true') await autoSpeak.click();
    await click('完成');
    let requests=0, release;
    const gate = new Promise(resolve=>release=resolve);
    await context.route('**/api/v1/chat/respond',async route=>{
      if (route.request().method()==='OPTIONS') return route.fulfill({status:204,headers:{'access-control-allow-origin':'*','access-control-allow-headers':'content-type','access-control-allow-methods':'POST,OPTIONS'}});
      requests++;
      await gate;
      try { await route.fulfill({json:{assistant_text:'迟到的答案'},headers:{'access-control-allow-origin':'*'}}); } catch {}
    });
    const title = '跨页面删除测试-'+Date.now();
    await click('文字输入');
    await page.locator('textarea').click(); await page.keyboard.insertText(title);
    await click('发送');
    await page.getByText(new RegExp('你：'+title)).waitFor();
    const other = await context.newPage();
    try {
      await other.goto(page.url(),{waitUntil:'commit'});
      await other.locator('flt-semantics-placeholder').waitFor({state:'attached'});
      await other.locator('flt-semantics-placeholder').evaluate(e=>e.click());
      await other.getByText(/会话写入权由另一页面持有/).waitFor();
      await other.getByText(new RegExp('你：'+title)).waitFor();
      assert.doesNotMatch(await other.getByText(new RegExp('你：'+title)).innerText(), /已中断/);
      await other.getByRole('button',{name:'管理会话',exact:true}).click();
      const row = other.getByRole('button',{name:new RegExp('^'+title)});
      await row.getByRole('button',{name:'删除会话',exact:true}).click();
      await other.getByRole('button',{name:'确认删除',exact:true}).click();
      await row.waitFor({state:'hidden'});
      release();
      await page.bringToFront();
      await page.getByText(/当前会话已在其他页面更新或删除|会话写入权已失效/).waitFor();
      const inputToggle = page.getByRole('button',{name:/^文字输入( 文字输入)?$/});
      if (await inputToggle.count()) await inputToggle.click();
      await page.mouse.move(1,1);
      assert.equal(await page.getByRole('button',{name:/^发送( 发送)?$/}).isEnabled(),false);
      assert.equal(requests,1);
      await other.bringToFront();
      await other.getByRole('button',{name:'返回',exact:true}).click();
      await other.getByRole('button',{name:'管理会话',exact:true}).click();
      assert.equal(await row.count(),0);
      await page.bringToFront();
      await page.screenshot({path:path.join(evidence,'deleted-old-page.png')});
      await fs.writeFile(path.join(evidence,'browser-conflicts.json'),JSON.stringify({title,requests,activePendingNotInterrupted:true,deletedNotResurrected:true,snapshot:await page.locator('body').ariaSnapshot()},null,2));
      console.log('active pending preserved; deleted conversation rejects late answer and old-page writes');
    } finally {
      release(); await other.close(); await context.unroute('**/api/v1/chat/respond');
      await connection.close();
    }
    return;
  }
  if (process.argv.includes('--lifecycle')) {
    const saved = JSON.parse(await fs.readFile(path.join(evidence,'browser-flow.json'),'utf8'));
    const click = name => page.getByRole('button',{name:new RegExp('^'+name+'( '+name+')?$')}).click();
    if (await page.getByRole('alertdialog').count()) {
      await click(await page.getByRole('button',{name:'返回',exact:true}).count() ? '返回' : '完成');
    }
    if (await page.getByRole('button',{name:'重试',exact:true}).count()) await click('重试');
    await click('管理会话');
    const deleted = page.getByRole('button',{name:new RegExp('^'+saved.second)});
    if (await deleted.count()) {
      await deleted.getByRole('button',{name:'删除会话',exact:true}).click();
      await click('取消');
      await deleted.waitFor();
      await deleted.getByRole('button',{name:'删除会话',exact:true}).click();
      await click('确认删除');
      await deleted.waitFor({state:'hidden'});
    }
    await click('返回');
    await click('设置');
    await page.getByRole('checkbox',{name:'浅蓝',exact:true}).click();
    const autoSpeak = page.getByRole('switch');
    if (await autoSpeak.getAttribute('aria-checked') !== 'true') await autoSpeak.click();
    await click('完成');
    await click('管理会话'); await click('新建会话');
    await page.getByRole('alertdialog').waitFor({state:'hidden'});
    let requests=0, speechRequests=0, release;
    const gate = new Promise(resolve=>release=resolve);
    await context.route('**/api/v1/chat/respond',async route=>{
      if (route.request().method()==='OPTIONS') return route.fulfill({status:204,headers:{'access-control-allow-origin':'*','access-control-allow-headers':'content-type','access-control-allow-methods':'POST,OPTIONS'}});
      requests++;
      await gate;
      try { await route.abort(); } catch {}
    });
    await context.route('**/api/v1/speech/render',async route=>{speechRequests++;await route.abort();});
    await click('文字输入');
    await page.locator('textarea').click();
    await page.keyboard.insertText('仅用于中断恢复');
    await click('发送');
    await page.getByText(/你：仅用于中断恢复/).waitFor();
    for(let i=0;i<200 && requests===0;i++) await page.waitForTimeout(50);
    assert.equal(requests,1);
    const url = page.url();
    await page.close();
    const reopened = await context.newPage();
    reopened.setDefaultTimeout(15000);
    await reopened.goto(url,{waitUntil:'commit'});
    await reopened.locator('flt-semantics-placeholder').waitFor({state:'attached'});
    await reopened.locator('flt-semantics-placeholder').evaluate(e=>e.click());
    await reopened.getByText(/你：仅用于中断恢复/).waitFor();
    console.log('closed/reopened tab retained pending history; waiting for expired-owner recovery');
    await reopened.waitForTimeout(46000);
    await reopened.getByRole('button',{name:'重试',exact:true}).click();
    await reopened.getByRole('button',{name:'查看对话',exact:true}).click();
    await reopened.getByText(/仅用于中断恢复.*已中断/).waitFor();
    await reopened.getByRole('button',{name:'设置',exact:true}).click();
    assert.equal(await reopened.getByRole('switch').getAttribute('aria-checked'),'true');
    assert.equal(await reopened.getByRole('checkbox',{name:'浅蓝',exact:true}).getAttribute('aria-checked'),'true');
    const settings = await reopened.locator('body').ariaSnapshot();
    await reopened.getByRole('button',{name:'完成',exact:true}).click();
    await reopened.getByRole('button',{name:'管理会话',exact:true}).click();
    assert.equal(await reopened.getByRole('button',{name:new RegExp('^'+saved.second)}).count(),0);
    await reopened.getByRole('button',{name:'返回',exact:true}).click();
    assert.equal(requests,1); assert.equal(speechRequests,0);
    await reopened.screenshot({path:path.join(evidence,'recovered-interrupted.png')});
    await fs.writeFile(path.join(evidence,'browser-lifecycle.json'),JSON.stringify({requests,speechRequests,settings,snapshot:await reopened.locator('body').ariaSnapshot(),deleted:saved.second,errors},null,2));
    release();
    await context.unroute('**/api/v1/chat/respond');
    await context.unroute('**/api/v1/speech/render');
    console.log('deletion, preferences, closed/reopened history and expired pending recovery passed');
    await connection.close();
    return;
  }
  if (process.argv.includes('--flow')) {
    const requests = [];
    await context.route('**/api/v1/chat/respond', async route => {
      if (route.request().method() === 'OPTIONS') {
        await route.fulfill({status:204,headers:{'access-control-allow-origin':'*','access-control-allow-headers':'content-type','access-control-allow-methods':'POST,OPTIONS'}});
        return;
      }
      const body = route.request().postDataJSON();
      requests.push(body);
      await route.fulfill({json:{assistant_text:'测试回答：'+body.user_text},headers:{'access-control-allow-origin':'*'}});
    });
    const click = name => page.getByRole('button',{name:new RegExp('^'+name+'( '+name+')?$')}).click();
    const snapshot = () => page.locator('body').ariaSnapshot();
    const newConversation = async () => {
      await click('管理会话'); await click('新建会话');
      await page.getByRole('button',{name:'新建会话',exact:true}).waitFor({state:'hidden'});
    };
    const writeInput = async text => {
      await page.locator('textarea').click();
      await page.keyboard.press('ControlOrMeta+A');
      await page.keyboard.insertText(text);
      await page.keyboard.press('Tab');
    };
    const ask = async text => {
      await page.getByRole('button',{name:/^(文字输入|收起输入)/}).waitFor();
      if (await page.getByRole('button',{name:/^文字输入/}).count()) await click('文字输入');
      await writeInput(text);
      await click('发送');
      await page.getByText(new RegExp('小七：测试回答：'+text)).waitFor();
    };
    const tag = Date.now();
    const first = '物理会话-'+tag, second = '生物会话-'+tag;
    await page.getByText('正在恢复会话…',{exact:true}).waitFor({state:'hidden'});
    if (await page.getByRole('alertdialog').count()) await click('返回');
    await click('设置');
    const autoSpeak = page.getByRole('switch');
    if (await autoSpeak.getAttribute('aria-checked') === 'true') await autoSpeak.click();
    await click('完成');
    await newConversation();
    await ask(first);
    console.log('first conversation saved');
    await writeInput('仅属于物理的草稿');
    await page.screenshot({path:path.join(evidence,'draft-before-switch.png')});
    await click('收起输入'); await click('文字输入');
    await page.locator('textarea').click();
    assert.equal(await page.locator('textarea').inputValue(),'仅属于物理的草稿');
    await newConversation();
    assert.equal(await page.locator('textarea').inputValue(),'');
    await ask(second);
    await click('管理会话');
    await page.getByRole('button',{name:new RegExp('^'+first)}).click();
    await page.getByRole('alertdialog').waitFor({state:'hidden'});
    await page.locator('textarea').click();
    // Flutter places editing nodes in a shadow root; use Playwright's piercing locator.
    for (let i=0;i<30 && await page.locator('textarea').inputValue() !== '仅属于物理的草稿';i++) await page.waitForTimeout(100);
    assert.equal(await page.locator('textarea').inputValue(),'仅属于物理的草稿');
    await ask('继续物理');
    assert.equal(requests.at(-1).history[0].content,first);
    assert.equal(requests.at(-1).history.length,2);
    console.log('switch and draft isolation passed');
    await page.screenshot({path:path.join(evidence,'two-conversations.png')});
    const secondPage = await context.newPage();
    await secondPage.goto(page.url(),{waitUntil:'commit'});
    await secondPage.locator('flt-semantics-placeholder').waitFor({state:'attached'});
    await secondPage.locator('flt-semantics-placeholder').evaluate(e=>e.click());
    await secondPage.getByText(/会话写入权由另一页面持有/).waitFor();
    await secondPage.getByRole('button',{name:'文字输入',exact:true}).click();
    assert.equal(await secondPage.getByRole('button',{name:'发送',exact:true}).isEnabled(),false);
    const conflict = await secondPage.locator('body').ariaSnapshot();
    await secondPage.screenshot({path:path.join(evidence,'two-tabs-read-only.png')});
    await secondPage.close();
    const beforeReload = requests.length;
    await page.reload({waitUntil:'commit'});
    await page.locator('flt-semantics-placeholder').waitFor({state:'attached'});
    await page.locator('flt-semantics-placeholder').evaluate(e=>e.click());
    await page.getByText(/小七：测试回答：继续物理/).waitFor();
    assert.equal(requests.length,beforeReload);
    console.log('refresh retained history without model request');
    const restored = await snapshot();
    await fs.writeFile(path.join(evidence,'browser-persistence.json'),JSON.stringify({kind:'real Chrome + real SQLite; HTTP model response stub',first,second,requests,conflict,restored,errors},null,2));
    for (const [width,height] of [[390,844],[844,390],[320,568],[390,440],[844,240]]) {
      await page.setViewportSize({width,height});
      await click('管理会话');
      const item = page.getByRole('button',{name:new RegExp('^'+first)});
      for (let attempt=0;attempt<10 && !await item.isVisible();attempt++) {
        const box = await page.getByRole('alertdialog').boundingBox();
        await page.mouse.move(box.x+box.width/2,box.y+box.height/2);
        await page.mouse.wheel(0,70);
        await page.waitForTimeout(150);
      }
      await item.waitFor();
      await page.screenshot({path:path.join(evidence,`sessions-${width}x${height}.png`)});
      await click('返回');
    }
    await fs.writeFile(path.join(evidence,'browser-flow.json'),JSON.stringify({kind:'real Chrome + real SQLite; HTTP model response stub',first,second,requests,conflict,restored,errors},null,2));
    console.log('real browser persistence, multi-tab ownership and responsive list flow passed');
    await context.unroute('**/api/v1/chat/respond');
  }
  await page.screenshot({ path: path.join(evidence, 'current.png') });
  const snapshot = await page.locator('body').ariaSnapshot();
  const environment = await page.evaluate(() => ({
    isolated: crossOriginIsolated, indexedDB: !!window.indexedDB, url: location.href,
  }));
  environment.opfs = await page.evaluate(async () => {
    const root = await navigator.storage.getDirectory();
    const entries=[];
    for await (const [name,entry] of root.entries()) entries.push({name,kind:entry.kind});
    return entries;
  });
  if (process.argv.includes('--retry')) {
    const retry = page.getByRole('button', {name:'重试',exact:true});
    if (await retry.count()) await retry.click();
  }
  await fs.writeFile(path.join(evidence, 'browser-inspection.json'), JSON.stringify({ snapshot, errors, environment }, null, 2));
  console.log(JSON.stringify({ snapshot, errors, environment }));
  await connection.close();
})().catch(error => { console.error(error); process.exit(1); });
