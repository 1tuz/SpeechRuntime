import unittest
import json
import uuid
from publish import approved, submission, reduce_candidates, sha


class PublishTests(unittest.TestCase):
    def issue(self, corrections):
        batch = str(uuid.uuid4())
        body = json.dumps({"schema": 1, "batchID": batch, "corrections": corrections})
        return {"title": "[dictionary] " + batch, "body": body, "user": {"id": 123}, "number": 1}

    def test_digest_binds_review_to_content(self):
        issue = self.issue([{"source": "куб контрол", "target": "kubectl"}])
        comment = {"user": {"login": "owner"}, "author_association": "OWNER", "body": "approve-dictionary " + sha(issue["body"].encode())}
        self.assertTrue(approved(issue, [comment], {"owner"}))
        self.assertFalse(approved(issue, [comment], {"someone"}))
        issue["body"] += " "
        self.assertFalse(approved(issue, [comment], {"owner"}))

    def test_schema_and_private_extra_fields(self):
        issue = self.issue([{"source": "хельм", "target": "Helm"}])
        self.assertEqual(submission(issue)[2], [("хельм", "Helm")])
        issue = self.issue([{"source": "хельм", "target": "Helm", "transcript": "private"}])
        with self.assertRaises(ValueError):
            submission(issue)

    def test_conflict_and_idempotency(self):
        empty = {"entries": []}
        a = (1, "1:a", "digest1", [("хельм", "Helm")])
        b = (2, "2:b", "digest2", [("хельм", "Helper")])
        entries, ledger, ready = reduce_candidates(empty, {}, [a, b], [])
        self.assertEqual((entries, ledger, ready), ([], {}, []))
        entries, ledger, ready = reduce_candidates(empty, {}, [a], [])
        self.assertEqual(ready, [1])
        again, ledger, ready = reduce_candidates({"entries": entries}, ledger, [a], [])
        self.assertEqual(again, entries)
        self.assertEqual(ready, [1])
        self.assertEqual(reduce_candidates({"entries": entries}, ledger, [b], [])[2], [])

    def test_revocation(self):
        a = (1, "1:a", "digest1", [("хельм", "Helm")])
        entries, ledger, _ = reduce_candidates({"entries": []}, {}, [a], [])
        entries, ledger, _ = reduce_candidates({"entries": entries}, ledger, [], [("хельм", "Helm")])
        self.assertEqual(entries, [])
        self.assertEqual(reduce_candidates({"entries": []}, {}, [a], [("хельм", "Helm")])[0], [])

    def test_canonical_alias_collision(self):
        a = (1, "1:a", "digest1", [("alpha", "Beta")])
        b = (2, "2:b", "digest2", [("beta", "Gamma")])
        entries, _, ready = reduce_candidates({"entries": []}, {}, [a, b], [])
        self.assertEqual(ready, [])
        self.assertEqual(entries, [])


if __name__ == "__main__":
    unittest.main()
