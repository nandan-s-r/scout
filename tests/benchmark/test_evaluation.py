"""Evaluation fixtures carry synthetic references; production labels are supplied independently."""

import csv
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import benchmark


class Evaluation(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.folder = Path(self.temp.name) / "review"
        universe = [
            {
                "entity_key": s,
                "name": s,
                "source_url": "https://example.org/list",
                "source_date": "2026-03-20",
            }
            for s in ("a", "b", "c")
        ]
        companies = [
            {
                "company_id": name,
                "name": name,
                "domain": None,
                "status": status,
                "dimensions": {"india_base": {"state": "pass", "evidence_claim_keys": ["x"]}},
            }
            for name, status in [
                ("one", "Reviewed qualified"),
                ("two", "Reviewed qualified"),
                ("three", "Possible fit"),
            ]
        ]
        claims = [
            {"claim_id": name, "field": field, "subject_type": "company", "subject_id": "one", "companies": ["one"]}
            for name, field in [("x", "funding.round"), ("y", "team.reported_founder")]
        ]
        sample = {
            "version": 1,
            "as_of": "2026-04-01",
            "companies": companies,
            "claims": claims,
            "universe": universe,
        }
        args = SimpleNamespace(job="00000000-0000-4000-8000-000000000000", out=self.folder, manifest=None)
        with (
            patch.object(benchmark, "session_for"),
            patch.object(benchmark, "source_manifest"),
            patch.object(benchmark, "snapshot", return_value=sample),
        ):
            self.initial = benchmark.export_sample(args)

    def fill(self, filename, edits):
        path = self.folder / filename
        rows = benchmark.csv_rows(path)
        for row, edit in zip(rows, edits):
            row.update(
                reviewer="independent-reviewer",
                source_url="https://example.org/dated-record",
                source_date="2026-03-31",
                reviewed_on="2026-04-02",
                rationale="Synthetic regression fixture.",
            )
            row.update(edit)
        with path.open("w", newline="") as f:
            w = csv.DictWriter(f, list(rows[0]))
            w.writeheader()
            w.writerows(rows)

    def test_partial_duplicate_and_unexpected_company_exports_cannot_be_frozen(self):
        for returned in (["one"], ["one", "one"], ["one", "other"]):
            with self.subTest(returned=returned):
                session = Mock()
                session.rows.side_effect = [
                    [{"kind": "discovery", "state": "partial"}],
                    [{"company_id": "two", "state": "completed"}],
                    [{"subject_id": "one"}],
                ]
                session.export.return_value = [{"company_id": cid} for cid in returned]
                with self.assertRaisesRegex(ValueError, "discovery cohort"):
                    benchmark.snapshot(session, "job", [])
                session.export.assert_called_once_with("companies", company_ids=["one", "two"])

    def test_pending_does_not_turn_into_accuracy(self):
        self.assertEqual(self.initial["system_abstention"], benchmark.rate(1, 3))
        self.assertEqual(self.initial["dimensions_with_evidence"], benchmark.rate(3, 18))
        self.assertIsNone(self.initial["precision_on_adjudicated_qualified"]["fraction"])
        self.assertIsNone(self.initial["qualification_rate_among_labeled_eligible_profiles"]["fraction"])
        self.assertIsNone(self.initial["source_universe"]["bounded_recall"])
        self.assertIsNone(self.initial["unsupported_financial_statements"]["fraction"])
        packet = json.loads((self.folder / "review_packet.json").read_text())
        self.assertEqual(packet["claims"][0]["subject_type"], "company")
        self.assertEqual(packet["claims"][0]["subject_id"], "one")
        self.assertNotIn("Reviewed qualified", (self.folder / "review_packet.json").read_text())

    def test_independent_labels_and_denominators(self):
        self.fill(
            "labels.csv",
            [
                {"eligibility": "eligible", "false_merge": "yes", "legal_entity": "A/B"},
                {"eligibility": "ineligible", "false_merge": "no", "legal_entity": "C"},
                {"eligibility": "ambiguous", "false_merge": "unclear", "legal_entity": "unresolved"},
            ],
        )
        self.fill("claim_labels.csv", [{"support": "unsupported"}, {"support": "supported"}])
        self.fill(
            "source_labels.csv",
            [
                {"match": "found", "company_id": "one"},
                {"match": "found", "company_id": "one"},
                {"match": "missing"},
            ],
        )
        scored = benchmark.score(self.folder)
        for metric, expected in [
            ("precision_on_adjudicated_qualified", (1, 2)),
            ("false_merges_among_adjudicated_profiles", (1, 2)),
            ("supported_among_adjudicated_claims", (1, 2)),
            ("unsupported_financial_statements", (1, 1)),
            ("supported_founder_statements", (1, 1)),
            ("eligibility_labels_complete", (3, 3)),
        ]:
            self.assertEqual(scored[metric], benchmark.rate(*expected))
        self.assertEqual(scored["source_universe"]["bounded_recall"], benchmark.rate(2, 3))
        self.assertEqual(scored["distinct_source_entities_mapped_to_one_company"], 1)

    def test_eligible_abstentions_remain_in_the_sample_denominator(self):
        self.fill("labels.csv", [
            {"eligibility": "eligible", "legal_entity": "A"},
            {"eligibility": "ineligible", "legal_entity": "B"},
            {"eligibility": "eligible", "legal_entity": "C"},
        ])
        result = benchmark.score(self.folder)
        self.assertEqual(result["independently_eligible_profile_outcomes"], {"positive": 1, "negative": 0, "abstain": 1})
        self.assertEqual(result["qualification_rate_among_labeled_eligible_profiles"], benchmark.rate(1, 2))

    def test_unmatched_or_undated_judgements_are_rejected(self):
        self.fill("source_labels.csv", [{"match": "found", "company_id": "outside-sample"}])
        with self.assertRaisesRegex(ValueError, "exported company"):
            benchmark.score(self.folder)
        self.fill("source_labels.csv", [{"match": "found", "company_id": "one", "source_date": "2027-01-01"}])
        with self.assertRaisesRegex(ValueError, "chronology"):
            benchmark.score(self.folder)

    def test_incomplete_or_modified_files_are_rejected(self):
        p = self.folder / "labels.csv"
        p.write_text(p.read_text().splitlines()[0] + "\n")
        with self.assertRaisesRegex(ValueError, "Missing"):
            benchmark.score(self.folder)
        p = self.folder / "sample.json"
        p.write_text(p.read_text() + " ")
        with self.assertRaisesRegex(ValueError, "checksum"):
            benchmark.score(self.folder)


class CompleteProfileTest(unittest.TestCase):
    def page(self, claims, total, offset=None, revision="r"):
        return dict(
            company={"id": "co"},
            claims=[{"claim_id": x} for x in claims],
            total_claims=total,
            additional_claims_available=offset is not None,
            **(
                {"next_cursor": {"offset": offset, "revision": revision}}
                if offset is not None
                else {}
            ),
        )

    def test_retry_discards_old_pages_and_deduplicates_the_final_result(self):
        session = Mock()
        session.export.side_effect = [
            self.page(["old"], 2, 1),
            benchmark.ProfileChanged("updated"),
            self.page(["a"], 2, 1, "new"),
            self.page(["b"], 2),
        ]
        result = benchmark.complete_profile(session, "co")
        self.assertEqual([c["claim_id"] for c in result["claims"]], ["a", "b"])
        self.assertNotIn("next_cursor", result)
        self.assertFalse(result["additional_claims_available"])
        self.assertEqual(session.export.call_count, 4)

    def test_partial_pages_duplicate_ids_and_revision_churn_never_freeze(self):
        for pages in (
            [self.page(["a"], 2)],
            [self.page(["a"], 2, 1), self.page(["a"], 2)],
            [self.page(["a"], 4, 1), self.page(["b"], 4, 2, "changed")],
            [
                dict(
                    company={"id": "co"},
                    claims=[{"claim_id": "a"}],
                    additional_claims_available=True,
                )
            ],
        ):
            s = Mock()
            s.export.side_effect = pages
            with self.assertRaises(ValueError):
                benchmark.complete_profile(s, "co")
        s = Mock()
        s.export.side_effect = [
            self.page(["a"], 2, 1),
            benchmark.ProfileChanged("changed"),
        ] * 3
        with self.assertRaises(benchmark.ProfileChanged):
            benchmark.complete_profile(s, "co")
        self.assertEqual(s.export.call_count, 6)


if __name__ == "__main__":
    unittest.main()
