"""Run: python -m unittest discover -s backend/tests -v

Uses real FastAPI/NumPy. No model downloads or live Spotify calls.
"""
from __future__ import annotations

import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "backend"))

import intent_router_model as intent

# Loading a script by file path does not add its directory to sys.path.
# Match `python training/post_train.py` so its sibling imports work in CI too.
sys.path.insert(0, str(ROOT / "training"))
spec = importlib.util.spec_from_file_location("post_train_review_tests", ROOT / "training/post_train.py")
training = importlib.util.module_from_spec(spec)
spec.loader.exec_module(training)


class Tokenizer:
    def encode(self, text):
        self.seen = text
        return [3] * len(text.split())


class IntentEncodingTests(unittest.TestCase):
    def engine(self):
        engine = object.__new__(intent._OnnxIntentEngine)
        engine.sp = Tokenizer()
        engine.brace_to_id = {}
        return engine

    def test_long_character_input_is_not_cut_before_tokenization(self):
        engine = self.engine()
        text = "parse: " + "please " * 15 + "open spotify"
        ids = engine.encode(text)
        self.assertGreater(len(text), 96)
        self.assertEqual(engine.sp.seen, text)
        self.assertEqual(ids[-1], intent.EOS_ID)

    def test_eos_slot_is_reserved_and_overflow_is_explicit(self):
        engine = self.engine()
        self.assertEqual(len(engine.encode("word " * (intent.MAX_SOURCE_LEN - 1))), intent.MAX_SOURCE_LEN)
        with self.assertRaises(intent.InputTooLong): engine.encode("word " * intent.MAX_SOURCE_LEN)

    def test_overflow_endpoint_returns_miss_instead_of_partial_plan(self):
        engine = Mock()
        engine.generate.side_effect = intent.InputTooLong()
        with patch.object(intent, "_load"), patch.object(intent, "_engine", engine):
            result = intent.parse_intent(intent.ParseIntentRequest(text="long input"))
        self.assertFalse(result["parse_ok"])
        self.assertIsNone(result["actions"])
        self.assertEqual(result["reason"], "input_too_long")


class TrainingLabelTests(unittest.TestCase):
    action = {"name": "app.open", "args": {"name": "Spotify"}}

    def harvest(self, rows):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "events.jsonl"
            path.write_text("\n".join(json.dumps(row) for row in rows))
            return training.harvest(str(path), training.load_schema())[0]

    def events(self):
        return [
            {"event": "model_hit", "request_id": "one", "text": "open spotify", "actions": [self.action]},
            {"event": "plan", "request_id": "one", "text": "open spotify", "actions": ["Open 'Spotify'"]},
            {"event": "execute_step", "request_id": "one", "success": True},
            {"event": "execute_command", "request_id": "one", "success": True, "outcome": "success"},
        ]

    def test_explicitly_successful_complete_run_is_harvested(self):
        pairs = self.harvest(self.events())
        self.assertEqual(len(pairs), 1)
        self.assertEqual(pairs[0]["source"], "model_hit")

    def test_submitted_or_unverifiable_effect_is_not_automatic_training_gold(self):
        for status in ["submitted", "unavailable", "failed"]:
            events = self.events()
            events[2]["verification"] = status
            self.assertEqual(self.harvest(events), [], status)
        events = self.events()
        events[2]["verification"] = "verified"
        self.assertEqual(len(self.harvest(events)), 1)

    def test_workspace_descriptions_require_authored_corrections(self):
        row = json.loads((ROOT / "dataset/train-072-workspace.jsonl").read_text().splitlines()[0])
        self.assertEqual(training.description_to_intent("Workspace: newWindow in brave"), row["intents"][0])
        self.assertEqual(training.description_to_intent("Workspace: openProject in vscode project 'portfolio' from 'work'"),
                         {"name": "project.open", "args": {}})
        self.assertTrue(training.is_consistent(row["text"], row["intents"]))
        self.assertFalse(training.is_consistent("open an unrelated private project in Finder", [{"name": "project.open", "args": {}}]))

    def test_workspace_dataset_is_synthetic_and_independent(self):
        train = [json.loads(line) for line in (ROOT / "dataset/train-072-workspace.jsonl").read_text().splitlines()]
        held = [json.loads(line) for line in (ROOT / "training/eval_workspace.jsonl").read_text().splitlines()]
        self.assertFalse({row["text"].casefold() for row in train} & {row["text"].casefold() for row in held})
        for row in train + held:
            self.assertNotIn("/Users/", json.dumps(row))
            self.assertNotIn("/Volumes/", json.dumps(row))
            if row.get("workspace_negative"): continue
            self.assertEqual(len(row["intents"]), len(row["resolved_args"]))
            self.assertTrue(all(intent["args"] == {} for intent in row["intents"]))

    def test_native_descriptions_round_trip_and_only_authored_corrections_are_rewarded(self):
        row = json.loads((ROOT / "dataset/train-066-native-search.jsonl").read_text().splitlines()[0])
        action = row["intents"][0]
        description = "File search: " + json.dumps(row["resolved_args"])
        self.assertEqual(training.description_to_intent(description), action)
        self.assertEqual(training.description_to_intent("File result: preview 2"),
                         {"name": "files.result", "args": {}})
        self.assertEqual(training.description_to_intent("Settings: bluetooth"),
                         {"name": "settings.open", "args": {}})
        self.assertTrue(training.is_consistent(row["text"], [action]))
        self.assertFalse(training.is_consistent("find the unrelated secret spreadsheet", [action]))
        events = [
            {"event": "plan", "request_id": "search", "text": row["text"], "actions": [description]},
            {"event": "execute_step", "request_id": "search", "success": True},
            {"event": "execute_command", "request_id": "search", "success": True, "outcome": "success"},
        ]
        self.assertEqual(len(self.harvest(events)), 1)
        events[0]["text"] = "find the unrelated secret spreadsheet"
        self.assertEqual(self.harvest(events), [])

    def test_failed_model_hit_is_never_rewarded(self):
        rows = self.events()
        rows[-1]["success"] = False
        self.assertEqual(self.harvest(rows), [])

    def test_incomplete_or_cancelled_runs_are_never_rewarded(self):
        rows = self.events()
        self.assertEqual(self.harvest(rows[:-1]), [])
        rows[-1]["outcome"] = "cancelled"
        self.assertEqual(self.harvest(rows), [])

    def test_failed_step_overrides_legacy_command_success_flag(self):
        rows = self.events()
        rows[2]["success"] = False
        self.assertEqual(self.harvest(rows), [])

    def test_rejected_model_plan_cannot_override_successful_fallback(self):
        rows = self.events()
        rows[0]["actions"] = [{"name": "app.open", "args": {"name": "Chrome"}}]
        pairs = self.harvest(rows)
        self.assertEqual(len(pairs), 1)
        self.assertEqual(pairs[0]["source"], "executed_plan")
        self.assertIn("Spotify", pairs[0]["target_text"])


if __name__ == "__main__":
    unittest.main()
