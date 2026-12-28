import unittest
from experiments.runners.der import optimal_assignment, score, timeline


class DERTests(unittest.TestCase):
    def test_half_open_segments_do_not_overlap_at_boundary(self):
        self.assertEqual(timeline([(0, 1, 'a'), (1, 2, 'b')], 1), [{'a'}, {'b'}])

    def test_overlap_counts_speaker_seconds(self):
        one = [(0, 1, 'a')]
        two = [(0, 1, 'a'), (0, 1, 'b')]
        self.assertEqual(score(one, two, 0.1, 0, False)['der'], 1.0)
        self.assertEqual(score(two, one, 0.1, 0, False)['der'], 0.5)
        self.assertEqual(score(two, one, 0.1, 0, False)['ref_speech_s'], 2.0)
        self.assertIsNone(score(two, one, 0.1, 0, True)['der'])

    def test_assignment_is_global(self):
        self.assertEqual(optimal_assignment([[9, 8], [8, 0]]), [1, 0])
        ref = [(0, 17, 'a'), (17, 25, 'b')]
        hyp = [(0, 9, 'x'), (9, 17, 'y'), (17, 25, 'x')]
        result = score(ref, hyp, 1, 0, False)
        self.assertAlmostEqual(result['der'], 9 / 25)

    def test_assignment_matches_brute_force(self):
        import itertools
        import random
        rng = random.Random(12)
        for size in range(1, 5):
            for _ in range(20):
                weights = [[rng.randrange(10) for _ in range(size)] for _ in range(size)]
                result = optimal_assignment(weights)
                actual = sum(weights[i][j] for i, j in enumerate(result))
                expected = max(sum(weights[i][j] for i, j in enumerate(perm))
                               for perm in itertools.permutations(range(size)))
                self.assertEqual(actual, expected)

    def test_collar_is_excluded_before_matching_and_jer(self):
        ref = [(0, 4, 'a'), (4, 8, 'b')]
        hyp = [(0, 1, 'y'), (1, 3, 'x'), (3, 5, 'y'), (5, 7, 'y'), (7, 8, 'x')]
        result = score(ref, hyp, 1, 1, False)
        self.assertEqual(result['der'], 0)
        self.assertEqual(result['jer'], 0)

    def test_missing_ref_is_undefined_not_zero(self):
        result = score([], [(0, 1, 'x')], .1, 0, False)
        self.assertIsNone(result['der'])
        self.assertEqual(result['false_alarm_s'], 1)
        self.assertIsNone(result['jer'])


if __name__ == '__main__':
    unittest.main()
