// Real browser + local API/PostgreSQL/Worker/model. No knowledge response stubs.
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const assert = require('node:assert/strict');
const {chromium} = require(process.env.PLAYWRIGHT_MODULE || path.join(os.homedir(), '.codex/skills/gstack/node_modules/playwright'));
const root = path.resolve(__dirname, '..');
const evidence = path.join(root, '.cache/knowledge');
(async()=>{
  const browser = await chromium.connectOverCDP('http://127.0.0.1:9310');
  const context = browser.contexts()[0], page = context.pages()[0];
  page.setDefaultTimeout(20000);
  const click = name => page.getByRole('button', {name:new RegExp('^'+name+'( '+name+')?$')}).click();
  const api = 'http://127.0.0.1:8001/api/v1/knowledge';
  const get = async route => {const response=await fetch(api+route); assert.equal(response.status,200);return response.json();};
  const settle = async () => {
    await page.waitForFunction(()=>![...document.querySelectorAll('[role="button"]')].some(e=>e.getAttribute('aria-label')==='刷新资料'&&e.getAttribute('aria-disabled')==='true'));
  };
  try {
    if (process.argv.includes('--open')) await page.goto('http://127.0.0.1:3011', {waitUntil:'commit'});
    await page.waitForSelector('flt-glass-pane', {state:'attached',timeout:60000});
    const semantics = page.locator('flt-semantics-placeholder');
    if (await semantics.count()) await semantics.evaluate(e=>e.click());
    if (process.argv.includes('--library')) await click('资料库');
    if (process.argv.includes('--flow')) {
      await page.setViewportSize({width:1280,height:720});
      if (await page.getByRole('button',{name:'返回资料列表',exact:true}).count()) await click('返回资料列表');
      if(await page.getByRole('button',{name:'清除筛选',exact:true}).count())await click('清除筛选');
      const records=[], failures=[];
      const tag=Date.now();
      page.on('pageerror',e=>failures.push(String(e)));
      for (const extension of ['pdf','docx','md','html']) {
        const name=`probe-${tag}.${extension}`;
        const chooser=page.waitForEvent('filechooser');
        await click('导入资料');
        const uploaded=page.waitForResponse(r=>r.url()===api+'/documents'&&r.request().method()==='POST');
        await (await chooser).setFiles({name,mimeType:'application/octet-stream',buffer:await fs.readFile(path.join(evidence,`samples/course.${extension}`))});
        await click('开始上传');
        const response=await uploaded;
        assert.equal(response.status(),201);
        const document=await response.json();
        assert.notEqual(document.status,'ready');
        records.push({id:document.id,originalName:name,extension});
        await fs.writeFile(path.join(evidence,'browser-library.json'),JSON.stringify({tag,records,failures},null,2));
        let ready;
        const deadline=Date.now()+60000;
        do { ready=await get('/documents/'+document.id);if(ready.status==='failed')throw Error(ready.error);if(ready.status!=='ready')await new Promise(r=>setTimeout(r,250));} while(ready.status!=='ready'&&Date.now()<deadline);
        assert.equal(ready.status,'ready');
        await click('刷新资料');
        await settle();
        await page.getByRole('button',{name:new RegExp('^'+name.replace('.','\\.')+' ')}).click();
        await page.getByText('正文已解析',{exact:true}).waitFor();
        assert.ok((await page.locator('body').ariaSnapshot()).includes(name+' 就绪'));
        const body=await get('/documents/'+document.id+'/content');
        assert.ok(body.items.length>1);
        records.at(-1).blockId=body.items[1].id;
        records.at(-1).locator=body.items[1].locator;
        records.at(-1).text=body.items[1].text;
        await page.screenshot({path:path.join(evidence,`preview-${extension}.png`)});
        await page.getByRole('button',{name:/^查看目录/}).click();
        await page.getByRole('menuitem').first().click();
        await click('编辑元数据');
        const renamed=`验收-${tag}-${extension}`;
        await page.getByRole('textbox',{name:'资料名称',exact:true}).fill(renamed);
        for(const [label,value] of [['学科','验收'],['课程',String(tag)],['主题',extension]])await page.getByRole('textbox',{name:label,exact:true}).fill(value);
        await click('保存');
        await page.getByRole('alertdialog').waitFor({state:'hidden'});
        assert.equal((await get('/documents/'+document.id)).display_name,renamed);
        records.at(-1).name=renamed;
        const after=await get('/documents/'+document.id+'/content?blockId='+records.at(-1).blockId);
        assert.equal(after.items[0].text,records.at(-1).text);
        assert.deepEqual(after.items[0].locator,records.at(-1).locator);
        await click('返回资料列表');
        await fs.writeFile(path.join(evidence,'browser-library.json'),JSON.stringify({tag,records,failures},null,2));
      }
      await click('筛选');
      await page.getByRole('textbox',{name:'学科',exact:true}).fill('验收');
      await page.getByRole('textbox',{name:'课程',exact:true}).fill(String(tag));
      await click('应用筛选');
      await page.getByRole('alertdialog').waitFor({state:'hidden'});
      await page.getByRole('group',{name:'共 4 份',exact:true}).waitFor();
      await fs.writeFile(path.join(evidence,'browser-library.json'),JSON.stringify({tag,records,failures},null,2));
      console.log('Four real formats imported, indexed, previewed, renamed and filtered.');
    }
    if(process.argv.includes('--verify-delete')) {
      const saved=JSON.parse(await fs.readFile(path.join(evidence,'browser-library.json'),'utf8'));
      await page.setViewportSize({width:1280,height:720});
      if(await page.getByRole('button',{name:'返回资料列表',exact:true}).count())await click('返回资料列表');
      await click('刷新资料');
      for(const row of saved.records){
        const after=await get('/documents/'+row.id+'/content?blockId='+row.blockId);
        assert.equal(after.items[0].text,row.text);assert.deepEqual(after.items[0].locator,row.locator);
        await page.getByRole('button',{name:new RegExp('^'+row.name+' ')}).click();
        await page.getByText('正文已解析',{exact:true}).waitFor();
        await click('删除资料');await click('取消');
        assert.equal((await get('/documents/'+row.id)).status,'ready');
        await click('删除资料');await click('确认删除');
        await page.getByRole('button',{name:'导入资料',exact:true}).waitFor();
        assert.equal((await fetch(api+'/documents/'+row.id+'/content')).status,404);
        assert.equal((await get('/documents/'+row.id+'/deletion')).cleanup_pending,false);
      }
      saved.restartReadback=true;saved.deleted=true;
      await fs.writeFile(path.join(evidence,'browser-library.json'),JSON.stringify(saved,null,2));
      console.log('Restart readback, cancel-delete, confirmed deletion and source exclusion passed.');
    }
    if(process.argv.includes('--viewports')) {
      const saved=JSON.parse(await fs.readFile(path.join(evidence,'browser-library.json'),'utf8'));
      const row=saved.records.find(r=>r.extension==='md');
      const shots=[];
      for(const [width,height] of [[390,844],[844,390],[320,568],[390,300],[844,240]]) {
        await page.setViewportSize({width,height});
        if(await page.getByRole('button',{name:'返回资料列表',exact:true}).count())await click('返回资料列表');
        const item=page.getByRole('button',{name:new RegExp('^'+row.name+' ')});
        for(let n=0;n<8&&!(await item.count());n++){await page.mouse.move(width*.7,height*.7);await page.mouse.wheel(0,200);}
        await item.click();
        await page.getByText('正文已解析',{exact:true}).waitFor();
        await page.screenshot({path:path.join(evidence,`library-${width}x${height}.png`)});
        const remove=page.getByRole('button',{name:'删除资料',exact:true});
        for(let n=0;n<8&&!(await remove.count());n++){await page.mouse.move(width*.7,height*.7);await page.mouse.wheel(0,100);}
        await remove.click();await click('取消');
        assert.equal((await get('/documents/'+row.id)).status,'ready');
        await click('返回聊天');
        await page.getByRole('button',{name:'管理会话',exact:true}).waitFor();
        await click('资料库');
        shots.push({width,height,preview:true,cancelDelete:true,returnToChat:true,simulatedViewport:true});
      }
      saved.viewports=shots;
      await fs.writeFile(path.join(evidence,'browser-library.json'),JSON.stringify(saved,null,2));
      await page.setViewportSize({width:1280,height:720});
      console.log('Five simulated mobile/keyboard viewports passed.');
    }
    if(process.argv.includes('--draft')) {
      if(await page.getByRole('button',{name:'返回聊天',exact:true}).count())await click('返回聊天');
      if(await page.getByRole('button',{name:'重试',exact:true}).count())await click('重试');
      const input=page.locator('textarea');
      if(!(await input.count()))await click('文字输入');
      await input.click();await page.keyboard.press('Control+A');await page.keyboard.press('Backspace');
      await page.keyboard.insertText('资料页面往返保留的草稿');
      const avatar=await page.locator('canvas').first().elementHandle();
      await click('资料库');
      await page.getByRole('button',{name:'返回聊天',exact:true}).waitFor();
      if(avatar)assert.equal(await avatar.evaluate(e=>e.isConnected),true);
      await click('返回聊天');
      await input.click();
      assert.equal(await input.inputValue(),'资料页面往返保留的草稿');
      if(avatar)assert.equal(await avatar.evaluate(e=>e.isConnected),true);
      await page.keyboard.press('Control+A');await page.keyboard.press('Backspace');
      await fs.writeFile(path.join(evidence,'navigation.json'),JSON.stringify({draftRetained:true,mountedCanvasRetained:!!avatar,microphoneNotRequestedByProbe:true},null,2));
      console.log('Draft and mounted canvas retained across library navigation.');
    }
    if(process.argv.includes('--restricted')) {
      if(!(await page.getByRole('button',{name:'返回聊天',exact:true}).count()))await click('资料库');
      if(await page.getByRole('button',{name:'返回资料列表',exact:true}).count())await click('返回资料列表');
      if(await page.getByRole('button',{name:'清除筛选',exact:true}).count())await click('清除筛选');
      const remote=[];page.on('request',r=>{if(r.url().includes('example.invalid'))remote.push(r.url());});
      const outcomes=[];
      for(const file of ['restricted.html','scanned.pdf']) {
        const name='probe-'+Date.now()+'-'+file;
        const chooser=page.waitForEvent('filechooser');await click('导入资料');
        const uploaded=page.waitForResponse(r=>r.url()===api+'/documents'&&r.request().method()==='POST');
        await(await chooser).setFiles({name,mimeType:'application/octet-stream',buffer:await fs.readFile(path.join(evidence,'samples',file))});
        await click('开始上传');
        const doc=await(await uploaded).json();
        let detail;const deadline=Date.now()+60000;
        do {detail=await get('/documents/'+doc.id);if(['ready','failed'].includes(detail.status))break;await new Promise(r=>setTimeout(r,250));}while(Date.now()<deadline);
        assert.equal(detail.status,file.endsWith('html')?'ready':'failed');
        await click('刷新资料');await settle();
        await page.getByRole('button',{name:new RegExp('^'+name.replaceAll('.','\\.')+' ')}).click();
        if(file.endsWith('html')) {
          await page.getByText('部分解析 · 请核对以下限制',{exact:true}).waitFor();
          assert.equal(detail.quality,'partial');assert.ok(detail.warnings.length);
        } else {
          await page.getByRole('button',{name:'重试处理',exact:true}).waitFor();
          assert.match(detail.error,/正文|OCR/);assert.equal(detail.generation,1);
        }
        await page.screenshot({path:path.join(evidence,'quality-'+file+'.png')});
        outcomes.push({file,status:detail.status,quality:detail.quality,error:detail.error});
        await click('删除资料');await click('确认删除');
        await page.getByRole('button',{name:'导入资料',exact:true}).waitFor();
      }
      assert.equal(remote.length,0);
      await fs.writeFile(path.join(evidence,'browser-quality.json'),JSON.stringify({outcomes,externalRequests:remote},null,2));
      console.log('Partial HTML and failed scanned PDF shown honestly; no external content requests.');
    }
    if (process.argv.includes('--upload')) {
      const chooser = page.waitForEvent('filechooser');
      await click('导入资料');
      await (await chooser).setFiles(path.join(evidence,'samples/course.md'));
      await click('开始上传');
      await page.getByRole('button',{name:/^course\.md /}).waitFor();
      await page.getByRole('button',{name:/^course\.md /}).click();
    }
    if (process.argv.includes('--select')) await page.getByRole('button',{name:/^course\.md /}).click();
    console.log(await page.locator('body').ariaSnapshot());
    await page.screenshot({path:path.join(evidence,'library-inspect.png')});
  } finally { await browser.close(); }
})().catch(e=>{console.error(e);process.exitCode=1;});
