// Renders every screen of the mock-up to a PNG, as the iPhone would: 1320 x 2868 pixels (440 x 956
// points at 3x), or at another scale.
//
//     node tools/capture.cjs [OUT_DIR] [--scale 3] [--screen edit]
//
// Needs Playwright with Chromium (require('playwright')) and the fonts (./fetch-fonts.sh). Serves
// this folder itself, so fonts load as they do from a web server.
const http = require('http');
const fs = require('fs');
const path = require('path');
const { chromium } = require('playwright');

const ROOT = path.join(__dirname, '..');
const TYPES = { '.html': 'text/html', '.css': 'text/css', '.js': 'text/javascript', '.png': 'image/png',
  '.ttf': 'font/ttf', '.otf': 'font/otf' };

function options() {
  const args = process.argv.slice(2);
  const out = { dir: path.join(ROOT, 'renders'), scale: 3, screen: null };
  for (let i = 0; i < args.length; i++) {
    if (args[i] === '--scale') out.scale = +args[++i];
    else if (args[i] === '--screen') out.screen = args[++i];
    else out.dir = path.resolve(args[i]);
  }
  return out;
}

function serve() {
  const server = http.createServer((req, res) => {
    const file = path.join(ROOT, decodeURIComponent(new URL(req.url, 'http://x').pathname));
    if (!file.startsWith(ROOT) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
      res.writeHead(404).end();
      return;
    }
    res.writeHead(200, { 'Content-Type': TYPES[path.extname(file)] || 'application/octet-stream' });
    fs.createReadStream(file).pipe(res);
  });
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve(server)));
}

(async () => {
  const { dir, scale, screen } = options();
  fs.mkdirSync(dir, { recursive: true });
  const server = await serve();
  const base = `http://127.0.0.1:${server.address().port}/index.html`;
  const browser = await chromium.launch();
  // The page is zoomed (CSS zoom) in a window of the iPhone's pixels, at a device scale of 1: layout
  // then works in device pixels, as iOS's does.
  const page = await browser.newPage({ viewport: { width: Math.round(440 * scale), height: Math.round(956 * scale) }, deviceScaleFactor: 1 });
  page.on('pageerror', (e) => console.error('page error:', e.message));
  await page.goto(base);
  const ids = screen ? [screen] : await page.evaluate(() => [...document.querySelectorAll('.screen')].map((s) => s.id));
  for (const id of ids) {
    await page.goto(`${base}?screen=${id}&scale=${scale}`);
    await page.evaluate(() => document.fonts.ready);
    await page.waitForTimeout(200);
    const file = path.join(dir, `${id}.png`);
    await page.screenshot({ path: file });
    console.log(file);
  }
  await browser.close();
  server.close();
})();
