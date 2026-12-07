import index from "../pages/index.html";
import missing from "../pages/404.html";
import privacy from "../pages/privacy.html";
import support from "../pages/support.html";
import after from "../media/after.jpg.bin";
import badge from "../media/app-store-badge.svg.bin";
import before from "../media/before.jpg.bin";
import camera from "../media/camera.jpg.bin";
import icon from "../media/icon.png.bin";

// oscuru.com (README.md): the privacy policy and the support page that App Store Connect and the
// app link to, and a home page. Each page's own words are in pages/; the frame they share is here.

interface Page {
  title: string;
  description: string;
  body: string;
  // The home page has a frame of its own, after the app's promo video: full width, dark blue, with pictures.
  home?: boolean;
}

// Oscuru on the App Store (apps.apple.com/app/oscuru/id6838299074): Safari offers it in a banner.
const appStoreId = "6838299074";

const pages: Record<string, Page> = {
  "/": { title: "Oscuru · Shoot RAW. Say the rest.", description: "A RAW camera and photo editor for iPhone that you talk to.", body: index, home: true },
  "/privacy": { title: "Oscuru privacy policy", description: "What Oscuru does with your photos and your data.", body: privacy },
  "/support": { title: "Oscuru support", description: "Help with Oscuru, the RAW camera and photo editor for iPhone.", body: support },
};

const notFound: Page = { title: "Not found · Oscuru", description: "", body: missing };

const style = `
:root { color-scheme: light dark; --ink: #1d1d1f; --soft: #5f5f66; --paper: #fbfbfa; --line: #e3e3e0; --accent: #a66b12; }
@media (prefers-color-scheme: dark) { :root { --ink: #f3f3f1; --soft: #a5a5ad; --paper: #0b0b0c; --line: #26262a; --accent: #e3a857; } }
* { box-sizing: border-box; }
html { -webkit-text-size-adjust: 100%; }
body { margin: 0; background: var(--paper); color: var(--ink); font: 17px/1.55 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; }
main { max-width: 680px; margin: 0 auto; padding: 48px 20px 64px; }
header { margin-bottom: 36px; }
header a { color: inherit; text-decoration: none; font-weight: 700; font-size: 22px; letter-spacing: -0.01em; }
h1 { font-size: 34px; line-height: 1.15; letter-spacing: -0.02em; margin: 0 0 8px; }
h2 { font-size: 21px; letter-spacing: -0.01em; margin: 36px 0 8px; }
.lead { font-size: 20px; color: var(--soft); margin: 0 0 28px; }
.updated { color: var(--soft); font-size: 15px; margin: 0 0 28px; }
a { color: var(--accent); }
ul { padding-left: 22px; }
footer { margin-top: 56px; padding-top: 20px; border-top: 1px solid var(--line); font-size: 15px; display: flex; gap: 20px; flex-wrap: wrap; }
footer a { color: var(--soft); }
`;

// The home page: the promo video's look. Its blue is the app icon's sea, its yellow the lemon, and the
// orange of the person's message in the conversation.
const homeStyle = `
:root { color-scheme: dark; --ink: #f5f5f7; --soft: #a9b6cc; --faint: #6f7d96; --deep: #030a17; --sea: #0b3570; --lemon: #f9dc2c; --bubble: #e6b866; --card: rgba(255,255,255,0.045); --line: rgba(255,255,255,0.09); }
* { box-sizing: border-box; }
html { -webkit-text-size-adjust: 100%; background: var(--deep); }
body { margin: 0; color: var(--ink); font: 17px/1.55 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Roboto, Helvetica, Arial, sans-serif; -webkit-font-smoothing: antialiased;
  background:
    radial-gradient(ellipse 90% 60% at 50% 0%, #1557a3 0%, var(--sea) 38%, #051a38 70%, transparent 100%),
    linear-gradient(var(--deep), var(--deep)); background-repeat: no-repeat; }
body::before { content: ""; position: absolute; inset: 0 0 auto; height: 900px; pointer-events: none; opacity: 0.55;
  background:
    radial-gradient(circle at 12% 22%, rgba(120,170,255,0.16) 0 26px, transparent 27px),
    radial-gradient(circle at 84% 14%, rgba(120,170,255,0.12) 0 40px, transparent 41px),
    radial-gradient(circle at 74% 56%, rgba(255,214,120,0.08) 0 18px, transparent 19px),
    radial-gradient(circle at 22% 70%, rgba(120,170,255,0.10) 0 14px, transparent 15px),
    radial-gradient(circle at 92% 78%, rgba(120,170,255,0.08) 0 30px, transparent 31px),
    radial-gradient(circle at 6% 48%, rgba(255,255,255,0.10) 0 4px, transparent 5px),
    radial-gradient(circle at 62% 30%, rgba(255,255,255,0.10) 0 3px, transparent 4px); filter: blur(6px); }
a { color: var(--bubble); }
section { position: relative; max-width: 1120px; margin: 0 auto; padding: 0 24px; }
.icon { display: block; border-radius: 22.5%; box-shadow: 0 0 0 1px rgba(255,255,255,0.08), 0 20px 60px rgba(249,220,44,0.18), 0 10px 30px rgba(0,0,0,0.5); }
.wordmark { font-weight: 700; font-size: 22px; letter-spacing: -0.01em; margin: 18px 0 0; }
.hero { text-align: center; padding-top: 88px; padding-bottom: 64px; display: flex; flex-direction: column; align-items: center; }
.hero .icon { animation: open 1.4s cubic-bezier(.2,.7,.2,1) both; }
@keyframes open { from { opacity: 0; transform: scale(0.82) rotate(-25deg); } to { opacity: 1; transform: none; } }
h1 { font-size: clamp(46px, 9vw, 96px); line-height: 1.02; letter-spacing: -0.035em; font-weight: 800; margin: 26px 0 0; }
h1 span { color: var(--lemon); }
.lead { font-size: clamp(18px, 2.2vw, 21px); color: var(--soft); max-width: 600px; margin: 22px auto 30px; }
.store { display: inline-block; line-height: 0; border-radius: 12px; transition: transform .2s; }
.store:hover { transform: translateY(-2px); }
.store img { height: 56px; width: auto; }
.fine { color: var(--faint); font-size: 14px; margin: 14px 0 0; }
.compare-wrap { padding-bottom: 120px; }
.compare { position: relative; overflow: hidden; border-radius: 22px; aspect-ratio: 16 / 9; box-shadow: 0 0 0 1px var(--line), 0 40px 120px rgba(0,0,0,0.6); background: #0a1424; }
.compare img { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover; display: block; }
.compare .before { clip-path: inset(0 calc(100% - var(--pos)) 0 0); }
.compare .handle { position: absolute; top: 0; bottom: 0; left: var(--pos); width: 2px; margin-left: -1px; background: rgba(255,255,255,0.85); box-shadow: 0 0 20px rgba(0,0,0,0.4); pointer-events: none; }
.compare .handle::after { content: "‹ ›"; position: absolute; top: 50%; left: 50%; transform: translate(-50%,-50%); width: 44px; height: 44px; border-radius: 50%; display: grid; place-items: center; font-size: 18px; font-weight: 600; letter-spacing: 2px; color: #fff; background: rgba(20,30,50,0.55); border: 1px solid rgba(255,255,255,0.5); -webkit-backdrop-filter: blur(12px); backdrop-filter: blur(12px); }
.compare input { position: absolute; inset: 0; width: 100%; height: 100%; margin: 0; opacity: 0; cursor: ew-resize; }
.tag { position: absolute; bottom: 16px; font-size: 11px; font-weight: 700; letter-spacing: 0.14em; text-transform: uppercase; color: rgba(255,255,255,0.85); padding: 5px 10px; border-radius: 99px; background: rgba(0,0,0,0.35); -webkit-backdrop-filter: blur(8px); backdrop-filter: blur(8px); pointer-events: none; }
.tag-before { left: 16px; } .tag-after { right: 16px; }
.caption { text-align: center; color: var(--faint); font-size: 14px; margin: 22px 0 0; display: flex; gap: 12px; justify-content: center; align-items: center; flex-wrap: wrap; }
.bubble, .chat .you { background: var(--bubble); color: #2a1d05; font-weight: 500; border-radius: 18px; padding: 7px 16px; font-size: 15px; }
.beat { display: grid; grid-template-columns: 5fr 7fr; gap: 64px; align-items: center; padding-bottom: 140px; }
.beat-flip { grid-template-columns: 7fr 5fr; }
.beat-flip .beat-text { order: 2; }
h2 { font-size: clamp(38px, 5.5vw, 60px); line-height: 1.05; letter-spacing: -0.03em; margin: 0 0 20px; font-weight: 800; }
.beat-text p { color: var(--soft); margin: 0 0 14px; }
.beat-media { margin: 0; }
.beat-media img { width: 100%; height: auto; display: block; border-radius: 28px; box-shadow: 0 30px 90px rgba(0,0,0,0.55); }
figcaption { color: var(--faint); font-size: 12px; margin-top: 10px; }
.chat { background: #05080f; border-radius: 40px; padding: 26px 20px 20px; box-shadow: 0 0 0 1px var(--line), 0 0 0 9px #11151d, 0 0 0 10px rgba(255,255,255,0.12), 0 40px 120px rgba(0,0,0,0.65); max-width: 420px; justify-self: center; font-size: 14px; line-height: 1.45; }
.chat p { margin: 0 0 10px; }
.chat .you { display: table; margin-left: auto; font-size: 14px; }
.chat .step { color: var(--soft); display: flex; gap: 8px; align-items: flex-start; }
.chat .dot { flex: none; width: 8px; height: 8px; margin-top: 6px; border-radius: 50%; background: var(--bubble); }
.chat img { width: 100%; height: auto; border-radius: 16px; display: block; margin: 4px 0 12px; }
.chat .reply { color: var(--ink); }
.chat .meta { color: var(--faint); font-size: 13px; }
.chips { display: flex; gap: 6px; flex-wrap: wrap; margin: 16px 0 10px; }
.chips span { font-size: 12px; color: var(--soft); border: 1px solid var(--line); background: var(--card); border-radius: 99px; padding: 4px 10px; }
.chat .composer { display: flex; justify-content: space-between; align-items: center; margin: 0; color: var(--faint); background: rgba(255,255,255,0.06); border-radius: 99px; padding: 8px 8px 8px 16px; }
.send { width: 28px; height: 28px; border-radius: 50%; display: grid; place-items: center; background: var(--bubble); color: #2a1d05; font-weight: 700; }
.points { display: grid; grid-template-columns: repeat(4, 1fr); gap: 18px; padding-bottom: 140px; }
.points div { background: var(--card); border: 1px solid var(--line); border-radius: 20px; padding: 22px; }
h3 { font-size: 17px; margin: 0 0 8px; }
.points p { color: var(--soft); font-size: 15px; margin: 0; }
.outro { text-align: center; display: flex; flex-direction: column; align-items: center; padding-bottom: 110px; }
.tagline { color: var(--soft); margin: 4px 0 28px; }
footer { max-width: 1120px; margin: 0 auto; padding: 22px 24px 40px; border-top: 1px solid var(--line); font-size: 14px; display: flex; gap: 22px; flex-wrap: wrap; }
footer a { color: var(--faint); text-decoration: none; }
footer a:hover { color: var(--soft); }
@media (max-width: 900px) {
  .beat, .beat-flip { grid-template-columns: 1fr; gap: 36px; padding-bottom: 100px; }
  .beat-flip .beat-text { order: 0; }
  .points { grid-template-columns: 1fr 1fr; padding-bottom: 100px; }
  .compare-wrap { padding-bottom: 100px; }
}
@media (max-width: 560px) {
  .hero { padding-top: 56px; }
  .points { grid-template-columns: 1fr; }
  .compare { border-radius: 14px; }
}
@media (prefers-reduced-motion: reduce) { .hero .icon { animation: none; } .store { transition: none; } }
`;

// Drags the line between before and after. Without it the page shows half of each.
const homeScript = `for (const c of document.querySelectorAll(".compare")) {
  const input = c.querySelector("input");
  input.addEventListener("input", () => c.style.setProperty("--pos", input.value + "%"));
}
`;

function head(page: Page, css: string): string {
  return `<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${page.title}</title>
${page.description ? `<meta name="description" content="${page.description}">` : ""}
<meta name="apple-itunes-app" content="app-id=${appStoreId}">
<link rel="icon" href="/media/icon.png">
<link rel="apple-touch-icon" href="/media/icon.png">
<style>${css}</style>`;
}

const footer = `<footer><a href="/">Oscuru</a><a href="https://apps.apple.com/app/oscuru/id${appStoreId}">App Store</a><a href="/support">Support</a><a href="/privacy">Privacy policy</a></footer>`;

function render(page: Page): string {
  if (page.home) {
    return `<!doctype html>
<html lang="en">
<head>
${head(page, homeStyle)}
<meta name="theme-color" content="#0b3570">
<meta property="og:title" content="Oscuru · Shoot RAW. Say the rest.">
<meta property="og:description" content="${page.description}">
<meta property="og:image" content="https://oscuru.com/media/after.jpg">
<meta name="twitter:card" content="summary_large_image">
<script src="/home.js" defer></script>
</head>
<body>
<main>
${page.body}
</main>
${footer}
</body>
</html>
`;
  }
  return `<!doctype html>
<html lang="en">
<head>
${head(page, style)}
</head>
<body>
<main>
<header><a href="/">Oscuru</a></header>
${page.body}
${footer}
</main>
</body>
</html>
`;
}

const headers = {
  "content-type": "text/html; charset=utf-8",
  "cache-control": "public, max-age=3600",
  "content-security-policy": "default-src 'none'; img-src 'self'; script-src 'self'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer",
};

// The pictures (media/; after.jpg, before.jpg and camera.jpg are frames of the promo video) and the home page's script.
const files: Record<string, { body: ArrayBuffer | string; type: string }> = {
  "/media/icon.png": { body: icon, type: "image/png" },
  "/media/app-store-badge.svg": { body: badge, type: "image/svg+xml" },
  "/media/before.jpg": { body: before, type: "image/jpeg" },
  "/media/after.jpg": { body: after, type: "image/jpeg" },
  "/media/camera.jpg": { body: camera, type: "image/jpeg" },
  "/home.js": { body: homeScript, type: "text/javascript; charset=utf-8" },
};

export default {
  fetch(request: Request): Response {
    const url = new URL(request.url);
    if (url.hostname.startsWith("www.")) return Response.redirect(`https://oscuru.com${url.pathname}`, 301);
    if (request.method !== "GET" && request.method !== "HEAD") return new Response(null, { status: 405, headers: { allow: "GET, HEAD" } });
    const file = files[url.pathname];
    if (file) {
      return new Response(request.method === "HEAD" ? null : file.body, {
        headers: { "content-type": file.type, "cache-control": "public, max-age=86400", "x-content-type-options": "nosniff", "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'" },
      });
    }
    const page = pages[url.pathname.replace(/\/+$/, "") || "/"];
    const body = request.method === "HEAD" ? null : render(page ?? notFound);
    return new Response(body, { status: page ? 200 : 404, headers });
  },
};
