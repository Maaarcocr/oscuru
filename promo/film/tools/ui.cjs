// Records the phone's screen for the film: each state ui.html is given, as a PNG.
//
//   node tools/ui.cjs build/ui-states.json build/ui [scale]
//
// The states file is a list of { "name": …, "state": { … } } (tools/timeline.py writes it); each
// is drawn at `scale` pixels to the point (default 4: 1760 x 3824; an entry's own "scale" wins) and
// saved as <name>.png, unless that file is already there. The pages are served from promo/ by the browser itself, no server.
const fs = require('fs');
const path = require('path');
const { chromium } = require('playwright');

const PROMO = path.resolve(__dirname, '..', '..');
const ORIGIN = 'http://oscuru.film';
const TYPES = { '.html': 'text/html', '.css': 'text/css', '.js': 'text/javascript', '.png': 'image/png',
  '.jpg': 'image/jpeg', '.ttf': 'font/ttf', '.otf': 'font/otf', '.json': 'application/json' };

async function openPage(browser, scale) {
  const page = await browser.newPage({ viewport: { width: 440 * scale, height: 956 * scale }, deviceScaleFactor: 1 });
  await page.route(`${ORIGIN}/**`, async (route) => {
    const file = path.join(PROMO, decodeURIComponent(new URL(route.request().url()).pathname));
    if (!file.startsWith(PROMO) || !fs.existsSync(file)) return route.fulfill({ status: 404, body: '' });
    route.fulfill({ status: 200, contentType: TYPES[path.extname(file)] || 'application/octet-stream', body: fs.readFileSync(file) });
  });
  page.on('console', (m) => { if (m.type() === 'warning' || m.type() === 'error') console.log('page:', m.text()); });
  await page.goto(`${ORIGIN}/film/ui.html?scale=${scale}`);
  await page.evaluate(() => window.ready);
  return page;
}

async function main() {
  const [statesFile, outDir, scaleArg] = process.argv.slice(2);
  const scale = +scaleArg || 4;
  const states = JSON.parse(fs.readFileSync(statesFile, 'utf8'));
  fs.mkdirSync(outDir, { recursive: true });
  const todo = states.filter((s) => !fs.existsSync(path.join(outDir, `${s.name}.png`)));
  console.log(`${states.length} states, ${todo.length} to draw, at ${scale}x`);
  const browser = await chromium.launch();
  const started = Date.now();
  // Each state at its own scale (an entry may ask for more pixels than the rest).
  for (const sc of [...new Set(todo.map((s) => s.scale || scale))]) {
    const page = await openPage(browser, sc);
    const these = todo.filter((s) => (s.scale || scale) === sc);
    for (const [i, { name, state }] of these.entries()) {
      await page.evaluate((s) => window.show(s), state);
      await page.screenshot({ path: path.join(outDir, `${name}.png`), clip: { x: 0, y: 0, width: 440 * sc, height: 956 * sc } });
      if (i % 20 === 19) console.log(`  ${i + 1}/${these.length} at ${sc}x, ${((Date.now() - started) / (i + 1) / 1000).toFixed(2)} s each`);
    }
    await page.close();
  }
  await browser.close();
}

main().catch((e) => { console.error(e); process.exit(1); });
