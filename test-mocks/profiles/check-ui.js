// Opens each results page and reads the "Targets met" rows for the given presets. Prints JSON.
// Usage: node check-ui.js jobs.json   (jobs: [{id, html, presets: [...]}])
const { chromium } = require('playwright');
const fs = require('fs');
(async () => {
  const jobs = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
  const browser = await chromium.launch();
  const out = {};
  for (const j of jobs) {
    const page = await browser.newPage();
    const errors = [];
    page.on('pageerror', e => errors.push(String(e)));
    page.on('console', m => { if (m.type() === 'error') errors.push(m.text()); });
    await page.goto('file://' + j.html);
    await page.waitForTimeout(400);
    const res = {};
    for (const p of j.presets) {
      res[p] = await page.evaluate(id => { const pr = PRESETS.find(x => x.id === id); TG = {preset: id, t: Object.assign({}, pr.t)}; const o = {}; targetRows().forEach(r => o[r.k] = r.st); return o; }, p);
    }
    const text = await page.evaluate(() => document.body.innerText.length);
    out[j.id] = { rows: res, errors, textLen: text };
    await page.close();
  }
  await browser.close();
  console.log(JSON.stringify(out));
})();
