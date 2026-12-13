"""Controlled RAW comparisons. Build a treatment matrix independently of the export driver.

Each group starts where the previous group ended. Within a group every combination
is present, so the change in one control can be measured in every tested context.
The other settings (including the profile, process version and white balance) must
stay fixed for a given input. Compare the effective export settings, not just requests.
"""

from itertools import combinations


GROUPS = (
    ("ColorNoiseReduction", "LuminanceSmoothing", "Sharpness"),
    ("Exposure2012", "Highlights2012", "Shadows2012"),
    ("Whites2012", "Blacks2012", "Texture", "Vibrance"),
)


def sample_grid(height, width):
    """Return one native (row, column) per 8 × 8 cell, in output orientation.

    The within-cell transform has odd determinant, so an 8 × 8 array of
    cells visits every offset once. Neither axis is a fixed Bayer phase.
    """
    import numpy as np

    if height <= 0 or width <= 0 or height % 8 or width % 8:
        raise ValueError("Expected complete 8 × 8 cells")
    y, x = np.indices((height // 8, width // 8))
    return 8 * y + (y + 2 * x) % 8, 8 * x + (3 * y + x) % 8


def phase_counts(rows, columns):
    """Reject a sample that skips or overweights a Bayer phase."""
    import numpy as np

    y, x = np.asarray(rows), np.asarray(columns)
    if (y.shape != x.shape or not y.size or y.dtype.kind not in "iu" or x.dtype.kind not in "iu"
            or np.any(y < 0) or np.any(x < 0)):
        raise ValueError("Expected paired native pixel indices")
    phase = (y % 2).astype(int) * 2 + (x % 2).astype(int)
    counts = np.bincount(phase.ravel(), minlength=4)
    if counts.min() == 0 or counts.max() - counts.min() > 1:
        raise ValueError(f"Unbalanced Bayer phases {counts.tolist()}")
    return tuple(map(int, counts))


def replay_error(observed, replay, reference):
    """Split the error at a controlled substitution, in a common vector space.

    Replay is the same downstream code run on a reference-derived input.
    The cross term is negative when the two residuals partly cancel.
    """
    import numpy as np

    a, b, c = (np.asarray(z, dtype=np.float64) for z in (observed, replay, reference))
    if a.shape != b.shape or a.shape != c.shape or a.ndim < 2 or not a.size:
        raise ValueError("Expected three aligned arrays with channels last")
    if not all(np.isfinite(z).all() for z in (a, b, c)):
        raise ValueError("Non-finite measurements")

    def dot(u, v):
        return float(np.mean(np.sum(u * v, axis=-1)))

    moved, remaining = a - b, b - c
    return dict(total=dot(a - c, a - c), moved=dot(moved, moved),
                remaining=dot(remaining, remaining), cross=2 * dot(moved, remaining))


def treatments(target, groups=GROUPS):
    """Yield every state once. Adjacent groups share one boundary."""
    keys = [key for group in groups for key in group]
    if not keys or any(not g for g in groups) or len(set(keys)) != len(keys) or any(target[key] == 0 for key in keys):
        raise ValueError("Contrasts require distinct settings and nonzero endpoints")
    state = {key: 0 for key in keys}
    yield state.copy()
    for group in groups:
        for mask in range(1, 1 << len(group)):
            for bit, key in enumerate(group):
                state[key] = target[key] if mask & (1 << bit) else 0
            yield state.copy()


def blocks(groups=GROUPS):
    """Return each group's controls and its indices in the unique treatment list."""
    start = 0
    for group in groups:
        end = start + (1 << len(group))
        yield group, range(start, end)
        start = end - 1


def check_settings(records, target, groups=GROUPS):
    """Reject missing cases, a reset slider or an unplanned change such as a new profile."""
    expected = list(treatments(target, groups))
    if len(records) != len(expected):
        raise ValueError(f"Expected {len(expected)} states, got {len(records)}")
    fixed = {k: v for k, v in records[0].items() if k not in expected[0]}
    for index, (settings, row) in enumerate(zip(records, expected)):
        want = fixed | row
        if want != settings:
            keys = sorted(k for k in want.keys() | settings.keys()
                          if k not in want or k not in settings or want[k] != settings[k])
            raise ValueError(f"Unexpected settings at state {index} for {keys}")


def effects(group, observed, reference):
    """Measure all toggles and partition the squared residual by interaction.

    Arguments have shape (2**len(group), ..., channels) in the same vector space.
    Use paired Lab samples for perceptual response. A difference of two scalar
    colour distances would discard the direction and can hide opposite casts.
    """
    import numpy as np

    n = 1 << len(group)
    # Always subtract in floating point, even when comparing integer export codes.
    a = np.asarray(observed, dtype=np.float64)
    b = np.asarray(reference, dtype=np.float64)
    if a.shape != b.shape or a.ndim < 2 or a.shape[0] != n or not a.size:
        raise ValueError("Expected paired, complete treatment arrays")
    if not np.isfinite(a).all() or not np.isfinite(b).all():
        raise ValueError("Non-finite measurements")

    def dot(u, v):
        return float(np.sum(u * v, dtype=np.float64) / (u.size / u.shape[-1]))

    def response(ours, theirs):
        power = dot(theirs, theirs)
        error = ours - theirs
        return dict(reference_rms=power**0.5, observed_rms=dot(ours, ours)**0.5,
                    error_rms=dot(error, error)**0.5,
                    gain=dot(ours, theirs) / power if power > 0 else None)

    toggles = []
    for bit, name in enumerate(group):
        for off in range(n):
            on = off | (1 << bit)
            if off == on:
                continue
            delta = response(a[on] - a[off], b[on] - b[off])
            toggles.append(dict(control=name, off=off, on=on, **delta))

    # Each row of the transform is a product of the selected controls' ±1
    # codes. Columns are orthogonal because all combinations occur equally.
    # The constant coefficient is the mean bias, including any inherited error.
    # The others measure variation across settings, independent of toggle order.
    terms = []
    for order in range(len(group) + 1):
        for bits in combinations(range(len(group)), order):
            mask = sum(1 << bit for bit in bits)
            signs = [(-1 if (mask & ~i).bit_count() % 2 else 1) for i in range(n)]
            weights = np.array(signs, dtype=np.float64) / n
            delta = response(np.tensordot(weights, a, axes=(0, 0)),
                             np.tensordot(weights, b, axes=(0, 0)))
            names = [group[bit] for bit in bits]
            terms.append(dict(order=order, term=" × ".join(names) or "Mean", **delta))
    return toggles, terms
