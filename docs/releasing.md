# Deploying and releasing

For agents in a Claude Code cloud session: how to deploy the server and oscuru.com, send the app to TestFlight and
App Review, and start another app on the App Store, and which secrets there are on GitHub and what uses each. The
documents linked say what each step does in detail.

## What a session can and cannot do

- It pushes to its branches, and that is how it starts the workflows below. Those that reach Apple are in the
  putia-app repository: a session that does not have it attaches it, with push access, with the `add_repo` tool.
- It reaches Cloudflare's API only if its cloud environment has a network secret for `api.cloudflare.com` (the
  `get_environment` tool lists them by host). The proxy adds the token to each request; the session never sees it.
  Without one, ask the owner for a session in the environment that has it.
- It cannot read or list GitHub's secrets, start a workflow by hand or re-run a job: GitHub's API refuses these
  through the session's proxy. That is why the App Store workflows start on a push of a request file.
- It holds no Apple key, but it reaches App Store Connect through those workflows, which hold the keys: to read it as
  well as to change it. Where a version stands with App Review is a `check` away (below), so look before asking the
  owner. What Apple's API cannot do is the owner's, on Apple's websites.

## Cloudflare: the server and oscuru.com

This repository has no Cloudflare secrets, so both Workers are deployed from a session:

```sh
cd server        # or site, for oscuru.com
npm ci
NODE_USE_ENV_PROXY=1 CLOUDFLARE_API_TOKEN=proxy-injected npx cf deploy --message "<what changed>"
```

The token is set only so that `cf` starts: the proxy puts the real one in its place. `NODE_USE_ENV_PROXY=1` sends
Node's own requests through the proxy. Run the server's checks and its end-to-end run first (`server/README.md`,
Working on it). The gateway, the model and the Worker's own secret are set up in Cloudflare, not by a deploy
(`server/README.md`, Setting it up).

`.github/workflows/server.yml` deploys the server on every change to `server/` on main once this repository has the
secrets `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID`. It has neither, so on main it says so and stops.

## TestFlight, App Review and crash reports

Oscuru has no Apple secrets of its own yet. Its workflows live in the putia-app repository, which has the team's, on
the branch `claude/youthful-gates-jldvp7`: a temporary arrangement the owner approved. Each runs when a push to that
branch changes its request file, which names an Oscuru commit by its full hash. Push the commit first: the run uses
that commit's scripts.

| Request file | Write | Workflow | What it does |
| --- | --- | --- | --- |
| `.github/oscuru-build-request` | `<hash>` | `oscuru-testflight.yml` | Builds that commit, signs it and uploads it with the next build number, then gives it to the testers and to Apple's beta review |
| `.github/oscuru-listing-request` | `<hash>`, `<hash> check`, `<hash> submit` or `<hash> prices` | `oscuru-app-store.yml` | Puts the listing and the screenshots in App Store Connect. `check` changes nothing: it says where each version stands, what the listing would change and whether a version could be sent. `submit` then sends the version to App Review with the credit packs, and `prices` only reads what each pack sells for and brings in (`docs/app-store.md`, Putting it in) |
| `.github/oscuru-crash-request` | `<hash>` | `oscuru-crashes.yml` | Reads TestFlight crash submissions. Use a commit with the public summary safeguard. Actions keeps only build numbers, fixed diagnostic terms and recognized stack locations. |

Where a version stands: write `<hash> check` and read the run's log. The `now: TestFlight` line shows the latest
upload for the requested version, processing status and separate internal and external testing states.
The `now: versions` line lists each version with
its state in App Store Connect (`WAITING_FOR_REVIEW`, `IN_REVIEW`, `PENDING_DEVELOPER_RELEASE`,
`READY_FOR_DISTRIBUTION` and so on), and the submit check after it says whether one can be sent. A version with App
Review takes no new build: the owner first removes it from review in App Store Connect, which the scripts do not do.

Distinguish diagnostic terms found anywhere in a report from frames on the crashing thread. The public summary restricts those frames to known symbols and source file names with line numbers. Keep full logs private. The local `asc.py crashes` command with an authorized key can save them outside Actions.

Change nothing else on that branch: it is Putia's, and public. Follow a run with
`gh api "repos/Maaarcocr/putia-app/actions/runs?branch=claude/youthful-gates-jldvp7&per_page=3"`, then its jobs
(`.../actions/runs/<run>/jobs`) and a job's log (`.../actions/jobs/<job>/logs`).

For a benchmark meant only for existing internal testers, put `TestFlight: internal` on its own
line after a blank line at the end of the requested commit message. The internal group already
receives every upload. Both tester setup and external sharing skip that commit, including beta
review. Check the internal testing state with `<hash> check` once Apple has processed the upload.

How a build is made: `scripts/testflight.sh` signs, archives and uploads the app, and `scripts/asc.py` handles App
Store Connect: it finds the bundle ID, the app and the provisioning profile, picks the next build number, keeps the
internal group "Me" that gets every build, and shares each build with the testers' group "Friends", which people join
with its invitation link. A new version is a new `MARKETING_VERSION` in `ios/project.yml`, with new `whatsNew` in
`scripts/app-store/listing.json` (`docs/app-store.md`, The listing).

The team's TestFlight key does not have the Admin role, so it cannot register identifiers or create profiles. These
were made by hand once: the App ID `com.rudilosso.oscuru`, the profile "Oscuru App Store" and the App Store Connect
app (Apple ID 6838299074). When the distribution certificate is renewed, the profile is made again by hand too.

To make Oscuru independent of putia-app, the owner adds the secrets below to this repository (GitHub cannot copy
secrets between repositories: they are uploaded again from their files) and the variable `TEAM_ID`; the workflows
move here, and the ones in putia-app are deleted.

## Another app on the App Store

Apple's API cannot create an app, and the team's TestFlight key cannot register an identifier or make a profile, so
the owner does these once, on Apple's websites:

1. **The App ID**: developer.apple.com → Certificates, IDs & Profiles → Identifiers → + → App IDs → App, with an
   explicit bundle ID and the capabilities the app uses.
2. **The profile**: Profiles → + → App Store Connect, for that App ID, with the team's Apple Distribution certificate
   (the one in `APPLE_DISTRIBUTION_P12_BASE64`).
3. **The app**: App Store Connect → Apps → + → New App → iOS: name, primary language, bundle ID, SKU. Workflows ask
   for its Apple ID, a number.
4. **In-app purchases**, if any: their product IDs and prices, in App Store Connect, as Oscuru's credit packs were.

Then, from a session:

- **Builds**: a TestFlight workflow in the app's repository, with the secrets below. Putia's and Ammutta's
  (`docs/testflight.md` in each) run by hand from main and take the profile as a secret; Oscuru's finds the bundle
  ID, the app and the profile through the API (`asc.py prepare`), and while one is missing says what to make and
  waits.
- **The listing**: a copy of `scripts/asc.py` and `scripts/app-store/`, with the app's own `BUNDLE_ID`, `APP_NAME`,
  `listing.json`, captions and screenshots, run with a key with the App Manager role. It puts in the listing, the
  screenshots and the in-app purchases' names and review notes, and sends the version to App Review.

Before the first review the owner still answers App Privacy and the EU trader status, and gives App Review's contact
name and phone (`docs/app-store.md`).

## The secrets on GitHub

Repository secrets, which the owner sets (the repository's Settings → Secrets and variables → Actions, or
`gh secret set NAME < file` from the file itself). A workflow reads them as `${{ secrets.NAME }}`, in its own
repository only; nobody can read them back, and pull requests from forks never get them. putia-app, ammutta-ios and
this repository are public: anyone who can push to one can change its workflows and so reach its secrets.

| Secret | What it is | In | Used for |
| --- | --- | --- | --- |
| `APPLE_DISTRIBUTION_P12_BASE64`, `APPLE_DISTRIBUTION_P12_PASSWORD` | The team's Apple Distribution certificate (the `.p12`, in base64) and its password | putia-app, ammutta-ios | Signing every app's builds, Oscuru's included |
| `APPLE_APP_STORE_PROFILE_BASE64` | The app's App Store profile (the `.mobileprovision`, in base64); Ammutta's widgets have their own, `APPLE_APP_STORE_WIDGETS_PROFILE_BASE64` | putia-app (Putia's), ammutta-ios (Ammutta's) | Signing that app. Oscuru's profile is fetched through the API instead |
| `ASC_PRIVATE_KEY_BASE64`, `ASC_KEY_ID`, `ASC_ISSUER_ID` | The team's App Store Connect API key (the `.p8`, in base64; not Admin), its ID and the team's issuer ID | putia-app, ammutta-ios | Each app's uploads to TestFlight; Oscuru's builds, testers and crash reports |
| `OSCURU_ASC_PRIVATE_KEY`, `OSCURU_ASC_KEY_ID` | An App Store Connect key with the App Manager role (the `.p8`'s text as it is, not base64), under the same issuer | putia-app | Oscuru's listing and App Review |

Beside them, variables (not secret): `PUTIA_TEAM_ID` in putia-app, the team ID Oscuru's builds use, and the optional
`OSCURU_PRIVACY_URL` and `OSCURU_TESTER_LIMIT` (`scripts/asc.py`); Putia's and Ammutta's own are in their
`docs/testflight.md`.

Named in workflows but set nowhere: `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` (each repository's
`server.yml`, which stops without them; Workers are deployed from a session, above), and in this repository
`EXPO_TOKEN` with the three `ASC_*` (`expo-build.yml`, the Expo route, not used: `docs/expo.md`).

Not on GitHub at all: the Cloudflare token sessions deploy with (a network secret of their cloud environment), the
server's own `CF_API_TOKEN` (a Worker secret: `server/README.md`), and the AI providers' keys (in AI Gateway).
