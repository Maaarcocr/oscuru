// The phone's screen in the film, drawn from a state: show(state) builds the screen and resolves
// once it is laid out and painted. tools/ui.cjs calls it for each state the film needs.
//
// Positions are the app's, in points (CSS pixels at ?scale=1), as the mock-up has them; the
// thread's are the 02-edit screenshot's, with how SwiftUI stacks a turn (PhotoView.swift) giving
// the states before it. Words are the app's (Localizable.xcstrings).

const PHOTOS = 'build/photos/';
const MOCKUP = '../mockup/assets/';
const screen = document.getElementById('film');

const ease = (x) => x * x * (3 - 2 * x);
const lerp = (a, b, t) => a + (b - a) * t;
const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;');

// --- Text measured as the page draws it ---------------------------------------------------------

const ruler = document.createElement('div');
ruler.style.cssText = 'position:absolute;left:-10000px;top:0;visibility:hidden';
document.body.appendChild(ruler);

/** How many lines `text` takes in `cls` (e.g. 'subheadline'), `width` points wide; and its width. */
function measure(text, cls, width) {
  ruler.innerHTML = `<span class="t ${cls}" style="position:static;display:inline-block;${width ? `width:${width}px;white-space:normal` : ''}">${esc(text)}</span>`;
  const el = ruler.firstChild;
  const z = zoom();
  const lh = parseFloat(getComputedStyle(el).lineHeight);
  const box = el.getBoundingClientRect();
  return { lines: Math.max(1, Math.round(box.height / z / lh)), width: box.width / z };
}

// SF Pro's ascent, of its size.
const ascent = (s) => 0.9521484375 * s;

// --- The camera ---------------------------------------------------------------------------------

// Where the viewfinder is (CameraView: the top bar's 52 points, 8 more, then 3:4 the full width).
const VF = { x: 0, y: 122, w: 440, h: 586.6666667 };

let histogramPath = null;

/** The histogram as the app draws it (CameraInstruments.swift): 48 bins of luma, each by the square root of its share of the peak. */
async function histogram() {
  if (histogramPath) return histogramPath;
  const img = new Image();
  img.src = PHOTOS + 'viewfinder.png';
  await img.decode();
  const c = document.createElement('canvas');
  c.width = img.naturalWidth; c.height = img.naturalHeight;
  const g = c.getContext('2d');
  g.drawImage(img, 0, 0);
  const px = g.getImageData(0, 0, c.width, c.height).data;
  const bins = new Array(48).fill(0);
  for (let i = 0; i < px.length; i += 4) {
    const y = 0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2];
    bins[Math.min(47, Math.floor(y * 48 / 256))]++;
  }
  const peak = Math.max(...bins);
  const w = 52, h = 26;
  let d = `M0 ${h}`;
  bins.forEach((n, i) => {
    const top = h * (1 - Math.sqrt(n / peak));
    d += `L${(w * i / 48).toFixed(3)} ${top.toFixed(3)}L${(w * (i + 1) / 48).toFixed(3)} ${top.toFixed(3)}`;
  });
  histogramPath = d + `L${w} ${h}Z`;
  return histogramPath;
}

async function camera(s) {
  const press = s.press || 0, blink = s.blink || 0, last = s.last || 0;
  // The shot, as the camera shows it: the world upright on a phone held on its side (top to the left).
  const vw = VF.h, vh = VF.w;
  const shutter = 1 - 0.1 * press;
  return `
  <div class="viewfinder" data-corner="18" style="left:${VF.x}px;top:${VF.y}px;width:${VF.w}px;height:${VF.h}px">
    <img src="${PHOTOS}viewfinder.png" style="left:${(VF.w - vw) / 2}px;top:${(VF.h - vh) / 2}px;width:${vw}px;height:${vh}px;transform:rotate(90deg)" alt="">
    <div style="position:absolute;inset:0;background:#000;opacity:${blink}"></div>
  </div>
  <div class="glass" style="left:155px;top:648.6666667px;width:130px;height:46px"></div>
  <div class="lens-selected" style="left:201px;top:652.6666667px"></div>
  <span class="t footnote semibold tnum lens" style="--b:676.33px;left:159px">0.5</span>
  <span class="t footnote semibold tnum lens tint" style="--b:676.33px;left:201px">1×</span>
  <span class="t footnote semibold tnum lens" style="--b:676.33px;left:243px">3</span>

  <div class="plate px" data-at="16 66 44 44" style="background-image:url(${MOCKUP}glass-circle-camera.png)"></div>
  <i data-icon="xmark-semibold" class="on-glass" data-box="31.028 81.333 13.664 13.669"></i>
  <img class="px" src="${MOCKUP}glass-mode-zero.png" data-at="118 70 196 37" alt="">
  <span class="t caption semibold" style="--b:92.33px;left:133.33px;color:#000">Zero processing</span>
  <span class="t caption semibold" style="--b:92.33px;left:250.66px">ProRAW</span>
  <svg class="histogram" data-corner="5" style="left:372px;top:75px;width:52px;height:26px" viewBox="0 0 52 26"><path d="${await histogram()}"/></svg>

  <span class="t footnote semibold tnum value aperture" style="--b:738.33px;left:10px">ƒ1.8</span>
  <span class="t footnote semibold tnum value" style="--b:738.33px;left:94px">1/1250</span>
  <span class="t footnote semibold tnum value" style="--b:738.33px;left:178px">ISO 80</span>
  <span class="t footnote semibold tnum value" style="--b:738.33px;left:262px">AF</span>
  <span class="t footnote semibold tnum value" style="--b:738.33px;left:346px">±0</span>

  <img class="px" src="${MOCKUP}shutter.png" data-at="179 796.3333333 82 82" alt=""
       style="transform:translate(123px,123px) scale(${shutter}) translate(-123px,-123px)">
  <div style="left:32px;top:809.3333333px;width:56px;height:56px;opacity:${Math.min(1, last * 1.6)};transform:scale(${0.6 + 0.4 * last})">
    <div class="last-shot" data-corner="12" style="position:absolute;inset:0"><img src="${PHOTOS}original.png" alt=""></div>
    <div class="last-shot-rim" data-corner="12" style="position:absolute;inset:0"></div>
  </div>
  <div class="round-button" style="left:358px;top:815.33px"></div>
  <i data-icon="grid" style="color:#fff" data-box="371.675 829.237 16.877 16.457"></i>`;
}

// --- A photo's conversation ---------------------------------------------------------------------

const PROMPT = 'Make it cinematic and bring back the sky';
const REPLY = 'I gave it a cinematic grade: deeper contrast and blacks, cool shadows against the warm light on the rock. Then I brought the sky back, deeper and bluer above the peaks, with a mask that leaves the rock and the snow as they were.';
const IDEAS = ['Cinematic', 'Recover the sky', 'Natural colour', 'Black & white'];

// The thread, in points from the top of its content (its first padding included). The scroll view
// starts under the title bar, at 117; in 02-edit it is scrolled 83 points, to its end.
const TOP = 117;
const T = {
  captionBaseline: 24.87, card1: 40, cardW: 408, cardH: 272.6666667,
  bubble: 334.6666667, bubbleH: 38.3333333, bubbleTextBaseline: 25.3333333,
  reply: 385,                 // the bubble's bottom, then 12
  doneCard: 505, stepsBaseline: 801.5, doneScroll: 83,
};

/** The spinner of a small ProgressView: eight spokes, the brightest at `phase` (0..8), turning clockwise. */
function spinner(phase) {
  let spokes = '';
  for (let k = 0; k < 8; k++) {
    const age = ((phase - k) % 8 + 8) % 8;            // 0 for the newest
    const alpha = 1 - 0.8 * Math.min(1, age / 7);
    spokes += `<rect x="-1.1" y="-8.4" width="2.2" height="4.9" rx="1.1" opacity="${alpha.toFixed(3)}" transform="rotate(${k * 45})"/>`;
  }
  return `<svg class="spinner" viewBox="-9 -9 18 18">${spokes}</svg>`;
}

function card(y, images, extra = '') {
  // images: [[src, opacity], …], back to front.
  const pictures = images.filter(([, a]) => a > 0).map(([src, a]) => `<img src="${PHOTOS}${src}.png" style="opacity:${a}" alt="">`).join('');
  return `<div class="card" data-corner="18" style="left:16px;top:${y}px;width:${T.cardW}px;height:${T.cardH}px">${pictures}${extra}</div>`;
}

async function thread(s) {
  const z = TOP - (s.scroll || 0);              // where the content's top is on the screen
  const at = (y) => +(z + y).toFixed(4);
  let content = '';

  // The original: its caption and its picture.
  content += `<span class="t footnote secondary caption-line" style="--b:${at(T.captionBaseline)}px;left:16px;width:408px">Original · Apple iPhone 17 Pro Max · RAW</span>`;
  content += card(at(T.card1), [['original', 1]]);

  // The instruction: sent (at 0.6) and then the turn's own bubble.
  if (s.bubble > 0) {
    const w = measure(PROMPT, 'body').width;
    const bw = Math.ceil((w + 28) * 3) / 3;
    content += `<div class="layer" style="left:0;top:0;width:440px;height:956px;opacity:${s.bubble}">
      <div class="bubble" data-corner="19" style="left:${424 - bw}px;top:${at(T.bubble)}px;width:${bw}px;height:${T.bubbleH}px"></div>
      <span class="t body bubble-text" style="--b:${at(T.bubble + T.bubbleTextBaseline)}px;left:${424 - bw + 14}px">${PROMPT}</span></div>`;
  }

  // The turn at work (a note, the photo as it is now under what it is doing), and then done.
  const done = ease(s.done || 0);
  if (s.turn > 0) {
    // Its latest words (one fading into the next, as the app's contentTransition does), and the
    // photo under them, at s.cardY (the timeline knows how many lines each note takes).
    for (const [text, alpha] of s.notes || []) {
      content += `<span class="t subheadline secondary wrap" style="--b:${at(T.reply + ascent(15))}px;left:16px;width:408px;opacity:${alpha * s.turn * (1 - done)}">${esc(text)}</span>`;
    }
    const cardY = lerp(s.cardY ?? T.reply, T.doneCard, done);
    const capsule = s.activity ? `
      <div class="glass progress" style="left:10px;bottom:10px;opacity:${(1 - done) * (s.activityAlpha ?? 1)}">
        ${spinner(s.spin || 0)}<span>${esc(s.activity)}</span></div>` : '';
    content += `<div class="layer" style="left:0;top:0;width:440px;height:956px;opacity:${s.turn}">${card(at(cardY), s.images, capsule)}</div>`;
    if (done > 0) {
      content += `<span class="t body wrap" style="--b:${at(T.reply + 16.17)}px;left:16px;width:408px;opacity:${done}">${REPLY}</span>`;
      content += `<div class="layer" style="left:0;top:0;width:440px;height:956px;opacity:${done}">
        <span class="t footnote secondary" style="--b:${at(T.stepsBaseline)}px;left:16px">2 steps</span>
        <span class="t footnote secondary" style="--b:${at(T.stepsBaseline)}px;left:66.83px">· 5 credits</span>
        <i data-icon="chevron-right-small" class="secondary" data-box="135.335 ${at(T.stepsBaseline - 9.168)} 5.639 9.694"></i></div>`;
    }
  }

  // The composer: the person's prompts while the photo has had no instruction, then the field.
  const draft = s.draft || '';
  const lines = draft ? measure(draft, 'body', 286).lines : 1;
  const fieldH = lines > 1 ? 42 + 22 * (lines - 1) : 42;
  const fieldTop = 914 - fieldH;
  const rows = ease(s.prompts ?? 0);
  const composerTop = fieldTop - 10 - 44 * rows;
  let composer = `<div class="composer" style="top:${composerTop}px;height:${956 - composerTop}px"></div>`;
  if (rows > 0) {
    const top = composerTop + 10;
    let x = 16;
    let row = `<div class="prompt" style="left:${x}px;top:${top}px;width:40.5px"></div>
      <i data-icon="square-and-pencil" style="color:#fff" data-box="${x + 13} ${top + 9.765} 14.49 14.47"></i>`;
    x += 40.5 + 8;
    for (const idea of IDEAS) {
      const w = measure(idea, 'subheadline').width + 26;
      row += `<div class="prompt" style="left:${x}px;top:${top}px;width:${w}px"></div>
        <span class="t subheadline prompt-text" style="--b:${top + 22.33}px;left:${x + 13}px">${esc(idea)}</span>`;
      x += w + 8;
    }
    composer += `<div class="layer" style="left:0;top:0;width:440px;height:956px;opacity:${rows}">${row}</div>`;
  }
  composer += `<div class="composer-button" style="left:12px;top:872px"></div>
    <i data-icon="styles" class="styles-icon" data-box="23.35 883.66 19.64 18.68"></i>
    <div class="field" data-corner="21" style="left:62px;top:${fieldTop}px;width:318px;height:${fieldH}px"></div>`;
  const firstBaseline = fieldTop + 26.19;
  if (draft) {
    composer += `<span class="t body wrap" id="draft" style="--b:${firstBaseline}px;left:78px;width:286px">${esc(draft)}<span id="caret-at"></span></span>`;
  } else {
    composer += `<span class="t body placeholder" style="--b:${firstBaseline}px;left:78px">${s.working ? 'Add to what it’s doing' : 'Describe the look you want'}</span>`;
  }
  if (s.caret) composer += `<div class="caret" id="caret" style="left:78px;top:${firstBaseline - 16.9}px;height:21.5px;opacity:${s.caret}"></div>`;
  if (s.working && !draft) {
    composer += `<div class="stop-circle" style="left:390.93px;top:876.075px"></div>
      <div class="stop-square" style="left:${390.93 + 17 - 5.75}px;top:${876.075 + 17 - 5.75}px"></div>`;
  } else {
    composer += `<i data-icon="send" class="${draft ? 'send-on' : 'send-off'}" data-box="390.93 876.075 34.001 33.999"></i>`;
  }

  return `
  <div class="thread layer" style="clip-path:inset(${TOP}px 0 0 0)">${content}</div>
  ${composer}
  <img class="status-bar" src="${MOCKUP}status-bar.png" alt="">
  <div class="plate px" data-at="20 62 44 44" style="background-image:url(${MOCKUP}glass-circle-thread.png)"></div>
  <i data-icon="chevron-left" class="on-glass" data-box="35.004 74.958 10.959 18.708"></i>
  <span class="t headline" style="--b:90.36px;left:0;width:440px;text-align:center">IMG_2148</span>
  <div class="plate px" data-at="308 62 112 44" style="background-image:url(${MOCKUP}glass-save-share.png)"></div>
  <i data-icon="save" class="on-glass" data-box="324.022 73.571 19.353 22.98"></i>
  <i data-icon="share" class="on-glass" data-box="384.088 73.063 19.27 24.397"></i>`;
}

// --- Drawing a state ----------------------------------------------------------------------------

async function show(state) {
  screen.innerHTML = state.screen === 'camera' ? await camera(state) : await thread(state);
  placePictures(screen);
  drawIcons(screen);
  cutCorners(screen);
  await Promise.all([...screen.querySelectorAll('img')].map((img) => img.decode().catch(() => {})));
  await document.fonts.ready;
  placeText(screen);
  // The caret goes where the words end.
  const caret = screen.querySelector('#caret'), end = screen.querySelector('#caret-at');
  if (caret && end) {
    const z = zoom();
    const r = end.getBoundingClientRect(), box = screen.getBoundingClientRect();
    caret.style.left = `${(r.left - box.left) / z + 0.5}px`;
    caret.style.top = `${(r.top - box.top) / z + (r.height / z - 21.5) / 2}px`;
  }
  await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
}

window.show = show;
window.ready = document.fonts.ready.then(() => true);
