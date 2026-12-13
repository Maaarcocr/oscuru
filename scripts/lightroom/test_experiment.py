import unittest

import numpy as np

from experiment import GROUPS, blocks, check_settings, effects, phase_counts, replay_error, sample_grid, treatments


class ExperimentTests(unittest.TestCase):
    def setUp(self):
        self.target = {key: i + 1 for i, key in enumerate(sum(GROUPS, ()))}
        self.rows = list(treatments(self.target))

    def test_complete_design(self):
        self.assertEqual(len(self.rows), 30)
        self.assertEqual(len({tuple(r.values()) for r in self.rows}), 30)
        self.assertFalse(any(self.rows[0].values()))
        self.assertEqual(self.rows[-1], self.target)
        for group, indices in blocks():
            for bit, control in enumerate(group):
                for i in range(len(indices)):
                    other = i ^ (1 << bit)
                    a, b = self.rows[indices[i]], self.rows[indices[other]]
                    self.assertEqual([k for k in a if a[k] != b[k]], [control])

    def test_native_sampling_covers_all_phases_after_rotation(self):
        y, x = sample_grid(4032, 3024)
        self.assertEqual(phase_counts(y, x), (47628,) * 4)
        self.assertEqual(phase_counts(3023 - x, y), (47628,) * 4)
        offsets = 8 * (y[:8, :8] % 8) + x[:8, :8] % 8
        np.testing.assert_array_equal(np.sort(offsets.ravel()), np.arange(64))
        with self.assertRaisesRegex(ValueError, "Unbalanced"):
            phase_counts(y.ravel()[::4], x.ravel()[::4])
        with self.assertRaises(ValueError):
            sample_grid(17, 16)

    def test_replay_exposes_cancellation(self):
        a = np.array([[1, 0]], dtype=np.uint8)
        b = np.array([[3, 0]], dtype=np.uint8)
        c = np.array([[0, 0]], dtype=np.uint8)
        self.assertEqual(replay_error(a, b, c), dict(total=1, moved=4, remaining=9, cross=-12))
        self.assertEqual(replay_error(b, a, c)["cross"], 4)
        with self.assertRaises(ValueError):
            replay_error(a, b, c[:, :1])
        with self.assertRaises(ValueError):
            replay_error(a, b, [[np.nan, 0]])

    def test_effective_settings_must_match(self):
        rows = [r | {"Profile": "Color"} for r in self.rows]
        check_settings(rows, self.target)
        for field in ("Exposure2012", "Profile"):
            changed = rows.copy()
            changed[9] = changed[9] | {field: "unexpected"}
            with self.assertRaisesRegex(ValueError, field):
                check_settings(changed, self.target)
        with self.assertRaises(ValueError):
            check_settings(rows[:-1], self.target)
        with self.assertRaises(ValueError):
            list(treatments(self.target | {"Sharpness": 0}))

    def test_shared_bias_is_separate_from_wrong_interaction(self):
        reference = np.array([0, 1, 0, 1], dtype=float)[:, None]
        observed = reference + 3 + np.array([2, -2, -2, 2])[:, None]
        toggles, terms = effects(("A", "B"), observed, reference)
        self.assertEqual([t["error_rms"] for t in terms], [3, 0, 0, 2])
        self.assertEqual([t["gain"] for t in toggles], [-3, 5, None, None])
        self.assertEqual([t["error_rms"] for t in toggles], [4] * 4)

    def test_error_energy_is_accounted_for(self):
        rng = np.random.default_rng(42)
        for group, indices in blocks():
            a, b = rng.normal(size=(2, len(indices), 4, 5, 3))
            changes, terms = effects(group, a, b)
            self.assertEqual(len(changes), len(group) * len(indices) // 2)
            self.assertAlmostEqual(sum(t["error_rms"]**2 for t in terms),
                                   np.mean(np.sum((a - b)**2, axis=-1)))
            with self.assertRaises(ValueError):
                effects(group, a[:-1], b[:-1])
            a[0, 0, 0, 0] = np.nan
            with self.assertRaises(ValueError):
                effects(group, a, b)

    def test_integer_samples_retain_direction(self):
        x = np.array([[255], [0]], dtype=np.uint8)
        toggles, _ = effects(("Exposure",), x, x[::-1])
        self.assertEqual(toggles[0]["gain"], -1)
        self.assertEqual(toggles[0]["error_rms"], 510)


if __name__ == "__main__":
    unittest.main()
