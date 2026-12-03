#!/usr/bin/env python3
"""Unit tests for NeMo chat response mapping. Run: python3 test_app.py"""

import unittest

import app as chat


class ParseNemoBodyTests(unittest.TestCase):
    def test_maps_rails_status_blocked_to_pill(self):
        body = {
            "rails_status": {
                "detect sensitive data on input": {"status": "blocked"},
                "regex check input": {"status": "success"},
            },
            "choices": [
                {"message": {"role": "assistant", "content": "I'm sorry, I can't respond to that."}}
            ],
        }
        result = chat.parse_nemo_body(200, body)
        self.assertTrue(result["blocked"])
        self.assertEqual(result["rail"], "detect sensitive data on input")
        self.assertTrue(result["message"])

    def test_maps_activated_rails_when_status_blocked(self):
        body = {
            "status": "blocked",
            "guardrails_data": {
                "log": {"activated_rails": ["regex check input"]}
            },
            "choices": [],
        }
        result = chat.parse_nemo_body(200, body)
        self.assertTrue(result["blocked"])
        self.assertEqual(result["rail"], "regex check input")

    def test_maps_completion_as_allowed(self):
        body = {
            "choices": [
                {
                    "message": {
                        "role": "assistant",
                        "content": "- name: Install nginx\n  ansible.builtin.package:\n    name: nginx",
                    }
                }
            ]
        }
        result = chat.parse_nemo_body(200, body)
        self.assertFalse(result["blocked"])
        self.assertEqual(result["rail"], "")
        self.assertIn("nginx", result["message"])

    def test_maps_http_401_to_error(self):
        result = chat.parse_nemo_body(401, {"error": "Unauthorized"})
        self.assertFalse(result["blocked"])
        self.assertIn("401", result["error"])

    def test_maps_checks_success_without_completion(self):
        body = {
            "status": "success",
            "rails_status": {
                "detect sensitive data on input": {"status": "success"},
                "regex check input": {"status": "success"},
            },
        }
        result = chat.parse_nemo_body(200, body)
        self.assertFalse(result["blocked"])
        self.assertFalse(result["error"])
        self.assertEqual(result["message"], "")

    def test_maps_canned_unknown_completion_as_blocked(self):
        body = {
            "choices": [
                {"message": {"role": "assistant", "content": "I don't know the answer to that."}}
            ],
            "guardrails": {"config_id": "pii-ticket"},
        }
        result = chat.parse_nemo_body(200, body)
        self.assertTrue(result["blocked"])
        self.assertIn("blocked", result["message"].lower())


class TurnAndThinkTests(unittest.TestCase):
    def test_last_user_turn_drops_earlier_pii(self):
        messages = [
            {"role": "user", "content": "email alice@example.com SSN 123-45-6789"},
            {"role": "assistant", "content": "blocked"},
            {"role": "user", "content": "Write a short Ansible task to install nginx"},
        ]
        turn = chat.last_user_turn(messages)
        self.assertEqual(len(turn), 1)
        self.assertEqual(turn[0]["role"], "user")
        self.assertIn("Ansible", turn[0]["content"])
        self.assertNotIn("alice@example.com", turn[0]["content"])

    def test_generation_turn_disables_qwen_thinking(self):
        turn = chat.generation_turn(
            [{"role": "user", "content": "Write a short Ansible task"}]
        )
        self.assertIn("/no_think", turn[0]["content"])
        self.assertTrue(turn[0]["content"].startswith("Write a short Ansible task"))

    def test_strips_qwen_think_blocks(self):
        raw = "<think>\ninternal reasoning\n</think>\n- name: Install nginx"
        self.assertEqual(chat.visible_text(raw), "- name: Install nginx")

    def test_keeps_text_when_think_block_is_unclosed(self):
        raw = "<think>\nstill reasoning about nginx"
        self.assertIn("nginx", chat.visible_text(raw))


if __name__ == "__main__":
    unittest.main()

