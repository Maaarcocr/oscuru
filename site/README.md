# oscuru.com

The privacy policy (`/privacy`) and the support page (`/support`) that App Store Connect and the app link to, and a
home page, served by the Worker `oscuru-site` on `oscuru.com` (`www.oscuru.com` redirects there). Each page's own
words are in `pages/`; the frame they share (title, style, links) is in `src/index.ts`. The home page has a frame of its
own there, after the 30-second promo video: its blue and yellow, its two lines ("Shoot RAW. Say the rest."), its
before and after, and a link to the App Store (`apps.apple.com/app/oscuru/id6838299074`).

Its pictures are in `media/`, named `*.bin` so the build brings them into the Worker as bytes (Wrangler's default rule
for `.bin`); `src/index.ts` serves each one with its type. `before`, `after` and `camera` are frames of the promo video
(the before is scaled by 1.0115 to line up with the after, and both are cropped above the video's labels), `icon` is the
app icon at 256 px, and `app-store-badge.svg` is Apple's own badge (from Apple's marketing tools; don't change it).

```sh
npm ci
npx cf dev       # http://localhost:8787
npx cf deploy
```

`npx cf auth login` once first, as for the server (`server/README.md`). The privacy policy says what the app and the
server do with people's data: when either changes what it sends or keeps, change `pages/privacy.html` and its date,
and the privacy labels in `docs/app-store.md` with it.

`support@oscuru.com` is an address of Cloudflare Email Routing on the `oscuru.com` zone, which forwards it to the
developer's own inbox.
