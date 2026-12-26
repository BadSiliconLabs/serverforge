// tests/layout/dashboard-layout.js URL USER PASSWORD OUTDIR: every view of the dashboard at phone and desktop width,
// light and dark: nothing wider than the screen (no sideways scrolling), nothing sticking out of it; a screenshot
// of each in OUTDIR. Prints one line per problem; exits 1 when there are any. Needs playwright (node).
const { chromium } = require('playwright');
(async () => {
  const [base, user, pw, out] = process.argv.slice(2);
  const views = ['overview', 'apps', 'system'];
  const problems = [];
  const b = await chromium.launch();
  for (const [dev, vp] of [['phone', { width: 390, height: 844 }], ['desktop', { width: 1360, height: 900 }]]) {
    for (const scheme of ['light', 'dark']) {
      const ctx = await b.newContext({ viewport: vp, colorScheme: scheme });
      const p = await ctx.newPage();
      await p.goto(base + '/login');
      await p.screenshot({ path: `${out}/login-${dev}-${scheme}.png` });
      await p.fill('input[name=username]', user); await p.fill('input[name=password]', pw);
      await Promise.all([p.waitForNavigation(), p.click('button[type=submit]')]);
      for (const v of views) {
        await p.goto(base + '/#' + v); await p.waitForTimeout(2500);
        const r = await p.evaluate(() => {
          const w = document.documentElement.clientWidth, out = [];
          if (document.documentElement.scrollWidth > w + 1) out.push(`the page is ${document.documentElement.scrollWidth}px wide on a ${w}px screen`);
          for (const e of document.querySelectorAll('main *, .nav *, .top *')) {
            if (!e.offsetParent || e.closest('.table-wrap, .chips, .seg, .cards')) continue;   // scrolling containers may be wider
            const box = e.getBoundingClientRect();
            if (box.width > 0 && box.right > w + 1) out.push(`${e.tagName.toLowerCase()}.${[...e.classList].join('.')} reaches ${Math.round(box.right)}px`);
            if (out.length > 4) break;
          }
          return out;
        });
        r.forEach((x) => problems.push(`${v} (${dev}, ${scheme}): ${x}`));
        await p.screenshot({ path: `${out}/${v}-${dev}-${scheme}.png`, fullPage: true });
      }
      await ctx.close();
    }
  }
  await b.close();
  problems.forEach((x) => console.log(x));
  process.exit(problems.length ? 1 : 0);
})().catch((e) => { console.log('layout test could not run: ' + e.message); process.exit(2); });
