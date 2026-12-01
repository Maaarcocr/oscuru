// The App Store's screenshots, captioned: each screen in captions.json is its capture
// (<captures>/<language>/<capture>.png, from scripts/app-store-screenshots.sh) in a phone under two
// lines of words, at the size the App Store asks for (6.9-inch, 1320 × 2868), in every language.
// Also the capture App Review is shown for the credit packs, as it is.
//
//   node scripts/app-store/compose.js <captures> <out>
//
// Needs Playwright's Chromium (npm install and npx playwright install chromium, here) and the
// network for the typeface (Inter, from Google Fonts).
const { chromium } = require("playwright");
const fs = require("node:fs");
const path = require("node:path");

const [captures, out] = process.argv.slice(2);
if (!captures || !out) {
  console.error("Usage: node compose.js <captures> <out>");
  process.exit(1);
}
const { width, height, accent, screens, review } = JSON.parse(fs.readFileSync(path.join(__dirname, "captions.json"), "utf8"));
const languages = [...new Set(screens.flatMap((screen) => Object.keys(screen).filter((key) => key !== "capture")))];

/** A PNG's size, from its header. */
function size(png) {
  return { width: png.readUInt32BE(16), height: png.readUInt32BE(20) };
}

function escape(text) {
  return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

/** The page for one screen: the words at the top, the phone below, filling what is left. */
function page(lines, png) {
  const shot = size(png);
  const top = 470;
  const bottom = 90;
  const bezel = 16;
  const screenHeight = height - top - bottom - 2 * bezel;
  const screenWidth = Math.round((screenHeight * shot.width) / shot.height);
  // An iPhone's screen corners and its Dynamic Island, in proportion to the screen.
  const corner = Math.round(screenWidth * 0.128);
  const island = { width: Math.round(screenWidth * 0.286), height: Math.round(screenWidth * 0.084), top: Math.round(screenWidth * 0.026) };
  return `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Inter:opsz,wght@14..32,700&display=block" rel="stylesheet">
<style>
  html, body { margin: 0; width: ${width}px; height: ${height}px; overflow: hidden; }
  body {
    position: relative;
    background-color: #09090a;
    background-image:
      radial-gradient(ellipse 90% 34% at 50% 0%, rgba(227, 168, 87, 0.2), rgba(227, 168, 87, 0) 75%),
      radial-gradient(ellipse 80% 24% at 50% 100%, rgba(227, 168, 87, 0.07), rgba(227, 168, 87, 0) 70%);
    font-family: "Inter", sans-serif;
    font-optical-sizing: auto;
    color: #fff;
  }
  h1 {
    position: absolute; left: 0; right: 0; top: 140px; margin: 0;
    display: flex; flex-direction: column; align-items: center;
    font-weight: 700; font-size: 112px; line-height: 1.07; letter-spacing: -0.022em;
  }
  h1 span { white-space: nowrap; }
  h1 span + span { color: ${accent}; }
  .phone {
    position: absolute; top: ${top}px; left: 50%; transform: translateX(-50%);
    padding: ${bezel}px; border-radius: ${corner + bezel}px; background: #1c1c1f;
    box-shadow: 0 0 0 3px #3b3b40, 0 50px 140px rgba(0, 0, 0, 0.7), 0 0 160px rgba(227, 168, 87, 0.1);
  }
  .screen { position: relative; width: ${screenWidth}px; height: ${screenHeight}px; border-radius: ${corner}px; overflow: hidden; background: #000; }
  .screen img { display: block; width: 100%; height: 100%; }
  .island {
    position: absolute; top: ${island.top}px; left: 50%; transform: translateX(-50%);
    width: ${island.width}px; height: ${island.height}px; border-radius: ${island.height / 2}px; background: #000;
  }
</style>
</head>
<body>
  <h1>${lines.map((line) => `<span>${escape(line)}</span>`).join("")}</h1>
  <div class="phone"><div class="screen"><img src="data:image/png;base64,${png.toString("base64")}"><div class="island"></div></div></div>
</body>
</html>`;
}

(async () => {
  const browser = await chromium.launch();
  const tab = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 1 });
  let made = 0;
  for (const language of languages) {
    fs.mkdirSync(path.join(out, language), { recursive: true });
    for (const [index, screen] of screens.entries()) {
      const file = path.join(captures, language, `${screen.capture}.png`);
      if (!screen[language]) continue;
      if (!fs.existsSync(file)) throw new Error(`No capture ${file}`);
      await tab.setContent(page(screen[language], fs.readFileSync(file)), { waitUntil: "networkidle" });
      await tab.evaluate(() => document.fonts.ready);
      // Words too long for the width are made smaller, both lines alike.
      await tab.evaluate((room) => {
        const title = document.querySelector("h1");
        let fontSize = 112;
        const widest = () => Math.max(...[...title.children].map((line) => line.getBoundingClientRect().width));
        while (widest() > room && fontSize > 60) {
          fontSize -= 2;
          title.style.fontSize = `${fontSize}px`;
        }
      }, width - 140);
      const name = `${String(index + 1).padStart(2, "0")}-${screen.capture.replace(/^\d+-/, "")}.png`;
      await tab.screenshot({ path: path.join(out, language, name) });
      made += 1;
    }
  }
  await browser.close();
  if (review) {
    fs.copyFileSync(path.join(captures, review.language, `${review.capture}.png`), path.join(out, review.file));
  }
  console.log(`${made} screenshots in ${out}`);
})().catch((error) => {
  console.error(error);
  process.exit(1);
});
