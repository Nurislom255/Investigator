const { chromium } = require('playwright');
(async () => {
  const files = process.argv.slice(2);
  const b = await chromium.launch();
  for (const f of files) {
    const p = await b.newPage({viewport:{width:1280,height:800}});
    const errs = [];
    p.on('pageerror', e => errs.push('pageerror: ' + e.message));
    p.on('console', m => { if (m.type() === 'error') errs.push('console: ' + m.text()); });
    await p.goto('file://' + f); await p.waitForTimeout(300);
    const tabs = await p.$$eval('#tabs a', as => as.map(a => a.dataset.k || a.textContent));
    for (let i = 0; i < tabs.length; i++) {
      const a = (await p.$$('#tabs a'))[i]; if (!a) continue;
      await a.click(); await p.waitForTimeout(120);
      const txt = await p.evaluate(() => document.body.innerText);
      const bad = (txt.match(/.{0,40}(undefined|NaN|\[object Object\]|null W|null %).{0,30}/g) || []);
      if (bad.length) errs.push(`tab ${tabs[i]}: ` + bad.slice(0,4).join(' || '));
    }
    console.log(f.split('/').slice(-3).join('/'), 'tabs=' + tabs.length, errs.length ? '\n  ' + [...new Set(errs)].join('\n  ') : 'OK');
    await p.close();
  }
  await b.close();
})();
