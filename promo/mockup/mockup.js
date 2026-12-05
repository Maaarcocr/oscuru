// Draws what CSS cannot say alone: the app's symbols (icons.js) and iOS's continuous corners.

// Layout works in 1/64 px, which cannot say a third of a point, and SVG roots are painted snapped
// to whole pixels. So pictures and symbols are placed with the `translate` and `scale` properties
// (exact), leaving `transform` free for animating them.

// <img class="px" data-at="x y w h">, <div class="plate px" data-at=…>: a picture from a 3x
// screenshot, its top left at x,y (points), w x h points, drawn pixel for pixel.
function placePictures(root = document) {
  for (const el of root.querySelectorAll('.px[data-at]')) {
    const [x, y, w, h] = el.dataset.at.split(/\s+/).map(Number);
    Object.assign(el.style, {
      left: '0', top: '0', width: `${w * 3}px`, height: `${h * 3}px`,
      translate: `${x}px ${y}px`, scale: String(1 / 3), transformOrigin: '0 0',
    });
  }
}

// <i data-icon="gear" data-box="x y w h"> becomes the symbol, its glyph bounds filling the box (points).
function drawIcons(root = document) {
  for (const el of root.querySelectorAll('i[data-icon]')) {
    const icon = ICONS[el.dataset.icon];
    if (!icon) { console.warn('no icon', el.dataset.icon); continue; }
    const [x, y, w, h] = el.dataset.box.split(/\s+/).map(Number);
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    svg.setAttribute('viewBox', icon.viewBox);
    svg.setAttribute('preserveAspectRatio', 'none');
    svg.setAttribute('class', 'icon ' + (el.className || ''));
    svg.setAttribute('style', `left:0;top:0;translate:${x}px ${y}px;width:${w}px;height:${h}px;` + (el.getAttribute('style') || ''));
    svg.setAttribute('aria-label', icon.symbol);
    // A hierarchical symbol's layers are .l1, .l2, … back to front; CSS gives each its opacity.
    (icon.layers || [icon.d]).forEach((d, i) => {
      const path = document.createElementNS('http://www.w3.org/2000/svg', 'path');
      path.setAttribute('d', d);
      if (icon.layers) path.setAttribute('class', `l${i + 1}`);
      svg.appendChild(path);
    });
    el.replaceWith(svg);
  }
}

// iOS's continuous ("squircle") rounded rectangle, as UIKit draws it: each corner's curve starts
// 1.528 radii from the corner, so it eases into the straight sides. A corner is drawn in two
// halves, from the edge it comes in on to its 45 degree point and from there out along the next
// edge, in units of the radius: (a along the incoming edge from the corner, b along the outgoing).
const CONTINUOUS = {
  in: [[1.52866471, 0], ['C', [1.08849323, 0], [0.86840689, 0], [0.66993427, 0.065496]],
    ['L', [0.63149399, 0.074911]], ['C', [0.50215896, 0.12198557], [0.38655049, 0.1964638], [0.29150724, 0.29150724]]],
  out: [['C', [0.1964638, 0.38655049], [0.12198557, 0.50215896], [0.07491176, 0.63149399]],
    ['L', [0.06549569, 0.66993427]], ['C', [0, 0.86840689], [0, 1.08849323], [0, 1.52866483]]],
};
const CIRCULAR = { in: [[1, 0], ['A', [0.29289322, 0.29289322]]], out: [['A', [0, 1]]] };

// The outline of a w x h box with corners of radius r. Where the continuous curve does not fit
// across the short sides (a radius near half the height, as message bubbles have), iOS keeps it
// along the long sides and ends them in half circles of half the height: the shape measured on the
// app's bubbles (RoundedRectangle(cornerRadius: 19, style: .continuous), 38.33 points tall).
function cornerPath(w, h, r) {
  const fits = r * 1.52866483 <= Math.min(w, h) / 2;
  if (!fits) r = Math.min(w, h) / 2;
  // Map (a, b) for each corner, clockwise from the top right.
  const maps = [
    (a, b) => [w - a * r, b * r],         // top right: in along the top, out down the right
    (a, b) => [w - b * r, h - a * r],     // bottom right: in up the right, out along the bottom
    (a, b) => [a * r, h - b * r],         // bottom left
    (a, b) => [b * r, a * r],             // top left
  ];
  const f = (v) => +v.toFixed(4);
  let d = '';
  maps.forEach((m, i) => {
    // The top and bottom edges come into the corners 0 and 2; an edge has room if it is the long one.
    const inLong = fits || (i % 2 === 0) === (w >= h);
    const halves = [...(inLong ? CONTINUOUS : CIRCULAR).in, ...(fits || !inLong ? CONTINUOUS : CIRCULAR).out];
    const [sx, sy] = m(...halves[0]);
    d += (i === 0 ? `M${f(w / 2)} 0L` : 'L') + `${f(sx)} ${f(sy)}`;
    for (const [kind, ...pts] of halves.slice(1)) {
      const xy = pts.map((q) => m(...q)).map(([x, y]) => `${f(x)} ${f(y)}`).join(' ');
      d += kind === 'A' ? `A${f(r)} ${f(r)} 0 0 1 ${xy}` : kind + xy;
    }
  });
  return d + 'Z';
}

// <div data-corner="18"> gets corners of that radius, as iOS draws them.
function cutCorners(root = document) {
  for (const el of root.querySelectorAll('[data-corner]')) {
    // Its size unrounded (offsetWidth is a whole number), in its own CSS pixels.
    const box = el.getBoundingClientRect(), z = el.currentCSSZoom || 1;
    el.style.borderRadius = '0';
    el.style.clipPath = `path('${cornerPath(box.width / z, box.height / z, +el.dataset.corner)}')`;
  }
}

// <span class="t" style="--b:90px"> has its first baseline at 90 points from the top of its
// screen. Browsers round line metrics differently, so the baseline is measured and moved there.
// (Set --b before the page loads: it is read once.)
function placeText(root = document) {
  for (const el of root.querySelectorAll('.t')) {
    const wanted = parseFloat(getComputedStyle(el).getPropertyValue('--b'));
    if (Number.isNaN(wanted)) continue;
    const box = el.closest('.screen, .layer') || el.offsetParent;
    // Device pixels to a point here: the page's zoom, times a layer's own (a sheet is drawn smaller).
    const z = box.currentCSSZoom || zoom();
    const probe = document.createElement('span');
    probe.style.cssText = 'display:inline-block;width:0;height:0;vertical-align:baseline';
    el.prepend(probe);
    const got = (probe.getBoundingClientRect().top - box.getBoundingClientRect().top) / z;
    probe.remove();
    // Text is painted with its baseline snapped to a whole pixel: put it on one, then move the
    // rest of the way with `translate`, which is not snapped.
    const whole = Math.round(wanted * z) / z;
    el.style.top = `${parseFloat(getComputedStyle(el).top) + whole - got}px`;
    el.style.translate = `0 ${+(wanted - whole).toFixed(4)}px`;
  }
}

// ?scale=3: the page drawn three times over (CSS zoom) in a 1x window, as the screenshots of a
// 3x iPhone are made: layout then works in device pixels, so edges and baselines land on the same
// pixels iOS puts them on. (A 3x device scale alone snaps them to whole points.)
function exactPixels() {
  const scale = +new URLSearchParams(location.search).get('scale') || 1;
  if (scale !== 1) document.documentElement.style.zoom = String(scale);
}
const zoom = () => parseFloat(document.documentElement.style.zoom) || 1;

// ?screen=<id> or #<id>: that screen alone, at its size, for screenshots and recording.
function chooseScreen() {
  const wanted = new URLSearchParams(location.search).get('screen') || location.hash.slice(1);
  document.body.classList.toggle('single', !!wanted);
  for (const fig of document.querySelectorAll('.gallery figure')) {
    fig.classList.toggle('shown', fig.querySelector('.screen')?.id === wanted);
  }
}

placePictures();
drawIcons();
cutCorners();
exactPixels();
chooseScreen();
document.fonts.ready.then(() => placeText());
addEventListener('hashchange', chooseScreen);
