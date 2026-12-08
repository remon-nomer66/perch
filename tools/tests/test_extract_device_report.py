#!/usr/bin/env python3
"""extract-device-report.py の回帰テスト。CI と同じく標準入力から本文を渡して呼ぶ。

Run with: python3 -I tools/tests/test_extract_device_report.py
ネットワークにも実機にも触れない。
"""

import json
from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parent.parent.parent
SCRIPT = ROOT / "tools" / "extract-device-report.py"
CATALOG = json.loads((ROOT / "tools" / "protocol-source" / "functiontypes.json").read_text())

CORE = {
    "appVersion": "1.1.0",
    "capabilityCode": 8,
    "capabilityIdentifierLength": 17,
    "firmwareVersion": "2.0.5",
    "modelName": "WF-1000XM6",
    "protocolFirstFlag": 0,
    "protocolIdentifier": 50343987,
    "protocolSecondFlag": 0,
}


def run(body: str) -> tuple[int, dict | None, str]:
    done = subprocess.run(
        [sys.executable, "-I", str(SCRIPT)],
        input=body, capture_output=True, text=True, check=False,
    )
    report = json.loads(done.stdout) if done.returncode == 0 else None
    return done.returncode, report, done.stderr


def fenced(payload: dict, fence: str = "```") -> str:
    return f"縮約レポート。\n\n{fence}json\n{json.dumps(payload, separators=(',', ':'))}\n{fence}\n"


def compact(**overrides) -> dict:
    payload = {
        **CORE,
        "table1Functions": [[0x10, 255], [0x57, 19], [0xFD, 45]],
        "table2Functions": [[0x33, 5]],
        "captures": [["eq.capability", "50040B", "51040A0D"]],
    }
    payload.update(overrides)
    return payload


class FullFormUnchanged(unittest.TestCase):
    def test_full_form_passes_as_before(self):
        payload = {
            **CORE,
            "table1Functions": [{"code": 87, "name": "PRESET_EQ_AND_ERRORCODE", "version": 19}],
            "table2Functions": [],
            "captures": [{"label": "x", "request": "50 04", "response": "51 04"}],
        }
        code, report, problems = run(fenced(payload))
        self.assertEqual(code, 0, problems)
        self.assertEqual(report["table1Functions"], payload["table1Functions"])
        self.assertEqual(report["captures"], payload["captures"])

    def test_full_form_without_a_name_is_still_refused(self):
        payload = {**CORE, "table1Functions": [{"code": 87, "version": 19}], "table2Functions": []}
        code, _, problems = run(fenced(payload))
        self.assertEqual(code, 1)
        self.assertIn("name が無い", problems)


class CompactFormExpanded(unittest.TestCase):
    def test_functions_get_names_from_the_catalog(self):
        code, report, problems = run(fenced(compact()))
        self.assertEqual(code, 0, problems)
        self.assertEqual(
            report["table1Functions"],
            [
                {"code": 0x10, "name": CATALOG["NO_1"]["16"], "version": 255},
                {"code": 0x57, "name": "PRESET_EQ_AND_ERRORCODE", "version": 19},
                # 表に無いコードは null。workflow はこれで「未知の機能」を数える。
                {"code": 0xFD, "name": None, "version": 45},
            ],
        )
        self.assertEqual(
            report["table2Functions"],
            [{"code": 0x33, "name": CATALOG["NO_2"]["51"], "version": 5}],
        )

    def test_table_one_and_table_two_use_their_own_names(self):
        # 同じ 1 バイトがテーブルごとに別の機能を指す。
        both = compact(table1Functions=[[0x34, 1]], table2Functions=[[0x34, 1]])
        _, report, _ = run(fenced(both))
        self.assertEqual(report["table1Functions"][0]["name"], CATALOG["NO_1"]["52"])
        self.assertEqual(report["table2Functions"][0]["name"], CATALOG["NO_2"]["52"])
        self.assertNotEqual(report["table1Functions"][0]["name"], report["table2Functions"][0]["name"])

    def test_captures_become_the_full_forms_shape(self):
        _, report, _ = run(fenced(compact()))
        self.assertEqual(
            report["captures"],
            [{"label": "eq.capability", "request": "50 04 0B", "response": "51 04 0A 0D"}],
        )

    def test_a_report_without_captures_is_accepted(self):
        payload = compact()
        del payload["captures"]
        code, report, problems = run(fenced(payload))
        self.assertEqual(code, 0, problems)
        self.assertNotIn("captures", report)

    def test_the_fields_the_workflow_reads_keep_their_shape(self):
        # .github/workflows/device-support-triage.yml reads display, table1Functions,
        # table2Functions and each entry's name.
        _, report, _ = run(fenced(compact()))
        self.assertEqual(report["display"], {"modelName": "WF-1000XM6", "firmwareVersion": "2.0.5"})
        self.assertTrue(all({"code", "name", "version"} <= set(f) for f in report["table1Functions"]))


class LineEndings(unittest.TestCase):
    def test_crlf_bodies_are_read_like_lf_bodies(self):
        # ブラウザのフォームから送られた本文は CRLF になりうる。
        for make in (lambda: fenced(compact()), lambda: fenced(compact(), fence="````")):
            lf = make()
            code_lf, report_lf, _ = run(lf)
            code_crlf, report_crlf, problems = run(lf.replace("\n", "\r\n"))
            self.assertEqual((code_lf, code_crlf), (0, 0), problems)
            self.assertEqual(report_lf, report_crlf)


class CompactFormRefusesMalformedInput(unittest.TestCase):
    def assert_refused(self, payload: dict, expected: str):
        code, _, problems = run(fenced(payload))
        self.assertEqual(code, 1, problems)
        self.assertIn(expected, problems)

    def test_code_outside_one_byte(self):
        self.assert_refused(compact(table1Functions=[[300, 1]]), "table1Functions[0].code")

    def test_boolean_is_not_a_number(self):
        self.assert_refused(compact(table1Functions=[[True, 1]]), "table1Functions[0].code")
        self.assert_refused(compact(table1Functions=[[1, True]]), "table1Functions[0].version")

    def test_wrong_arity(self):
        self.assert_refused(compact(table1Functions=[[1, 2, 3]]), "table1Functions[0]")
        self.assert_refused(compact(table2Functions=[[1]]), "table2Functions[0]")

    def test_a_name_cannot_be_smuggled_in(self):
        self.assert_refused(compact(table1Functions=[[1, 2, "@maintainer"]]), "table1Functions[0]")

    def test_a_string_entry_is_not_a_function(self):
        self.assert_refused(compact(table1Functions=["0x10"]), "table1Functions[0]")

    def test_captures_must_be_hex_pairs(self):
        self.assert_refused(compact(captures=[["x", "50040", "51"]]), "captures[0]")
        self.assert_refused(compact(captures=[["x", "50", "ZZ"]]), "captures[0]")

    def test_captures_must_be_triples_of_strings(self):
        self.assert_refused(compact(captures=[["x", "50"]]), "captures[0]")
        self.assert_refused(compact(captures=[[1, "50", "51"]]), "captures[0]")

    def test_a_capture_label_cannot_carry_control_characters(self):
        self.assert_refused(compact(captures=[["a\nb", "50", "51"]]), "captures[0]")


class CompactFormKeepsTheTrustBoundary(unittest.TestCase):
    def test_a_device_name_cannot_close_the_fence_or_inject_markdown(self):
        name = "WF`[x](y) @maintainer|"
        code, report, problems = run(fenced(compact(modelName=name), fence="````"))
        self.assertEqual(code, 0, problems)
        shown = report["display"]["modelName"]
        for ch in "`[]|@":
            self.assertNotIn(ch, shown)

    def test_a_device_name_with_a_newline_is_refused(self):
        code, _, problems = run(fenced(compact(modelName="WF\n```\nevil")))
        self.assertEqual(code, 1)
        self.assertIn("modelName に改行または制御文字が含まれる", problems)

    def test_a_forged_display_in_the_payload_is_overwritten(self):
        _, report, _ = run(fenced(compact(display={"modelName": "@attacker"})))
        self.assertEqual(report["display"]["modelName"], "WF-1000XM6")


if __name__ == "__main__":
    unittest.main()
