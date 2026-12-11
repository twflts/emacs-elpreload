#!/usr/bin/env python3
# Copyright (C) 2026 twofaults
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This file is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this file.  If not, see <https://www.gnu.org/licenses/>.
"""elpreload の Emacs Lisp のファイルに、サンドボックスで変異テストを行う。

目的: ソースの一部を 1 か所ずつ書き換え（変異体）、その変化に気付くべき
ERT のテストを実行する。どのテストも失敗しない変異体（生存）を報告する。
生存した変異体は、足りないテストを示す。

安全: プロジェクトのファイルは読むだけである。直下の *.el と test/、
scripts/ を、プロジェクトの外の新しい一時ディレクトリに、作業者ごとに写し、
変異体はその写しにだけ書く。写しは、終了時に消す（エラーと C-c の後も）。
プロジェクトのファイルのハッシュを実行の前後で比べ、変わっていれば報告する
（終了コード 3）。時間を超えたテストは、プロセスグループの ID で止める。
名前のパターンでプロセスを止めることはしない。

使い方:
  scripts/mutation-test.py --file elpreload.el --tests 'elpreload-test-' \\
      [--defun NAME]... [--lines A-B]... [--diff OLD-FILE]
      [--load FEATURE]... [--operators NAME,...] [--jobs N]
      [--timeout-factor F] [--timeout-extra SECONDS]
      [--exclusions FILE] [--list] [--report FILE.json]

  --file       変異させるファイル（プロジェクトからの相対パス。複数可）
  --tests      変異体ごとに実行する ERT のテストの名前の正規表現（--list
               以外では必須）。1 件以上のテストに一致しなければならない
  --defun      この名前のトップレベルのフォームの中だけを変異させる
  --lines      このファイルのこの行だけを変異させる（A-B または A）
  --diff       OLD-FILE（.claude/backup のバックアップなど）と異なる行
               だけを変異させる（--file は 1 つだけ）
  --load       読み込むテストの feature（複数可。既定は全ての
               test/*-test.el）
  --operators  変異の演算子の名前（コンマ区切り。既定は全て）
  --jobs       並列に動かす作業者の数（既定は CPU の数と 4 の小さい方）
  --timeout-*  変異なしの実行の F 倍に SECONDS 秒を足した時間を超えた
               変異体は、タイムアウトにする（既定は 3 と 10）
  --exclusions 除外する変異体の ID の一覧（1 行に「ID  # 理由」。既定は
               test/mutation-exclusions.txt があればそれ）
  --list       変異体と ID を表示し、テストは実行しない
  --report     全ての結果を JSON で書き出す
  --project    プロジェクトの最上位（既定はこのスクリプトの上のディレクトリ）

結果: killed（テストが失敗した）、timeout（時間を超えた）、survived
（全てのテストが成功した）、error（ファイルを読み込めないなど、テストが
実行されなかった）、excluded（除外した）。変異スコアは
(killed + timeout) / (killed + timeout + survived) である。
終了コード: 生存がなければ 0、あれば 1、使い方の誤りと、変異なしで
テストが失敗したときは 2、実行中にプロジェクトのファイルが変わったときは 3。

テストの Emacs の HOME と TMPDIR は、写しの中に置き、実行のたびに空に
する。テストが作るファイルも、写しと一緒に消える。
このスクリプトを強制的に止めた（SIGKILL）ときは、
後始末が動かず、一時ディレクトリ（elpreload-mutation-*）が残るが、消してよい。
テストの Emacs は、coreutils の timeout があれば、それで包むため、時間切れ
で終わる。

依存: Python 3.12（標準ライブラリのみ）、Emacs（環境変数 EMACS、なければ
PATH の emacs）、POSIX（プロセスグループ。Windows では動かない）、任意で
coreutils の timeout。

対象の配置は、直下の *.el と test/*-test.el である。テストは
ファイルを削除する処理を含むため、実行は `~/.claude/rules/bin/mutation_sandbox.py'
などの隔離の中で行うことを推奨する。
"""
from __future__ import annotations

import argparse
import concurrent.futures
import dataclasses
import difflib
import hashlib
import json
import math
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Callable
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parent.parent
COPIED_DIRECTORIES = ("test", "scripts")
# ソースはプロジェクトの直下にある。直下のファイルは、このパターンを写す。
COPIED_TOP_LEVEL_PATTERNS = ("*.el",)
IGNORED_FILE_PATTERNS = ("*.elc", "*~", "*.mut", "#*#", ".#*")
DEFAULT_EXCLUSIONS = Path("test/mutation-exclusions.txt")
# 変異なしの実行の上限。テストが止まったときに、待ち続けないためである。
BASELINE_TIMEOUT_SECONDS = 600
# coreutils の timeout に渡す、このスクリプト自身の時間切れからの猶予（秒）。
# このスクリプトが先に時間切れを判定し、timeout は、このスクリプトが消えた
# ときだけ働く。
GUARD_MARGIN_SECONDS = 5

DELIMITERS = set("()[]\"';`,") | set(" \t\n\r\f")
DEFINING_FORMS = {
    "defun", "cl-defun", "defmacro", "cl-defmacro", "defsubst",
    "cl-defgeneric", "cl-defmethod", "define-minor-mode",
    "define-derived-mode", "defvar", "defvar-local", "defconst",
    "defcustom", "defface", "ert-deftest",
}
# 引数を順に評価するフォームと、本体の前にある引数の数。本体の各フォームは
# 取り除ける（remove の演算子）。
BODY_FORMS = {
    "progn": 0, "when": 1, "unless": 1, "let": 1, "let*": 1,
    "dolist": 1, "dotimes": 1, "save-excursion": 0,
    "save-restriction": 0, "with-current-buffer": 1,
    "with-selected-window": 1, "with-selected-frame": 1,
    "unwind-protect": 1, "while": 1, "defun": 2, "cl-defun": 2,
    "defsubst": 2, "defmacro": 2,
}
# リストの先頭（関数の位置）の記号の置き換え。
SYMBOL_SWAPS = {
    "boundary": {"<": "<=", "<=": "<", ">": ">=", ">=": ">"},
    "negate": {"=": "/=", "/=": "=", "<": ">=", ">=": "<", ">": "<=",
               "<=": ">", "when": "unless", "unless": "when",
               "string-prefix-p": "string-suffix-p",
               "string-suffix-p": "string-prefix-p"},
    "math": {"+": "-", "-": "+", "*": "/", "/": "*", "1+": "1-",
             "1-": "1+", "max": "min", "min": "max"},
    "logic": {"and": "or", "or": "and", "not": "identity",
              "null": "identity"},
}
OPERATORS = ("boundary", "negate", "math", "logic", "condition",
             "literal", "remove")
# 中の値が挙動を変えないフォーム（インデントの指定など）。
SKIPPED_FORMS = {"declare"}
# 値でない要素の位置（先頭が 0）。変数の名前とラムダリストで、nil を t に
# すると、意味の違う変異ではなく、壊れたコードになる。
NAME_POSITIONS = {
    "condition-case": 1, "lambda": 1, "defun": 2, "cl-defun": 2,
    "defmacro": 2, "cl-defmacro": 2, "defsubst": 2, "ert-deftest": 2,
}
INTEGER = re.compile(r"[-+]?[0-9]+\Z")
# --load の値。(require '値) に埋め込むため、区切りの文字を許さない。
FEATURE_NAME = re.compile(r"[^\s()\[\]'\"`,;#?\\]+\Z")
STATUSES = ("killed", "timeout", "survived", "error", "excluded")


@dataclasses.dataclass
class Token:
    """Emacs Lisp のソースの字句。

    Attributes:
        kind: "open"、"close"、"symbol"、"string"、"quote"（前置の文字
            ' ` , ,@ #'）、"char"（文字のリテラル）のいずれか。
        start: 最初の文字の位置（テキストの先頭から 0 起点）。
        end: 最後の文字の次の位置。
        line: 最初の文字の行番号（1 起点）。
        text: 字句の文字列。
    """

    kind: str
    start: int
    end: int
    line: int
    text: str


@dataclasses.dataclass
class Mutant:
    """ソースのファイルの 1 か所の変更（変異体）。

    Attributes:
        mutant_id: ファイルのほかの箇所を変えても変わらない名前。
            ファイル::フォーム::演算子:元->置換#N の形で、N は同じフォームの
            中の同じ変更の番号である。
        file: プロジェクトからの相対パス。
        line: 変更する行（1 起点）。
        start: 置き換える文字列の位置。
        end: 置き換える文字列の次の位置。
        operator: 変異の演算子の名前。
        original: 置き換える前の文字列。
        replacement: 置き換えた後の文字列。
        form: トップレベルのフォームの名前。名前がなければ "-"。
    """

    mutant_id: str
    file: str
    line: int
    start: int
    end: int
    operator: str
    original: str
    replacement: str
    form: str


@dataclasses.dataclass
class Result:
    """1 つの変異体に対するテストの結果。

    Attributes:
        mutant: 変異体。
        status: STATUSES のいずれか。
        seconds: テストの実行にかかった秒数。
        detail: 最初に失敗したテストの名前、またはエラーの理由。
    """

    mutant: Mutant
    status: str
    seconds: float
    detail: str


@dataclasses.dataclass
class RunOutcome:
    """変異体を入れずに、または入れて、テストを 1 回実行した結果。

    Attributes:
        status: "passed"、"failed"、"timeout"、"error" のいずれか。
        seconds: 実行にかかった秒数。
        detail: 最初に失敗したテストの名前、またはエラーの理由。
    """

    status: str
    seconds: float
    detail: str


@dataclasses.dataclass
class Summary:
    """結果の件数と変異スコア。

    Attributes:
        counts: STATUSES ごとの件数。
        score: 変異スコア（百分率）。数える変異体がなければ 100。
    """

    counts: dict[str, int]
    score: float


class UsageError(Exception):
    """指定またはテストの状態が、実行を許さないことを表す。"""


def tokenize(text: str) -> list[Token]:
    """Emacs Lisp のソースを字句に分ける。コメントは捨てる。

    文字列、コメント、文字のリテラルからは記号を作らない。その中に変異体を
    作らないためである。
    """
    tokens: list[Token] = []
    index = 0
    line = 1
    length = len(text)
    while index < length:
        char = text[index]
        if char == "\n":
            line += 1
            index += 1
        elif char in " \t\r\f":
            index += 1
        elif char == ";":
            while index < length and text[index] != "\n":
                index += 1
        elif char in "([":
            tokens.append(Token("open", index, index + 1, line, char))
            index += 1
        elif char in ")]":
            tokens.append(Token("close", index, index + 1, line, char))
            index += 1
        elif char == '"':
            start, start_line = index, line
            index += 1
            while index < length and text[index] != '"':
                if text[index] == "\\":
                    index += 1
                if index < length and text[index] == "\n":
                    line += 1
                index += 1
            index += 1
            tokens.append(Token("string", start, index, start_line,
                                text[start:index]))
        elif char in "'`" or text.startswith("#'", index):
            width = 2 if char == "#" else 1
            tokens.append(Token("quote", index, index + width, line,
                                text[index:index + width]))
            index += width
        elif char == ",":
            width = 2 if text.startswith(",@", index) else 1
            tokens.append(Token("quote", index, index + width, line,
                                text[index:index + width]))
            index += width
        elif char == "?":
            start = index
            index += 1
            if text.startswith("\\N{", index) and "}" in text[index:]:
                # ?\N{name} の名前は、空白を含む。
                index = text.index("}", index) + 1
            elif text.startswith("\\", index):
                # ?\( ?\C-a など。区切り文字までが 1 つの文字。
                index += 2
                while index < length and text[index] not in DELIMITERS:
                    index += 2 if text[index] == "\\" else 1
            else:
                index += 1
            tokens.append(Token("char", start, index, line,
                                text[start:index]))
        else:
            start = index
            while index < length and text[index] not in DELIMITERS:
                index += 2 if text[index] == "\\" else 1
            tokens.append(Token("symbol", start, index, line,
                                text[start:index]))
    return tokens


def matching_close(tokens: list[Token], open_index: int) -> int:
    """OPEN_INDEX のリストを閉じる字句の位置を返す。"""
    depth = 0
    for index in range(open_index, len(tokens)):
        if tokens[index].kind == "open":
            depth += 1
        elif tokens[index].kind == "close":
            depth -= 1
            if depth == 0:
                return index
    return len(tokens) - 1


def form_end(tokens: list[Token], index: int) -> int:
    """INDEX から始まるフォームの最後の字句の位置を返す。

    前置の文字（' ` , #'）は、後に続くフォームに含める。
    """
    while tokens[index].kind == "quote":
        index += 1
    if tokens[index].kind == "open":
        return matching_close(tokens, index)
    return index


def list_elements(tokens: list[Token], open_index: int) -> list[int]:
    """OPEN_INDEX のリストの各要素の、最初の字句の位置を返す。"""
    elements = []
    index = open_index + 1
    close = matching_close(tokens, open_index)
    while index < close:
        elements.append(index)
        index = form_end(tokens, index) + 1
    return elements


def _is_declaration(tokens: list[Token], open_index: int) -> bool:
    """OPEN_INDEX のリストが、declare か interactive の宣言かを返す。"""
    return _head(tokens, open_index) in ("declare", "interactive")


@dataclasses.dataclass
class _Frame:
    """読んでいる途中のリスト。

    Attributes:
        open_index: リストを開く字句の位置。
        is_data: 評価されないリスト（' や ` の後、ベクタ、宣言）か。
    """

    open_index: int
    is_data: bool


type AddMutant = Callable[[Token, Token, str, str], None]


def generate_mutants(relative: str, text: str,
                     operators: tuple[str, ...] = OPERATORS
                     ) -> list[Mutant]:
    """ファイルの全ての変異体を、テキストの順に返す。

    Args:
        relative: ファイルのプロジェクトからの相対パス。ID に使う。
        text: ファイルの内容。
        operators: 使う演算子の名前。

    Returns:
        変異体。評価されないデータ（, のない ' と ` の後、ベクタ、
        declare）と、文字列、コメント、文字のリテラルは変えない。
    """
    tokens = tokenize(text)
    mutants: list[Mutant] = []
    counts: dict[tuple[str, str], int] = {}
    form_name = "-"
    stack: list[_Frame] = []
    pending_quote = False

    def add(first: Token, last: Token, operator: str,
            replacement: str) -> None:
        """FIRST から LAST までを REPLACEMENT に置き換える変異体を足す。"""
        original = text[first.start:last.end]
        change = f"{operator}:{_short(original)}->{replacement}"
        key = (form_name, change)
        counts[key] = counts.get(key, 0) + 1
        mutants.append(Mutant(
            f"{relative}::{form_name}::{change}#{counts[key]}", relative,
            first.line, first.start, last.end, operator, original,
            replacement, form_name))

    for index, token in enumerate(tokens):
        inside_data = bool(stack) and stack[-1].is_data
        if token.kind == "quote":
            if token.text in ("'", "`"):
                pending_quote = True
            elif token.text in (",", ",@"):
                pending_quote = False
            continue
        if token.kind == "open":
            if not stack:
                form_name = _top_level_name(tokens, index)
            unquoted = index > 0 and tokens[index - 1].text in (",", ",@")
            is_data = (pending_quote or token.text == "["
                       or (inside_data and not unquoted)
                       or _head(tokens, index) in SKIPPED_FORMS)
            stack.append(_Frame(index, is_data))
            pending_quote = False
            if not is_data:
                _mutate_list(tokens, index, operators, add)
            continue
        if token.kind == "close":
            if stack:
                stack.pop()
            pending_quote = False
            continue
        was_quoted = pending_quote
        pending_quote = False
        in_head_position = index > 0 and tokens[index - 1].kind == "open"
        if (token.kind == "symbol" and stack and not inside_data
                and not was_quoted and not in_head_position
                and "literal" in operators
                and not _is_name_position(tokens, stack[-1].open_index,
                                          index)):
            _mutate_literal(token, add)
    return mutants


def _mutate_literal(token: Token, add: AddMutant) -> None:
    """値の位置にある t、nil、整数の変異体を足す。"""
    if token.text == "t":
        add(token, token, "literal", "nil")
    elif token.text == "nil":
        add(token, token, "literal", "t")
    elif INTEGER.match(token.text):
        value = int(token.text)
        add(token, token, "literal", str(value + 1))
        # -1 + 1 is 0 already, and 0 stays 0: no mutant twice.
        if value not in (-1, 0):
            add(token, token, "literal", "0")


def _is_name_position(tokens: list[Token], open_index: int,
                      index: int) -> bool:
    """INDEX の字句が、変数の名前かラムダリストの位置にあるかを返す。"""
    position = NAME_POSITIONS.get(_head(tokens, open_index))
    if position is None:
        return False
    elements = list_elements(tokens, open_index)
    return position < len(elements) and elements[position] == index


def _short(text: str) -> str:
    """TEXT を 1 行にし、30 字までに切る（ID と表示に使う）。"""
    flat = " ".join(text.split())
    return flat if len(flat) <= 30 else flat[:27] + "..."


def _head(tokens: list[Token], open_index: int) -> str:
    """OPEN_INDEX のリストの先頭の記号を返す。記号でなければ空文字列。"""
    if open_index + 1 < len(tokens) and \
            tokens[open_index + 1].kind == "symbol":
        return tokens[open_index + 1].text
    return ""


def _top_level_name(tokens: list[Token], open_index: int) -> str:
    """トップレベルのフォームが定義する名前、なければ先頭の記号を返す。"""
    head = _head(tokens, open_index)
    if head in DEFINING_FORMS and open_index + 2 < len(tokens) \
            and tokens[open_index + 2].kind == "symbol":
        return tokens[open_index + 2].text
    return f"({head})" if head else "-"


def _mutate_list(tokens: list[Token], open_index: int,
                 operators: tuple[str, ...], add: AddMutant) -> None:
    """OPEN_INDEX のリストの、先頭の記号と本体の変異体を足す。"""
    head_text = _head(tokens, open_index)
    if not head_text:
        return
    head = tokens[open_index + 1]
    for operator in ("boundary", "negate", "math", "logic"):
        if operator in operators and head_text in SYMBOL_SWAPS[operator]:
            add(head, head, operator, SYMBOL_SWAPS[operator][head_text])
    elements = list_elements(tokens, open_index)
    if ("condition" in operators and len(elements) >= 2
            and head_text in ("if", "when", "unless", "while")):
        first = tokens[elements[1]]
        last = tokens[form_end(tokens, elements[1])]
        # while の条件を t にすると、必ず止まらなくなる。
        if head_text != "while":
            add(first, last, "condition", "t")
        add(first, last, "condition", "nil")
    if "remove" in operators and head_text in BODY_FORMS:
        for element in elements[BODY_FORMS[head_text] + 1:]:
            # リストでない要素（説明文字列や記号）は、取り除いても
            # 挙動が変わらない。
            if tokens[element].kind != "open" or \
                    _is_declaration(tokens, element):
                continue
            add(tokens[element], tokens[form_end(tokens, element)],
                "remove", "nil")


def changed_lines(old_text: str, new_text: str) -> set[int]:
    """NEW_TEXT のうち、OLD_TEXT にない行の番号（1 起点）を返す。"""
    matcher = difflib.SequenceMatcher(None, old_text.splitlines(),
                                      new_text.splitlines(), autojunk=False)
    lines: set[int] = set()
    for tag, _, _, new_start, new_end in matcher.get_opcodes():
        if tag in ("replace", "insert"):
            lines.update(range(new_start + 1, new_end + 1))
    return lines


def parse_line_ranges(values: list[str]) -> set[int]:
    """「12-30」「45」の形の範囲の行番号を返す。

    Raises:
        UsageError: 範囲がこの形でない、または終わりが始まりより前の場合。
    """
    lines: set[int] = set()
    for value in values:
        match = re.fullmatch(r"([0-9]+)(?:-([0-9]+))?", value)
        if not match:
            raise UsageError(f"bad line range: {value}")
        first = int(match.group(1))
        last = int(match.group(2) or first)
        if last < first:
            raise UsageError(f"bad line range: {value}")
        lines.update(range(first, last + 1))
    return lines


def select_mutants(mutants: list[Mutant], forms: list[str],
                   lines: set[int] | None) -> list[Mutant]:
    """FORMS のフォームの中で、LINES の行にある変異体を返す。

    FORMS が空、LINES が None のときは、それぞれ絞り込まない。
    """
    return [mutant for mutant in mutants
            if (not forms or mutant.form in forms)
            and (lines is None or mutant.line in lines)]


def read_exclusions(path: Path) -> dict[str, str]:
    """除外する変異体の ID と理由を、PATH のファイルから読む。

    Returns:
        ID から理由への辞書。行は「ID  # 理由」の形で、空行と # で始まる行は
        読み飛ばす。ファイルがなければ空の辞書。
    """
    if not path.exists():
        return {}
    exclusions = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        mutant_id, _, reason = stripped.partition("  #")
        exclusions[mutant_id.strip()] = reason.strip()
    return exclusions


def apply_mutant(text: str, mutant: Mutant) -> str:
    """TEXT に MUTANT を入れた文字列を返す。"""
    return text[:mutant.start] + mutant.replacement + text[mutant.end:]


def hash_project_files(root: Path) -> dict[str, str]:
    """写す対象のディレクトリの、全てのファイルの SHA-256 を返す。"""
    paths = [path for pattern in COPIED_TOP_LEVEL_PATTERNS
             for path in root.glob(pattern)]
    for directory in COPIED_DIRECTORIES:
        paths += (root / directory).rglob("*")
    return {str(path.relative_to(root)):
            hashlib.sha256(path.read_bytes()).hexdigest()
            for path in sorted(paths)
            if path.is_file() and not _ignored(path)}


def _ignored(path: Path) -> bool:
    """PATH が、生成されたファイルかバックアップかを返す。"""
    return any(path.match(pattern) for pattern in IGNORED_FILE_PATTERNS)


class Sandbox:
    """一時ディレクトリにある、作業者ごとのプロジェクトの写し。

    Attributes:
        root: 写しを置く一時ディレクトリ。
        workers: 各作業者の写しのディレクトリ。
    """

    def __init__(self, project: Path, count: int) -> None:
        """PROJECT のディレクトリの写しを COUNT 個作る。

        Raises:
            UsageError: 一時ディレクトリがプロジェクトの中にある場合
                （TMPDIR の設定による）。
        """
        self.root = Path(tempfile.mkdtemp(prefix="elpreload-mutation-"))
        if self.root.resolve().is_relative_to(project.resolve()):
            shutil.rmtree(self.root)
            raise UsageError("the temporary directory is inside the "
                             f"project: {self.root}")
        self.workers: list[Path] = []
        try:
            for number in range(count):
                worker = self.root / f"worker-{number}"
                worker.mkdir(parents=True)
                for pattern in COPIED_TOP_LEVEL_PATTERNS:
                    for source in project.glob(pattern):
                        shutil.copy2(source, worker / source.name)
                for directory in COPIED_DIRECTORIES:
                    if (project / directory).is_dir():
                        shutil.copytree(
                            project / directory, worker / directory,
                            symlinks=True, ignore=shutil.ignore_patterns(
                                *IGNORED_FILE_PATTERNS))
                (worker / "home").mkdir(parents=True)
                (worker / "tmp").mkdir()
                self.workers.append(worker)
        except BaseException:
            self.remove()
            raise

    def remove(self) -> None:
        """全ての写しを消す。"""
        shutil.rmtree(self.root, ignore_errors=True)


class Runner:
    """プロジェクトの写しで、選んだ ERT のテストを実行する。

    Attributes:
        emacs: Emacs のプログラム。
        selector: テストの名前の正規表現。
        features: 読み込むテストの feature。
    """

    def __init__(self, emacs: str, selector: str,
                 features: list[str]) -> None:
        """テストの実行に要るものを持つ。"""
        self.emacs = emacs
        self.selector = selector
        self.features = features
        self._lock = threading.Lock()
        self._running: set[int] = set()
        self._stopping = False
        self._guard = shutil.which("timeout")

    def command(self, timeout: float) -> list[str]:
        """テストを実行する Emacs のコマンド行を返す。

        coreutils の timeout があれば、TIMEOUT 秒に猶予を足した時間で包む。
        このスクリプトが SIGKILL で消えても、Emacs が残らないためである。
        """
        guard: list[str] = []
        if self._guard:
            limit = math.ceil(timeout) + GUARD_MARGIN_SECONDS
            guard = [self._guard, "-k", str(GUARD_MARGIN_SECONDS),
                     str(limit)]
        arguments = guard + [self.emacs, "-Q", "--batch", "-L", ".", "-L",
                     "test", "-l", "ert", "--eval",
                     "(setq load-prefer-newer t)"]
        for feature in self.features:
            arguments += ["--eval", f"(require '{feature})"]
        selector = _lisp_string(self.selector)
        arguments += ["--eval", f"(ert-run-tests-batch-and-exit {selector})"]
        return arguments

    def run(self, worker: Path, timeout: float) -> RunOutcome:
        """WORKER の写しでテストを実行し、TIMEOUT 秒を超えたら止める。

        Returns:
            実行の結果。停止の後（stop_all の後）は、実行せずに "error"。
        """
        # 一時ファイルも写しの中に置く。時間切れで止めた Emacs は、
        # ert-run-tests-batch-and-exit が作るディレクトリを消さないためである。
        # 前の実行が残したファイルで結果が変わらないように、毎回空にする。
        for name in ("home", "tmp"):
            _make_empty(worker / name)
        environment = dict(os.environ, HOME=str(worker / "home"),
                           TMPDIR=str(worker / "tmp"))
        started = time.monotonic()
        with self._lock:
            if self._stopping:
                return RunOutcome("error", 0.0, "stopped")
            process = subprocess.Popen(
                self.command(timeout), cwd=worker, env=environment,
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, start_new_session=True,
                text=True, errors="replace")
            self._running.add(process.pid)
        try:
            output, _ = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            _stop_group(process)
            return RunOutcome("timeout", time.monotonic() - started, "")
        finally:
            with self._lock:
                self._running.discard(process.pid)
        status, detail = classify_output(output, process.returncode)
        return RunOutcome(status, time.monotonic() - started, detail)

    def stop_all(self) -> None:
        """実行中のテストを全て止め、新しい実行を始めないようにする。"""
        with self._lock:
            self._stopping = True
            running = list(self._running)
        for pid in running:
            try:
                os.killpg(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


def _make_empty(directory: Path) -> None:
    """DIRECTORY を、空のディレクトリにする。

    テストがモードを変えたディレクトリも消せるように、先に所有者の権限を
    戻す。シンボリックリンクはたどらない。
    """
    for current, names, _ in os.walk(directory):
        for name in names:
            path = os.path.join(current, name)
            if not os.path.islink(path):
                os.chmod(path, 0o700)
    shutil.rmtree(directory, ignore_errors=True)
    directory.mkdir(parents=True, exist_ok=True)


def _lisp_string(text: str) -> str:
    """TEXT を Emacs Lisp の文字列のリテラルにして返す。"""
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _stop_group(process: subprocess.Popen[str]) -> None:
    """PROCESS と、それが始めたプロセスを、グループの ID で止める。"""
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.communicate()


RAN = re.compile(r"^Ran (\d+) tests?, (\d+) results? as expected, "
                 r"(\d+) unexpected", re.MULTILINE)
FAILED = re.compile(r"^\s+FAILED\s+(?:\d+/\d+\s+)?(\S+)", re.MULTILINE)


def classify_output(output: str, returncode: int) -> tuple[str, str]:
    """ERT の 1 回の実行の出力から、状態と詳細を返す。

    Returns:
        (状態, 詳細)。状態は "passed"、"failed"、"error" のいずれか。
        "Ran" の行がない（読み込みの失敗など）か、0 件のときは "error"。
    """
    ran = RAN.search(output)
    if not ran:
        tail = " | ".join(output.strip().splitlines()[-3:])
        return "error", tail[-300:]
    if int(ran.group(1)) == 0:
        return "error", "no test matches the selector"
    if int(ran.group(3)) > 0:
        failed = FAILED.search(output)
        return "failed", failed.group(1) if failed else ""
    if returncode != 0:
        return "error", f"exit status {returncode}"
    return "passed", ""


def run_mutants(project: Path, mutants: list[Mutant], runner: Runner,
                jobs: int, timeout_factor: float, timeout_extra: float,
                exclusions: dict[str, str],
                progress: Callable[[str], None] = print) -> list[Result]:
    """PROJECT の写しで、変異体ごとにテストを実行する。

    Args:
        project: プロジェクトの最上位。ファイルは読むだけである。
        mutants: 実行する変異体。
        runner: 選んだテストを実行する。
        jobs: 作業者の数。作業者ごとに写しを作る。
        timeout_factor: 変異なしの実行時間に掛ける数。
        timeout_extra: タイムアウトに足す秒数。
        exclusions: 除外する変異体の ID と理由。
        progress: 変異体ごとの結果の 1 行を受け取る関数。

    Returns:
        MUTANTS の順の結果。

    Raises:
        UsageError: 変異なしでテストが失敗する、または実行されない場合。
    """
    results: dict[int, Result] = {}
    to_run: list[tuple[int, Mutant]] = []
    for number, mutant in enumerate(mutants):
        if mutant.mutant_id in exclusions:
            results[number] = Result(mutant, "excluded", 0.0,
                                     exclusions[mutant.mutant_id])
        else:
            to_run.append((number, mutant))
    sandbox = Sandbox(project, max(1, min(jobs, len(to_run))))
    try:
        baseline = runner.run(sandbox.workers[0], BASELINE_TIMEOUT_SECONDS)
        if baseline.status != "passed":
            raise UsageError("the tests do not pass without mutants "
                             f"({baseline.status}): {baseline.detail}")
        timeout = baseline.seconds * timeout_factor + timeout_extra
        progress(f"baseline: {baseline.seconds:.1f} s, timeout "
                 f"{timeout:.1f} s, {len(to_run)} mutant(s), "
                 f"{len(sandbox.workers)} worker(s)")
        free: queue.Queue[Path] = queue.Queue()
        for worker in sandbox.workers:
            free.put(worker)

        def run_one(mutant: Mutant) -> Result:
            """空いている写しに MUTANT を入れてテストし、写しを戻す。"""
            worker = free.get()
            path = worker / mutant.file
            original = path.read_text(encoding="utf-8")
            try:
                path.write_text(apply_mutant(original, mutant),
                                encoding="utf-8")
                outcome = runner.run(worker, timeout)
            finally:
                path.write_text(original, encoding="utf-8")
                free.put(worker)
            status = {"failed": "killed", "passed": "survived"}.get(
                outcome.status, outcome.status)
            progress(f"{status:9} {mutant.file}:{mutant.line} "
                     f"{mutant.operator} {_short(mutant.original)} -> "
                     f"{mutant.replacement}")
            return Result(mutant, status, outcome.seconds, outcome.detail)

        with concurrent.futures.ThreadPoolExecutor(len(sandbox.workers)) \
                as executor:
            futures = {executor.submit(run_one, mutant): number
                       for number, mutant in to_run}
            try:
                for future in concurrent.futures.as_completed(futures):
                    results[futures[future]] = future.result()
            except BaseException:
                for future in futures:
                    future.cancel()
                runner.stop_all()
                raise
    finally:
        sandbox.remove()
    return [results[number] for number in sorted(results)]


def summarize(results: list[Result]) -> Summary:
    """状態ごとの件数と、変異スコアを返す。

    スコアは (killed + timeout) / (killed + timeout + survived) の百分率で
    ある。error と excluded は数えない。
    """
    counts = {status: 0 for status in STATUSES}
    for result in results:
        counts[result.status] += 1
    detected = counts["killed"] + counts["timeout"]
    counted = detected + counts["survived"]
    score = 100.0 if counted == 0 else 100.0 * detected / counted
    return Summary(counts, score)


def _parse_arguments(argv: list[str]) -> argparse.Namespace:
    """ARGV の指定を返す。"""
    parser = argparse.ArgumentParser(
        description="Mutation testing of elpreload in a sandbox.",
        epilog="See the docstring of this file for the details.")
    parser.add_argument("--file", action="append", required=True)
    parser.add_argument("--tests")
    parser.add_argument("--defun", action="append", default=[])
    parser.add_argument("--lines", action="append", default=[])
    parser.add_argument("--diff")
    parser.add_argument("--load", action="append", default=[])
    parser.add_argument("--operators", default=",".join(OPERATORS))
    parser.add_argument("--jobs", type=int,
                        default=min(4, os.cpu_count() or 1))
    parser.add_argument("--timeout-factor", type=float, default=3.0)
    parser.add_argument("--timeout-extra", type=float, default=10.0)
    parser.add_argument("--exclusions")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--report")
    parser.add_argument("--project")
    return parser.parse_args(argv)


def collect_mutants(project: Path, options: argparse.Namespace
                    ) -> list[Mutant]:
    """OPTIONS が選ぶ、PROJECT のファイルの変異体を返す。

    Raises:
        UsageError: ファイルや演算子がない、--diff に複数のファイルを
            指定した、--jobs が 1 未満の場合。
    """
    operators = tuple(name.strip() for name in options.operators.split(",")
                      if name.strip())
    unknown = [name for name in operators if name not in OPERATORS]
    if unknown:
        raise UsageError(f"unknown operator: {', '.join(unknown)}")
    if options.diff and len(options.file) != 1:
        raise UsageError("--diff needs exactly one --file")
    if options.jobs < 1:
        raise UsageError("--jobs must be 1 or more")
    root = project.resolve()
    lines = parse_line_ranges(options.lines) if options.lines else None
    mutants: list[Mutant] = []
    for relative in options.file:
        path = (root / relative).resolve()
        if not path.is_file() or not path.is_relative_to(root):
            raise UsageError(f"no such file in the project: {relative}")
        name = path.relative_to(root).as_posix()
        copied = (name.split("/")[0] in COPIED_DIRECTORIES
                  or ("/" not in name and any(
                      path.match(pattern)
                      for pattern in COPIED_TOP_LEVEL_PATTERNS)))
        if not copied:
            raise UsageError(f"not a copied file: {relative}")
        text = path.read_text(encoding="utf-8")
        file_lines = lines
        if options.diff:
            changed = changed_lines(
                Path(options.diff).read_text(encoding="utf-8"), text)
            file_lines = changed if lines is None else lines & changed
        mutants += select_mutants(generate_mutants(name, text, operators),
                                  options.defun, file_lines)
    return mutants


def default_features(project: Path) -> list[str]:
    """PROJECT の全ての test/*-test.el の feature を返す。"""
    return [path.stem for path in sorted(
        (project / "test").glob("*-test.el"))]


def _print_results(results: list[Result], summary: Summary) -> None:
    """生存とエラーの変異体と、件数とスコアを表示する。"""
    print("\nNot detected:")
    for result in results:
        if result.status not in ("survived", "error"):
            continue
        mutant = result.mutant
        print(f"  {result.status:8} {mutant.file}:{mutant.line} "
              f"{_short(mutant.original)!r} -> {mutant.replacement!r}")
        print(f"           id: {mutant.mutant_id}")
        if result.detail:
            print(f"           {result.detail}")
    counts = ", ".join(f"{status} {summary.counts[status]}"
                       for status in STATUSES)
    print(f"\n{counts}; score {summary.score:.1f}%")


def _write_report(path: Path, results: list[Result],
                  summary: Summary) -> None:
    """全ての結果を、JSON で PATH に書く。"""
    rows = []
    for result in results:
        row = dataclasses.asdict(result.mutant)
        row.update(status=result.status, seconds=round(result.seconds, 2),
                   detail=result.detail)
        rows.append(row)
    path.write_text(json.dumps(
        {"counts": summary.counts, "score": summary.score, "results": rows},
        ensure_ascii=False, indent=2), encoding="utf-8")


def _raise_interrupt(signal_number: int, frame: object) -> None:
    """SIGTERM を C-c と同じに扱い、写しの削除まで進める。"""
    raise KeyboardInterrupt


def main(argv: list[str], project: Path = PROJECT_ROOT) -> int:
    """コマンド行 ARGV を PROJECT で実行し、終了コードを返す。"""
    try:
        options = _parse_arguments(argv)
        if options.project:
            project = Path(options.project)
        mutants = collect_mutants(project, options)
        exclusions = read_exclusions(
            Path(options.exclusions) if options.exclusions
            else project / DEFAULT_EXCLUSIONS)
        if options.list:
            for mutant in mutants:
                mark = " (excluded)" if mutant.mutant_id in exclusions else ""
                print(f"{mutant.file}:{mutant.line}: {mutant.mutant_id}"
                      f"{mark}")
            print(f"{len(mutants)} mutant(s)")
            return 0
        if not options.tests:
            raise UsageError("--tests is required")
        if not mutants:
            raise UsageError("no mutant in the selected code")
        for feature in options.load or []:
            if not FEATURE_NAME.match(feature):
                raise UsageError(f"not a feature name: {feature!r}")
        runner = Runner(os.environ.get("EMACS", "emacs"), options.tests,
                        options.load or default_features(project))
        before = hash_project_files(project)
        results = run_mutants(project, mutants, runner, options.jobs,
                              options.timeout_factor, options.timeout_extra,
                              exclusions)
    except UsageError as error:
        print(f"mutation-test: {error}", file=sys.stderr)
        return 2
    summary = summarize(results)
    _print_results(results, summary)
    if options.report:
        _write_report(Path(options.report), results, summary)
    if before != hash_project_files(project):
        print("mutation-test: a file of the project changed during the run",
              file=sys.stderr)
        return 3
    return 1 if summary.counts["survived"] else 0


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, _raise_interrupt)
    sys.exit(main(sys.argv[1:]))
