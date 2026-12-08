#!/usr/bin/env python3
"""対応申請の本文から、機械可読ブロックを取り出して検査する。

標準入力に Issue の本文（またはフォームの `report` フィールドの内容）を与える。
妥当なら整形したJSONを標準出力へ書き、終了コード0を返す。
妥当でなければ理由を標準エラーへ書き、終了コード1を返す。

    python3 tools/extract-device-report.py < body.md

本文は2つの形のどちらでもよい。アプリは本文が URL に載れば通常形、載らなければ縮約形を
使う。縮約形は機能を `[code, version]`、生の応答を `[label, request, response]`
(request/response は空白なしの16進)の配列で持ち、名前は載せない。ここで通常形と同じ形へ
展開し、名前は tools/protocol-source/functiontypes.json から補う。以降の処理はどちらの形
から来たかを知らなくてよい。

本文の書式に依存しすぎないよう、取り出しは次の規則だけに頼る。

- 開きは、バッククォートの連続に `json` が続く行
- 閉じは、同じ長さのバッククォートだけの行

フェンスの長さが3つとは限らない。機器が送る文字列にバッククォートが含まれる場合、
生成側は中身より長いフェンスを使う。長さを決め打ちすると、まさにその機器の申請だけ
取りこぼす。
"""

from __future__ import annotations

import json
import pathlib
import re
import sys

OPENING = re.compile(r"^(`{3,})json\s*$")

# 文字列項目(機種名・firmware)に許す長さ。実在の機器名はこれよりずっと短い。
MAXIMUM_TEXT_LENGTH = 200

# 改行・制御文字。機器が申告する文字列には現れないので、含まれていれば
# 申請の体裁を借りた別物とみなして検査で落とす。
CONTROL_CHARACTERS = re.compile(r"[\x00-\x1f\x7f\u2028\u2029]")

# bot が返すコメントは Markdown として描画される。機種名などはバッククォートの
# inline code に入れて表示するが、値にバッククォートが含まれると code span が
# 壊れ、その後ろの @メンション・角括弧リンク・表区切りが生きてしまう。
# 描画に関与する文字を見た目の近い無害な文字へ置き換え、コメントを生成する側は
# 必ずこの置換後の値(payload の "display")だけを使う。
DISPLAY_REPLACEMENTS = str.maketrans({
    "`": "'",
    "|": "/",
    "[": "(",
    "]": ")",
    "@": "＠",
})

# 対応の可否を判断するために欠かせない項目。欠けていれば申請として成立しない。
REQUIRED = {
    "modelName": str,
    "firmwareVersion": str,
    "protocolIdentifier": int,
    "protocolFirstFlag": int,
    "protocolSecondFlag": int,
    "capabilityCode": int,
    "capabilityIdentifierLength": int,
    "table1Functions": list,
    "table2Functions": list,
}


CATALOG_PATH = pathlib.Path(__file__).resolve().parent / "protocol-source" / "functiontypes.json"

# 機能の配列がどちらのテーブルの名前で引かれるか。同じコードがテーブルごとに別の機能を指す。
CATALOG_TABLES = {"table1Functions": "NO_1", "table2Functions": "NO_2"}

HEX_BYTES = re.compile(r"^(?:[0-9A-Fa-f]{2})*$")


def is_byte(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= 255


def spaced(hex_bytes: str) -> str:
    return " ".join(hex_bytes[i:i + 2].upper() for i in range(0, len(hex_bytes), 2))


def expand_compact(payload: object) -> tuple[object, list[str]]:
    """縮約形の機能と生応答を、通常形と同じ形へ展開する。

    配列の要素だけを対象にする。通常形のオブジェクトはそのまま通し、後段の validate が
    従来どおり判定する。名前は入力からは受け取らず、対応表からだけ引く。
    """
    if not isinstance(payload, dict):
        return payload, []

    problems: list[str] = []
    expanded = dict(payload)
    catalog: dict | None = None

    for key, table in CATALOG_TABLES.items():
        entries = payload.get(key)
        if not isinstance(entries, list):
            continue
        out: list[object] = []
        for position, entry in enumerate(entries):
            if not isinstance(entry, list):
                out.append(entry)
                continue
            where = f"{key}[{position}]"
            if len(entry) != 2:
                problems.append(f"{where} が [code, version] の2要素ではない")
                continue
            code, version = entry
            if not is_byte(code):
                problems.append(f"{where}.code が1バイトに収まらない")
            if not isinstance(version, int) or isinstance(version, bool):
                problems.append(f"{where}.version が数値ではない")
            if not is_byte(code) or not isinstance(version, int) or isinstance(version, bool):
                continue
            if catalog is None:
                try:
                    catalog = json.loads(CATALOG_PATH.read_text())
                except (OSError, ValueError):
                    problems.append("機能名の対応表を読めない")
                    return expanded, problems
            out.append({"code": code, "name": catalog[table].get(str(code)), "version": version})
        expanded[key] = out

    captures = payload.get("captures")
    if isinstance(captures, list):
        out = []
        for position, entry in enumerate(captures):
            if not isinstance(entry, list):
                out.append(entry)
                continue
            where = f"captures[{position}]"
            if len(entry) != 3 or not all(isinstance(item, str) for item in entry):
                problems.append(f"{where} が [label, request, response] の文字列3つではない")
                continue
            label, request, response = entry
            if CONTROL_CHARACTERS.search(label) or len(label) > MAXIMUM_TEXT_LENGTH:
                problems.append(f"{where}.label が不正(制御文字、または長すぎる)")
                continue
            if not HEX_BYTES.match(request) or not HEX_BYTES.match(response):
                problems.append(f"{where} の request/response が16進のバイト列ではない")
                continue
            out.append({"label": label, "request": spaced(request), "response": spaced(response)})
        expanded["captures"] = out

    return expanded, problems


def extract(body: str) -> str | None:
    lines = body.splitlines()
    for index, line in enumerate(lines):
        match = OPENING.match(line)
        if not match:
            continue
        fence = match.group(1)
        for close in range(index + 1, len(lines)):
            if lines[close].strip() == fence:
                return "\n".join(lines[index + 1:close])
    return None


def display_safe(value: str) -> str:
    """Markdown コメントへ埋め込んでも描画を乗っ取れない形にする。"""
    cleaned = CONTROL_CHARACTERS.sub(" ", value).translate(DISPLAY_REPLACEMENTS)
    if len(cleaned) > MAXIMUM_TEXT_LENGTH:
        cleaned = cleaned[:MAXIMUM_TEXT_LENGTH] + "…"
    return cleaned


def validate(payload: object) -> list[str]:
    problems: list[str] = []
    if not isinstance(payload, dict):
        return ["最上位がオブジェクトではない"]

    for key, expected in REQUIRED.items():
        if key not in payload:
            problems.append(f"{key} が無い")
            continue
        value = payload[key]
        # bool は int の派生だが、フラグの値としては受け取らない。
        if expected is int and isinstance(value, bool):
            problems.append(f"{key} が数値ではない")
        elif not isinstance(value, expected):
            problems.append(f"{key} の型が {expected.__name__} ではない")

    # 文字列項目の中身。型が合っていても、改行や制御文字が入っていれば
    # 機器の申告ではありえないので、申請として成立させない。
    for key in ("modelName", "firmwareVersion"):
        value = payload.get(key)
        if not isinstance(value, str):
            continue
        if not value.strip():
            problems.append(f"{key} が空")
        if CONTROL_CHARACTERS.search(value):
            problems.append(f"{key} に改行または制御文字が含まれる")
        if len(value) > MAXIMUM_TEXT_LENGTH:
            problems.append(f"{key} が長すぎる({MAXIMUM_TEXT_LENGTH}文字まで)")

    for table in ("table1Functions", "table2Functions"):
        for position, entry in enumerate(payload.get(table, []) or []):
            if not isinstance(entry, dict):
                problems.append(f"{table}[{position}] がオブジェクトではない")
                continue
            code = entry.get("code")
            version = entry.get("version")
            if not isinstance(code, int) or isinstance(code, bool) or not 0 <= code <= 255:
                problems.append(f"{table}[{position}].code が1バイトに収まらない")
            if not isinstance(version, int) or isinstance(version, bool):
                problems.append(f"{table}[{position}].version が数値ではない")
            # name は未知のコードで null になる。欠けているのは別の問題なので分ける。
            if "name" not in entry:
                problems.append(f"{table}[{position}].name が無い")

    return problems


def main() -> int:
    body = sys.stdin.read()

    block = extract(body)
    if block is None:
        print("機械可読ブロックが見つからない。アプリが生成した内容が"
              "書き換えられているか、貼り付けが欠けている。", file=sys.stderr)
        return 1

    try:
        payload = json.loads(block)
    except json.JSONDecodeError as error:
        print(f"機械可読ブロックがJSONとして読めない: {error}", file=sys.stderr)
        return 1

    payload, problems = expand_compact(payload)
    problems += validate(payload)
    if problems:
        for problem in problems:
            print(f"- {problem}", file=sys.stderr)
        return 1

    # Issue 本文は第三者が書ける。コメント生成側が誤って生の値を Markdown へ
    # 流し込んでも実害が出ないよう、表示専用の置換済み文字列を並記する。
    # 同名キーが申請側にあっても、ここで必ず上書きする。
    report = {
        **payload,
        "display": {
            "modelName": display_safe(payload["modelName"]),
            "firmwareVersion": display_safe(payload["firmwareVersion"]),
        },
    }

    json.dump(report, sys.stdout, ensure_ascii=False, indent=2, sort_keys=True)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
