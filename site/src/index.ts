import index from "../pages/index.html";
import missing from "../pages/404.html";
import privacy from "../pages/privacy.html";
import support from "../pages/support.html";

// oscuru.com (README.md): the privacy policy and the support page that App Store Connect and the
// app link to, and a home page. Each page's own words are in pages/; the frame they share is here.

interface Page {
  title: string;
  description: string;
  body: string;
}

const pages: Record<string, Page> = {
  "/": { title: "Oscuru", description: "A RAW camera and photo editor for iPhone that you talk to.", body: index },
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

function render(page: Page): string {
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${page.title}</title>
${page.description ? `<meta name="description" content="${page.description}">` : ""}
<style>${style}</style>
</head>
<body>
<main>
<header><a href="/">Oscuru</a></header>
${page.body}
<footer><a href="/">Oscuru</a><a href="/support">Support</a><a href="/privacy">Privacy policy</a></footer>
</main>
</body>
</html>
`;
}

const headers = {
  "content-type": "text/html; charset=utf-8",
  "cache-control": "public, max-age=3600",
  "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer",
};

export default {
  fetch(request: Request): Response {
    const url = new URL(request.url);
    if (url.hostname.startsWith("www.")) return Response.redirect(`https://oscuru.com${url.pathname}`, 301);
    if (request.method !== "GET" && request.method !== "HEAD") return new Response(null, { status: 405, headers: { allow: "GET, HEAD" } });
    const page = pages[url.pathname.replace(/\/+$/, "") || "/"];
    const body = request.method === "HEAD" ? null : render(page ?? notFound);
    return new Response(body, { status: page ? 200 : 404, headers });
  },
};
