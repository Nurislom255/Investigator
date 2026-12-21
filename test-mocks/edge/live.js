const { chromium } = require('playwright'); const fs = require('fs');
(async () => {
  const [ui, outTxt, report] = process.argv.slice(2);
  const evs = fs.readFileSync(outTxt,'utf8').split('\n').filter(l => l.startsWith('@@LQC ')).map(l => l.slice(6));
  const b = await chromium.launch(); const p = await b.newPage({viewport:{width:1366,height:768}});
  const errs = []; p.on('pageerror', e => errs.push('pageerror: ' + e.message + ' ' + (e.stack||'').split('\n')[1]));
  await p.addInitScript(() => { const ls = []; window.__sent = []; window.chrome = window.chrome || {}; window.chrome.webview = { postMessage: m => window.__sent.push(JSON.parse(m)), addEventListener: (t, f) => ls.push(f) }; window.__emit = d => ls.forEach(f => f({data:d})); });
  await p.goto('file://' + ui); await p.waitForTimeout(200);
  await p.click('text=Gamer, mid'); await p.evaluate(() => startRun());
  let i = 0;
  for (const e of evs) { await p.evaluate(s => window.__emit(JSON.parse(s)), e); if (++i % 10 === 0) { const ks = await p.$$eval("#tabs a:not(.off)", as => as.map(a => a.dataset.k)); for (const k of ks) { await p.click(`#tabs a[data-k="${k}"]`); } } }
  const sent = await p.evaluate(() => window.__sent.map(x => x.cmd));
  console.log('sent:', sent.join(','), '| ph-t:', await p.textContent('#ph-t'));
  console.log(errs.length ? errs.join('\n') : 'no page errors');
  await b.close();
})();
