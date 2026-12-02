# Publishing on the App Store

What App Store Connect asks for, and what to answer, for the app as it is.

## Screenshots

The **App Store screenshots** workflow makes them: run it from the Actions tab (it also runs when
what it is made from changes). Its `app-store-screenshots` artifact has:

- `en/01-edit.png` … `en/07-credits.png` and `it/01-edit.png` … `it/07-credits.png`: 1320 × 2868,
  the 6.9-inch iPhone size. It is the only size needed: App Store Connect scales it for smaller
  iPhones. Upload each language's seven under **iPhone 6.9" Display**, in the version's English
  (U.S.) and Italian localizations, in their order.
- `in-app-purchase-review.png`: the Credits screen, for App Review (below).

How they are made: `scripts/app-store-screenshots.sh` runs the `AppStoreScreenshots` UI test on the
largest iPhone simulator in each language, on real photos (`ios/Tests/Showcase`, under the Unsplash
License) with the played-back model, and `scripts/app-store/compose.js` puts the words of
`scripts/app-store/captions.json` above each. The order and the words are changed there.

The app's icon comes with the build (`AppIcon`, 1024 × 1024, no transparency, with dark and tinted
versions; its source is `ios/App/Icon`): nothing to upload.

## In-app purchases

Each credit pack needs, under **App Review Information**, a screenshot (use
`in-app-purchase-review.png` for all three) and a note, such as: "Credits pay for the assistant,
which edits photos when asked in words. A pack's credits are added to the balance on this screen
(Settings > Credits); each request to the assistant spends some, by what it cost."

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

Answer **None** or **No** to everything; the rating comes out **4+**.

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
- **Price**: free, with the credit packs as consumable in-app purchases.
- **App Review notes**: "The assistant edits the photo when asked in words (for example 'make it
  warmer'); before the first request the app asks whether it may send the photo to the AI model.
  It needs credits: buy a pack in Settings > Credits (App Review's purchases are sandbox
  purchases, which the server accepts). No sign-in: the account is the Apple ID."
- **Support URL**: https://oscuru.com/support, which gives support@oscuru.com (Cloudflare Email
  Routing, forwarded to the developer's inbox), as the privacy policy does.

## The listing

Name: **Oscuru**. Subtitle (30 characters at most):

- English: `RAW photos, edited in words`
- Italiano: `Foto RAW, modificate a parole`

Promotional text:

- English: Say how you want a photo to look, and Oscuru edits the RAW file, step by step, keeping
  every version and the original.
- Italiano: Scrivi come vuoi la foto e Oscuru modifica il file RAW, passo dopo passo, conservando
  ogni versione e l'originale.

Description, English:

> Oscuru is a RAW camera and photo editor that you talk to. Say what you want, "make it cinematic
> and bring back the sky", and its assistant edits the photo the way a colourist would: exposure,
> curves, colour, local adjustments, step by step. You see each step it takes, every version is
> kept, and the original is never touched. Nothing is generated or painted in: it develops what
> your camera recorded.
>
> Make a style from pictures you love, or describe one in words: the assistant makes the look on a
> copy of one of your photos, names it and saves it. Put it on as many photos as you like, in one
> go.
>
> Shoot RAW with a camera where every setting is yours: shutter speed, ISO, focus and exposure on
> a dial, a histogram, a level and a grid. Develop and share full-quality photos, or save them to
> your library.
>
> No account and no subscription. The assistant is paid for with credits you buy once and keep;
> everything else is free. Your photos stay on your iPhone and are sent to the AI model only when
> you ask it for something, after you have said it may.

Description, Italiano:

> Oscuru è una fotocamera RAW e un editor di foto con cui parli. Scrivi cosa vuoi, "rendila
> cinematografica e recupera il cielo", e il suo assistente modifica la foto come farebbe un
> colorist: esposizione, curve, colore, regolazioni locali, passo dopo passo. Vedi ogni passaggio
> che compie, ogni versione resta e l'originale non viene mai toccato. Non genera né dipinge
> nulla: sviluppa ciò che la tua fotocamera ha registrato.
>
> Crea uno stile dalle foto che ami, o descrivilo a parole: l'assistente crea il look su una copia
> di una delle tue foto, gli dà un nome e lo salva. Applicalo a tutte le foto che vuoi, in un colpo
> solo.
>
> Scatta in RAW con una fotocamera in cui decidi tu ogni valore: tempo, ISO, messa a fuoco ed
> esposizione su una ghiera, l'istogramma, la livella e la griglia. Sviluppa e condividi le foto a
> piena qualità, o salvale nella tua libreria.
>
> Nessun account e nessun abbonamento. L'assistente si paga con crediti che compri una volta e
> restano tuoi; tutto il resto è gratis. Le tue foto restano sul tuo iPhone e vengono inviate al
> modello di IA solo quando gli chiedi qualcosa, dopo che hai detto che può farlo.

Keywords (100 characters at most, commas without spaces; the name's and subtitle's words already
count, so they are not repeated, and other apps' names are not allowed):

- English: `camera,editor,ai,assistant,dng,proraw,color,grading,preset,filter,manual,develop,style,look,film`
- Italiano: `fotocamera,editor,ia,assistente,dng,proraw,colore,correzione,preset,filtri,manuale,stile,pellicola`
