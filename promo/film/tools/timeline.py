"""The film's timing, in frames (23.976 frames a second, 720 frames: 30 seconds), and what the
phone's screen shows on each frame. The compositor (film.py), the sound (sound.py) and the
screen's recording (ui.cjs, through ui_states()) all read it from here.

    python3 tools/timeline.py      # writes build/ui-states.json for tools/ui.cjs

The shots:

    1  Lens         0-30    Out of the dark, the lemon's rind round wide-open black glass: a lens.
    2  Iris        30-84    Its blades, the lemon's segments, close in, turning, to the logo's opening.
    3  Logo        84-124   The blue comes up behind it, the leaf unfurls: the icon.
    4  Through    124-176   The aperture opens all the way, onto the mountains; we go through.
    5  Camera     176-266   ...and they are the viewfinder of the camera, held sideways. A shot.
    6  Turn       266-314   The phone turns upright; the photo opens in its conversation.
    7  Ask        314-404   "Make it cinematic and bring back the sky."
    8  Work       404-500   The assistant looks, takes two steps, answers.
    9  Reveal     500-636   Into the photo as it is now; a line shows it as it was, then as it is.
   10  End card   636-720   The iris closes into the lemon. Oscuru. Shoot RAW. Say the rest.
"""
import functools
import hashlib
import json
import math
import os

FPS = 24000 / 1001
FRAMES = 720

HERE = os.path.dirname(os.path.abspath(__file__))
BUILD = os.path.join(HERE, '..', 'build')


def seconds(frames):
    return frames / FPS


# --- Cues -------------------------------------------------------------------------------------

# Shots 1-3: the logo.
LENS_IN = (6, 40)          # out of the dark: the lemon's rind round wide-open black glass, a lens
IRIS = (30, 84)            # its blades close in, turning, and stop at the lemon's opening
SHEEN = (10, 52)           # a light runs round the rind
TING = 82                  # the lemon complete
SEA = (58, 104)            # the blue comes up behind it
LEAF = (74, 100)           # the leaf unfurls
OPEN = (124, 150)          # the aperture opens all the way
THROUGH = (134, 176)       # and we go through it
PULLBACK = (176, 220)      # back out: the mountains are on a phone's screen
SUPER_SHOOT = (198, 262)   # "Shoot RAW."
PRESS = 234                # the shutter pressed (released 4 frames later)
BLINK = 235                # the viewfinder blinks (CameraView: black, 70 ms, then 0.25 s out)
LAST_SHOT = 246            # the shot appears beside the shutter
TURN = (266, 302)          # the phone turns upright
ZOOM = (274, 294)          # the shot opens into its conversation
FOCUS = 328                # the field is tapped: the caret
TYPING = (340, 384)        # the words, typed
SEND = 388
SUPER_SAY = (340, 402)     # "Say the rest."
TURN_STARTS = 397          # the instruction becomes a turn: the assistant looks at the photo
STEP1 = 428
STEP2 = 458
DONE = 488
REVEAL = (502, 536)        # into the photo, as it is now
TO_BEFORE = (538, 552)     # a line crosses it: the photo as it was
TO_AFTER = (571, 607)      # and again, slowly: as it is now
END = (636, 720)           # the end card
CLOSE = (636, 660)         # the iris closes into the lemon
WORDMARK = 668
TAGLINE = 677

LEGAL = 'Screen images simulated. Sequences shortened.'
LEGAL_LINES = ('Screen images simulated.', 'Sequences shortened.')
LEGAL_SPAN = (176, 504)

PROMPT = 'Make it cinematic and bring back the sky'
NOTE1 = 'Starting with a cinematic grade: cool shadows, warm light.'
NOTE2 = 'Now the sky: deeper and bluer above the peaks, with a mask that leaves the rock and the snow alone.'


# --- Motion -----------------------------------------------------------------------------------

def clamp(x, lo=0.0, hi=1.0):
    return max(lo, min(hi, x))


def progress(f, span):
    a, b = span
    return clamp((f - a) / (b - a))


def smooth(x):
    x = clamp(x)
    return x * x * (3 - 2 * x)


def smoother(x):
    x = clamp(x)
    return x * x * x * (x * (6 * x - 15) + 10)


def ease_out(x, p=3):
    return 1 - (1 - clamp(x)) ** p


def ease_in(x, p=3):
    return clamp(x) ** p


def ease_in_out(x, p=3):
    x = clamp(x)
    return 4 * x ** 3 if x < 0.5 and p == 3 else (1 - (-2 * x + 2) ** p / 2 if x >= 0.5 else (2 * x) ** p / 2)


def spring(t, response=0.5, damping=0.85):
    """SwiftUI's spring (response in seconds, damping fraction), from 0 to 1, t in seconds."""
    if t <= 0:
        return 0.0
    w = 2 * math.pi / response
    if damping >= 1:
        return 1 - math.exp(-w * t) * (1 + w * t)
    wd = w * math.sqrt(1 - damping ** 2)
    return 1 - math.exp(-damping * w * t) * (math.cos(wd * t) + damping * w / wd * math.sin(wd * t))


def snappy(t, duration=0.5):
    """.snappy: a spring with a small bounce."""
    return spring(t, response=duration, damping=0.85)


def after(f, cue):
    """Seconds since a cue."""
    return seconds(f - cue)


# --- Typing -----------------------------------------------------------------------------------

def typing_times():
    """When each character of the prompt lands: an even hand, a beat between words, a breath
    before 'and'."""
    weights = []
    for i, ch in enumerate(PROMPT):
        w = 1.0
        if ch == ' ':
            w = 1.6
        if PROMPT[i:i + 4] == ' and':
            w = 3.0
        w *= 1 + 0.18 * math.sin(i * 2.3)
        weights.append(w)
    a, b = TYPING
    total = sum(weights)
    times, t = [], a
    for w in weights:
        t += (b - a) * w / total
        times.append(t)
    return times


TYPED = typing_times()


def typed(f):
    return PROMPT[:sum(1 for t in TYPED if t <= f)]


# --- The screen -------------------------------------------------------------------------------

def camera_state(f):
    s = {'screen': 'camera'}
    if f >= PRESS:
        down = snappy(after(f, PRESS), 0.15)
        up = snappy(after(f, PRESS + 4), 0.15) if f >= PRESS + 4 else 0
        s['press'] = round(clamp(down - up, 0, 1.2), 3)
    if f >= BLINK:
        t = after(f, BLINK) - 0.07
        s['blink'] = round(1.0 if t <= 0 else 1 - ease_out(t / 0.25, 2), 3)
    if f >= LAST_SHOT:
        s['last'] = round(clamp(spring(after(f, LAST_SHOT), 0.35, 0.8), 0, 1.1), 3)
    return {k: v for k, v in s.items() if v not in (0, 0.0)}


def caret(f):
    """The caret: solid while typing, blinking (a second's beat, eased) when idle."""
    if f < FOCUS or f >= SEND:
        return 0
    if TYPING[0] - 6 <= f <= TYPING[1] + 2:
        return 1
    t = (seconds(f - FOCUS)) % 1.0
    if t < 0.5:
        return 1
    if t < 0.6:
        return round(1 - smooth((t - 0.5) / 0.1), 3)
    if t < 0.9:
        return 0
    return round(smooth((t - 0.9) / 0.1), 3)


def thread_state(f):
    f = min(f, REVEAL[0] - 2)          # from there on the screen holds still
    s = {'screen': 'thread', 'prompts': 1}
    if f < SEND:
        s['draft'] = typed(f)
        s['caret'] = caret(f)
    else:
        s['prompts'] = round(1 - clamp(snappy(after(f, SEND), 0.45)), 3)
        s['bubble'] = round(0.6 * smooth(after(f, SEND) / 0.2), 3)
    if f >= TURN_STARTS:
        t = after(f, TURN_STARTS)
        s['bubble'] = round(0.6 + 0.4 * smooth(t / 0.25), 3)
        s['turn'] = round(smooth(t / 0.3), 3)
        s['working'] = f < DONE
        # The spinner: eight spokes, a turn in about 0.85 s.
        s['spin'] = int(min(t, after(DONE, TURN_STARTS)) * 8 / 0.85) % 8
        # What it is doing, its words, and the photo as it is now.
        s['activity'] = 'Looking at the photo…' if f < STEP1 else ('Step 1' if f < STEP2 else 'Step 2')
        notes, images = [], [['original', 1]]
        card_y = 385.0
        one, two = 385 + 17.9 + 12, 385 + 17.9 + 20 + 12     # under a note of one line, of two
        if f >= STEP1:
            a = smooth(after(f, STEP1) / 0.3)
            notes.append([NOTE1, round(a * (1 - smooth(after(f, STEP2) / 0.3)) if f >= STEP2 else a, 3)])
            card_y = 385 + (one - 385) * snappy(after(f, STEP1), 0.4)
            images.append(['step1', round(ease_in_out(after(f, STEP1 + 5) / 0.35), 3) if f >= STEP1 + 5 else 0])
        if f >= STEP2:
            notes.append([NOTE2, round(smooth(after(f, STEP2) / 0.3), 3)])
            card_y = one + (two - one) * snappy(after(f, STEP2), 0.4)
            images = [['step1', 1], ['cinematic', round(ease_in_out(after(f, STEP2 + 5) / 0.35), 3) if f >= STEP2 + 5 else 0]]
        s['notes'] = [n for n in notes if n[1] > 0]
        s['images'] = [i for i in images if i[1] > 0] or [['original', 1]]
        s['cardY'] = round(card_y, 3)
        if f >= DONE:
            d = clamp(snappy(after(f, DONE), 0.5), 0, 1.05)
            s['done'] = round(clamp(d), 3)
            s['scroll'] = round(83 * d, 3)
            s['images'] = [['cinematic', 1]]
    return {k: v for k, v in s.items() if v not in (None, [], '')}


def ui_state(f):
    """The phone's screen on frame f (an int), or None when the phone is not in the film."""
    if THROUGH[0] - 12 <= f < ZOOM[1]:
        cam = camera_state(f)
        if f < ZOOM[0]:
            return cam
    if ZOOM[0] <= f < REVEAL[1] + 4:
        return thread_state(f)
    return None


@functools.lru_cache(maxsize=1)
def photos_digest():
    """The photos the screens show, as a digest: a new render of the photo makes new screens."""
    h = hashlib.sha1()
    for name in ('original', 'step1', 'cinematic', 'viewfinder'):
        path = os.path.join(BUILD, 'photos', name + '.png')
        if os.path.exists(path):
            with open(path, 'rb') as fh:
                h.update(fh.read())
    return h.hexdigest()


def state_name(state):
    key = json.dumps(state, sort_keys=True) + photos_digest()
    return state['screen'] + '-' + hashlib.sha1(key.encode()).hexdigest()[:10]


def ui_frames():
    """For each frame, the names of the screens it needs (two while the shot opens into its conversation)."""
    out = {}
    for f in range(FRAMES):
        names = []
        if THROUGH[0] - 12 <= f < ZOOM[1]:
            names.append(state_name(camera_state(f)))
        if ZOOM[0] <= f < REVEAL[1] + 4:
            names.append(state_name(thread_state(f)))
        out[f] = names
    return out


def ui_states():
    states = {}
    for f in range(FRAMES):
        if THROUGH[0] - 12 <= f < ZOOM[1]:
            s = camera_state(f)
            states[state_name(s)] = s
        if ZOOM[0] <= f < REVEAL[1] + 4:
            s = thread_state(f)
            states[state_name(s)] = s
    out = [{'name': k, 'state': v} for k, v in states.items()]
    # The last screen again at 8 pixels a point: the film goes right up to its photo.
    final = thread_state(REVEAL[0])
    out.append({'name': state_name(final) + '@8', 'state': final, 'scale': 8})
    return out


if __name__ == '__main__':
    os.makedirs(BUILD, exist_ok=True)
    states = ui_states()
    with open(os.path.join(BUILD, 'ui-states.json'), 'w') as fh:
        json.dump(states, fh, ensure_ascii=False, indent=0)
    print('%d screens for %d frames (%.2f s)' % (len(states), FRAMES, seconds(FRAMES)))
