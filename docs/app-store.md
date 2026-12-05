# Publishing on the App Store

What App Store Connect asks for, and what to answer, for the app as it is. The answers are in
`scripts/app-store/listing.json`, and `scripts/asc.py listing` puts them in App Store Connect (see
[Putting it in](#putting-it-in)), and `scripts/asc.py submit` sends the version to App Review. App
Store Connect's API cannot reach two things, which are done by hand: App Privacy and the EU trader
status.

## Screenshots

The **App Store screenshots** workflow makes them: run it from the Actions tab (it also runs when
what it is made from changes). Its `app-store-screenshots` artifact has:

- `en/01-edit.png` … `en/07-credits.png` and `it/01-edit.png` … `it/07-credits.png`: 1320 × 2868,
  the 6.9-inch iPhone size. It is the only size needed: App Store Connect scales it for smaller
  iPhones. `asc.py listing` puts each language's seven under **iPhone 6.9" Display**, in the
  version's English (U.K.) and Italian localizations, in their order.
- `in-app-purchase-review.png`: the Credits screen, for App Review (below).

How they are made: `scripts/app-store-screenshots.sh` runs the `AppStoreScreenshots` UI test on the
largest iPhone simulator in each language, on real photos (`ios/Tests/Showcase`, under the Unsplash
License) with the played-back model, and `scripts/app-store/compose.js` puts the words of
`scripts/app-store/captions.json` above each. The order and the words are changed there.

The app's icon comes with the build (`AppIcon`, 1024 × 1024, no transparency, with dark and tinted
versions; its source is `ios/App/Icon`): nothing to upload.

## In-app purchases

The three credit packs are made in App Store Connect (product IDs as in `CreditPack.ids`, and their
prices). Their names and descriptions in English and Italian, App Review's note and screenshot
(`in-app-purchase-review.png`, the same for all three) are in `listing.json`. The first packs go to
review with the first version.

## App Privacy

Under **App Privacy**, answer **Yes, we collect data from this app**, then select these five data
types:

| Data type | What it is | Linked to the user | Used for tracking | Purpose |
| --- | --- | --- | --- | --- |
| Photos or Videos | The smaller copies of a photo (and of pictures a style is made from) the assistant is sent | No | No | App Functionality |
| Other User Content | What the person writes to the assistant | No | No | App Functionality |
| User ID | The App Store's identifier for the Apple ID (`AppTransaction`), which the credits are kept under | Yes | No | App Functionality |
| Purchase History | The credit packs bought, and refunds | Yes | No | App Functionality |
| Product Interaction | A record of each request to the assistant: when, which model, tokens and cost, with the account; and the credit spent | Yes | No | App Functionality |

Why these:

- Apple counts data as collected when it is kept longer than it takes to answer the request.
  Oscuru's server and Cloudflare's gateway keep no photos or words (`store: false`, and the gateway
  logs no payloads), but OpenAI, which runs the model, may keep API inputs for up to 30 days to
  detect abuse. So photos and words are declared. They reach OpenAI without anything that says
  whose they are, and Oscuru keeps no copy to match them with, so they are not linked.
- The server's database keeps the account's identifier, its purchases and what it has spent, for
  as long as the account has credits; the gateway's logs keep each request's model, tokens and cost
  with the account (for a few days: the charge is read from them). These are what an account is,
  so they are linked.
- Nothing else leaves the phone. The camera and the photo library are used on the phone; what is
  sent has no location (no GPS) or other metadata; there are no analytics, crash-reporting or
  advertising SDKs; the Worker keeps no request logs (invocation logs are off); payment is Apple's.
  Crash reports Apple collects (TestFlight, or people who share analytics) are Apple's to declare.
- No tracking: nothing is combined with other companies' data or used for advertising.

If you look at the gateway's per-account usage to understand how people use the app, add
**Analytics** as a purpose of Product Interaction. If OpenAI approves Zero Data Retention for the
project, Photos or Videos and Other User Content stop being collected and come off the label.

The privacy policy (`site/pages/privacy.html`, published at https://oscuru.com/privacy) says the
same. App Store Connect's **Privacy Policy URL** is that address; the app links to it too, in
Settings.

## Age rating

Every answer is **None** or **No** (`ageRating` in `listing.json`); the rating comes out **4+**.

- In-app controls: Parental Controls, No; Age Assurance, No.
- Capabilities: Unrestricted Web Access, No; User-Generated Content, No (photos stay on the phone
  unless the person shares them through the system); Social Media, No; Messaging and Chat, No (the
  assistant is not another person); Shared Location, No; Advertising, No.
- Mature themes (profanity, horror, alcohol, tobacco or drugs, dating), medical or wellness,
  sexuality or nudity, violence and weapons: None. The assistant only edits photos.
- Chance-based activities (gambling, simulated gambling, contests, loot boxes): None. Credit packs
  are bought at a known price for a known amount of credit.
- Made for Kids: No. No higher rating than the one calculated.

## Other questions

- **Export compliance**: the app uses only the system's HTTPS (`ITSAppUsesNonExemptEncryption` is
  false in `Info.plist`), so builds need no documents.
- **Content rights**: the app shows no third-party content.
- **Category**: Photo & Video.
- **Price**: free, with the credit packs as consumable in-app purchases. `asc.py listing` sets the
  price only when there is none, so a choice made later in App Store Connect stays.
- **Where**: everywhere but China mainland (`unavailableTerritories` in `listing.json`). Since
  November 2026 an app sold there needs declarations for AI-generated content and a security
  assessment, backed by filings with Chinese regulators, and App Store Connect will not take a
  submission without them.
- **App Review**: the notes say how to reach the assistant (it needs credits, bought with App
  Review's sandbox purchases, which the server accepts) and that there is no sign-in. The contact's
  name and phone are the owner's to give.
- **Support URL**: https://oscuru.com/support, which gives support@oscuru.com (Cloudflare Email
  Routing, forwarded to the developer's inbox), as the privacy policy does.
- **Server notifications**: Version 2, for both Production and Sandbox, at
  `https://api.oscuru.com/apple/notifications` (`server/README.md`).

## The listing

Name, subtitle, promotional text, description and keywords are in `listing.json`, in English
(U.K.), the app's primary language in App Store Connect, and Italian. Subtitles are 30 characters at
most, promotional text 170 and keywords 100: commas without spaces, no words already in the name or
subtitle (they count anyway), and no other apps' names. The version number there is the one the
build says (`MARKETING_VERSION` in `ios/project.yml`), and each language's `whatsNew` says what that
version changes: rewrite it with every new version number. App Store Connect shows it, and takes it,
only for updates, so the first version went without it.

## Putting it in

App Store Connect's key lives with the build that sends Oscuru to TestFlight, so the listing goes in
from the same place: the temporary workflow `.github/workflows/oscuru-app-store.yml` in putia-app, on
the `claude/youthful-gates-jldvp7` branch. Write an Oscuru commit hash to
`.github/oscuru-listing-request` there and push; add ` check` after the hash to only see what would
change, ` submit` to then send the version, with the credit packs ready to go with it, to App
Review (`asc.py submit`, which prints Apple's reasons when it will not take it), or ` prices` to only
read what each credit pack sells for and brings in, in every territory (`asc.py prices`; see Credits
in `server/README.md`). The workflow waits for that commit's App Store screenshots, if they are being made, and runs
`scripts/asc.py listing` with them. It changes only what differs from `listing.json`, so it can run
again after any change, and it ends by saying what is still to do by hand: App Privacy (above), the
EU trader status (Business > Agreements > Compliance), and App Review's contact name and phone (the
review notes follow on the next run).

A new version number becomes a new version in App Store Connect, with the newest processed build of
that number. App Store Connect has room for one version on its way at a time: while one is with App
Review, or approved and not yet released, the listing says the new one waits, and is run again once
that one is out. A version App Review turned back is still the one being made, so it takes the new
number instead. `asc.py submit` sends it again in the submission App Review turned back, which takes
nothing more but still holds the version and the credit packs that went with it: the rejected
version, with its new build and notes, is marked resolved and the submission goes back as it is.
