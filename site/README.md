# oscuru.com

The privacy policy (`/privacy`) and the support page (`/support`) that App Store Connect and the app link to, and a
home page, served by the Worker `oscuru-site` on `oscuru.com` (`www.oscuru.com` redirects there). Each page's own
words are in `pages/`; the frame they share (title, style, links) is in `src/index.ts`.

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
