# テスト設計と機能的等価性の評価方針

[English](./testing-and-equivalence.md) | 日本語

本ドキュメントは、`elpreload` におけるテスト戦略、導入前（OFF）と導入後（ON）の機能的等価性をどのように定義・担保・検証しているか、および Windows 実機評価スクリプトの非汚染設計を定める。


## 機能的等価性の保証モデル

### 数学的一般証明の限界と機能的等価性の定義

Emacs Lisp はチューリング完全かつ動的評価（`eval`・`load`・動的束縛・トップレベル副作用）を持つため、任意のユーザ設定に対して「`elpreload` 導入前後で起動完了後の内部状態が完全に同型である」ことを一般的に証明・判定することは、ライスの定理により理論上不可能である。

`elpreload` が設計・検証で担保する対象は__機能的等価性__（起動時間とディスク読込回数以外の観測可能な機能状態——全定義済み関数・コマンド・マクロ・グローバルマイナーモード・変数・キーマップ・フック集合・`features`・`load-history`・`load-path`——が導入前と一致し、実行時処理速度が類型 D の範囲で一致すること）である。仕様上やむを得ず厳密な同型性が破れ得る箇所をすべて 6 類型に分類し、各類型に対して仕様上の防御機構と自動検出手段を設けている。


### 遅延サンク実行モデル（Lazy-Thunk Bundling）による根本解決

`elpreload` v2 フォーマットでは、`preload.elc` を 1 回のディスク読込でメモリへ展開しつつ、各モジュールのトップレベル評価は __`(elpreload-boot)` 時点では実行せず__、元の `init.el` 中の `require`・`load`・C レベル `autoload` 呼び出し点へ到達した瞬間にメモリ内サンクとして実行する（Lazy-Thunk Bundling）。

- __単一ディスク読込の維持__: 全モジュールのコンパイル済みトップレベル形式は単一の `preload.elc` に集約され、起動時のディスク読込は 1 回のみ。`#1=` 循環参照ラベルを含むモジュールはトップレベル S 式単位に分割登録（`elpreload--rf` / `elpreload--rf-done`）し、`#$` トークンを含むモジュールだけ、読込直前に `load-file-name` を設定して厳密再現する。
- __呼び出し点での完全同順実行__: `(elpreload-boot)` から `after-init-hook` の終了までだけ、`require` / `load` の `:around` アドバイス（depth `-50`）および `.elc` 限定の `file-name-handler-alist`（C レベル `Fautoload_do_load` 捕捉、`.el` ソースの `file-truename` 等には不干渉）でメモリから供給する。収集も同じ区間で行う。`emacs-startup-hook` でアドバイス・ハンドラ・サンク表を解放する。
- __未実行分岐の安全性__: 条件分岐（`when` 等）で次回起動時に要求されなかったモジュールは評価されず、起動完了後にメモリから破棄される。


### 等価性が破れ得る類型（評価順序・実行環境）

1. __類型 A: `init.el` 途中変数へのロード時依存（`ddskk` の `skk-user-directory`・`treemacs-follow-mode` 等）__
   - 従来の課題: 一括先行評価方式では `(elpreload-boot)` より後で `setq` / `:custom` する変数をロード時に参照するライブラリで初期値がずれる。
   - 仕様上の担保: __Lazy-Thunk Bundling により、例外リスト不要で本質的に解消済み__。各ライブラリは元の `require` / `load` / `autoload` 呼び出し点で初めて評価されるため、手前の `setq` や `leaf` / `use-package` の `:custom` がそのまま反映される。
   - 残余境界: なし（通常の `require` / `load` / `autoload` 経由のロードは Vanilla と同一タイミングで評価される）。
2. __類型 B: 同一 depth フック・アドバイス・レジストリの登録順序__
   - 従来の課題: 一括先行評価ではバンドル側フックが `init.el` 側フックより先に登録され、同一 depth の実行順が入れ替わり得る。
   - 仕様上の担保: __Lazy-Thunk Bundling により、フック・`auto-mode-alist`・`after-load-alist` の登録順序も Vanilla と一致する__。診断エンジンはメンバー集合の増減（厳格 NG）と同一集合内の順序差（advisory、`-StrictHookOrder` で厳格 NG 化可能）の双方を監視する。
   - 残余境界: なし（評価順序が保存されるため、同一設定では順序差も 0 件となる）。
3. __類型 C: 実行コンテキスト分岐（GUI / TTY・OS）__
   - 論理的原因: GUI 起動時に収集した `preload.elc` を TTY（`emacs -nw`）や別 OS（共有ホーム等）で読み込むと、対象ファイル群やプラットフォーム固有バイナリが異なり得る。
   - 仕様上の担保: `manifest.eld` と `preload.elc` 先頭に実行コンテキスト `(system-type gui|tty)` を埋め込み、不一致時はモジュールを 1 つも登録する前に `elpreload-context-mismatch-error` で非破壊フォールバックする（`.broken` 退避・`state.eld` / `manifest.eld` 上書き・誤トレースを行わず通常起動へ移行）。
   - 残余境界: 環境変数などユーザ固有の任意分岐で追加ライブラリが増えた場合、未同梱分は通常どおりディスクからロードされ、不要な同梱分は評価されない。完全切替が必要な場合は `elpreload-bypass-predicate` で明示指定する。


### 等価性が破れ得る類型（性能・コンパイル版・常駐フック）

4. __類型 D: Native Compilation（`.eln`）との実行時性能差__
   - 論理的原因: 結合済み `preload.elc` は JIT Native Compilation 暴走防止のため `comp--no-native-compile` で保護されており、バイトコード実行となる。
   - 仕様上の担保: `.eln` 速度を優先したい計算負荷の高いパッケージは `elpreload-exclude-features` で除外できる。`elpreload-diag-runtime-bench` と native / bytecode 関数数計測で性能比を定量監査する。
   - 残余境界: バンドル化した純 Emacs Lisp の重い計算処理は `.eln` 比で差が出得る。
5. __類型 E: 旧バージョン Emacs の `.elc` と現行 Emacs 再コンパイル間のマクロ展開差__
   - 論理的原因: 元環境に残る旧 Emacs 生成 `.elc` と、現行 Emacs で `.el` から生成したキャッシュ間で標準マクロ展開が異なる場合がある。
   - 仕様上の担保: 現行 Emacs での再コンパイル結果が正当な挙動であり、`elpreload-diag-find-old-elcs`（各 `.elc` の先頭 8 バイトのみ読込）で元環境側の旧 `.elc` を一覧検出し原因を切り分ける。
   - 残余境界: 元環境側を現行 Emacs で再バイトコンパイルすれば一致する。
6. __類型 F: 起動後の更新検知フック常駐__
   - 論理的原因: 自動追従のため既定では `package.el` / `el-get` へのアドバイス（`retrace` 予約）と `after-save-hook` が起動後も残る（直接 `load` 短絡アドバイスは `emacs-startup-hook` と `after-init-time` で二重解除され起動後ゼロ。advice の付け外しは `elpreload--call-without-native-comp-loading` の中で行い、Emacs 29 を含めて暗黙の `comp` ロード・`.eln` 生成を抑止している）。
   - 仕様上の担保: `elpreload-hook-package-managers` と `elpreload-watch-after-save` をともに `nil` へ設定すれば起動後の常駐フックを厳密にゼロにできる。
   - 残余境界: 完全ゼロ常駐を選ぶ場合は設定変更後に `M-x elpreload-rebuild-on-next-boot` を手動実行して運用する。


## 全 `obarray` 観測等価性の評価設計

### 比較レイヤと `O(N)` 比較アルゴリズム

`elpreload-diag.el` は、代表的な監視項目（`features`・`auto-mode-alist`・`interpreter-mode-alist`・主要フック・マイナーモード・主要変数・キーバインド・アドバイス・`find-function-library`・`file-name-handler-alist` 長・`load-path`・`*Warnings*`・ランタイムベンチマーク）に加え、`obarray` 全体を 1 パス走査する総当たり比較を行う。

| セクション                   | 比較対象                                          | 判定基準                               |
|------------------------------|---------------------------------------------------|----------------------------------------|
| `obarray-fbound`             | 全 `fboundp` シンボル（`elpreload-*` 除く）       | 集合完全一致（欠落・余剰とも NG）      |
| `obarray-global-minor-modes` | `global-minor-modes` 全要素                       | 集合完全一致（登録順差は許容）         |
| `obarray-hooks`              | 全 `*-hook` / `*-functions`（`elpreload-*` 除く） | 集合一致（順序差は advisory / 厳格可） |
| `obarray-keymaps`            | 全 `*-map` キーマップ                             | 件数＋SHA-1 ダイジェスト一致           |
| `obarray-vars`               | ホワイトリスト外の全 `default-boundp` 変数        | 正規化文字列表現の完全一致             |

大規模環境（数万シンボル）でも高速に完了するよう、集合差（`elpreload-diag--set-diff`）および連想リスト比較（`elpreload-diag--diff-alist` / `elpreload-diag--diff-hooks`）はすべてハッシュテーブルによる `O(N)` アルゴリズムで実装している。


### 値の正規化・登録順非依存レジストリ・ホワイトリストの透明性

- __値の有界・決定的正規化__: `elpreload-diag--canonicalize-obarray-val` と `elpreload-diag--keymap-digest` は循環構造や巨大データで停止しないよう深さ 5・要素数 64 の上限を設け、セッション固有オブジェクト（バッファ・タイマー・ハッシュテーブル等）・uninterned gensym・無名関数（`<interpreted-function>`・`<bytecode>`・Native Comp の `anonymous_lambda` を統一的に `<fn>` へ正規化）を決定的な型タグへ変換する。純 ASCII の unibyte 文字列は multibyte と同値に扱い、非 ASCII raw byte のみ SHA-1 ダイジェスト化する。
- __登録順非依存レジストリ（集合＋値で厳格一致）__: `abbrev-table-name-list`・`minor-mode-list`・`minor-mode-alist`・`minor-mode-map-alist` の 4 変数はホワイトリストで除外せず、各要素を正規化後にソートして集合と値の完全一致を検証する。旧フックエイリアス（`*-hooks`）もフック集合として検証する。
- __ローダ／マクロ展開基盤機能の回避（非破壊 advisory）__: Lazy-Thunk 化および `.el` の事前バイトコンパイルにより、`.el.gz` 展開（`jka-compr`）・ディスク `.elc` の JIT Native Comp（`comp` / `comp-run` 等）・未コンパイル `.el` 向けコンパイル時マクロライブラリ（`derived` / `easy-mmode` / `inline`）が起動中に不要となった場合、オンデマンド `autoload` は維持されたまま起動負荷が減るため、破壊的差分ではなく `loader-infra-avoided` advisory として報告する。
- __明示ホワイトリスト（`elpreload-diag-obarray-ignore-var-regexps`）__: 起動時刻・PID・GC と記憶域の統計（`*-consed` / `pure-bytes-used` / `undo-tree-gc-flag`）・ローダ内部状態（`load-history` / `early-init-file` 等）・タイマー・マクロ展開/メモ化カウンタ（`gensym-counter` / `pcase--memoize` / `cl--labels-convert-cache` / `cl--generic-combined-method-memoization` / `redisplay--mode-lines-cause`）・シンボル表そのもの（`obarray`。Emacs 29 ではベクタで、格納順が導入と無関係に変わる。シンボルは各セクションで比較済み）・遅延キャッシュ（`char-code-property-alist`）・`defgroup` 登録順リスト（`custom-current-group-alist`）・メニュー内部連番（`easy-menu-item-count`）・コンパイラ/圧縮ローダ内部状態のみに限定し、ソースコード上で定数として公開して監査可能としている。
- __PowerShell 互換 JSON 出力__: `auto-mode-alist` や `:bound-vars` のように重複キーや大文字小文字衝突（Windows PowerShell `ConvertFrom-Json` で例外になる）を含み得る alist は、自動的に `[{"key": "...", "value": ...}]` 配列形式で出力する。


## 多層テストアーキテクチャ

`make check` は厳格バイトコンパイル（`byte-compile-error-on-warn t`、警告 0 件）の後に以下の 4 つの ERT スイートを自動実行する。

| スイート                             | 件数 | 主な検証対象                                                              |
|--------------------------------------|------|---------------------------------------------------------------------------|
| `test/elpreload-test.el`             | 139  | 純粋ロジック・遅延サンク/相互 `require`/C autoload/`#1=` 分割・最適化検証 |
| `test/elpreload-dotfiles-test.el`    | 2    | 実設定の複製でのドロップイン起動・既存ファイルの SHA-256 原状復帰         |
| `test/elpreload-equivalence-test.el` | 9    | 実設定の複製での全 `obarray` 等価性・類型 A 自動保存・正規化              |
| `test/elpreload-scale-test.el`       | 20   | 100 拡張 `use-package`/`leaf`・全工程計測・非汚染・評価スクリプト         |

GNU Emacs 29.3・30.2・31.1（いずれもネイティブコンパイル有効、Linux）で全件が成功することを確認している。
実設定の複製を使うテストは、環境変数 `ELPRELOAD_TEST_DOTFILES` が指すディレクトリを読み取り専用で使い、一時ディレクトリへ複製してから実行する。ディレクトリがない環境では skip される。


実設定を使うテストは、`test/elpreload-fixture.el` で作業用の複製を作る。`mylisps/` にある導入済みの `elpreload*` は複製から除く。評価対象より先に読み込まれるのを防ぐためである。


### 単体・異常系テスト（`test/elpreload-test.el`）

- 結合意味論: `lexical-binding: t` / `nil` 混在、クロージャ・動的束縛、`#1=` 循環構造、マルチバイト docstring、`byte-compile-dynamic-docstrings: t` ファイルローカル変数の強制抑止、`.el.gz` 圧縮ソース、非 ASCII 日本語パス（`utf-8-emacs` エンコード）。
- `load-history` と短絡境界: 最終モジュールの `current-load-list` 漏洩防止（`symbol-file` が `preload.elc` ではなく元ファイルを指すこと）、`nosuffix=t` 時の非短絡、symlink 経由の `after-save-hook` 検知、symlink 化された `preload.elc` の拒否。
- 設定変更追従と復旧: `init.el` / `custom-file` 変更時の自動再トレース（削除パッケージのゴースト読込防止）、`elpreload-rebuild-on-next-boot`、`package-alist` 変更時の `retrace` 遷移とリトライ回数保持、シンボリックリンク先実体 `.el` / `init.el` 更新の自動検知・重複排除・リンク切れ保護、GUI / TTY コンテキスト不一致の非破壊フォールバック、破損 `preload.elc` 隔離、異ホスト `build.lock` 保護、`building` / 生存ロック中の `elpreload-clean` 拒否。


### 大規模 `use-package` / `leaf` 構成と反例・原状復帰テスト

- __100 拡張 `use-package` + `leaf` 混在テスト（`test/elpreload-scale-test.el`）__: 即時ロード（`:demand t` / `:require t` + ダイアモンド依存 + `.el` / `.elc` / `.el.gz` 混在）、遅延ロード（`:defer t` + `:commands`）、`:bind` / `:hook` / `:custom`、`:after` チェーン（即時・遅延の双方）、`:init` / `:config` を 100 拡張で生成し、OFF 対 ON で全 `obarray` `diffs=0`、起動後の遅延ロード結果一致、ディスク読込の削減（OFF の 3 分の 1 未満。作者の環境では 95 回 → 13 回）、および PowerShell 互換 JSON（大文字小文字重複キー 0 件）を検証する。
- __類型 A 自動保存テスト（`test/elpreload-equivalence-test.el`）__: `init.el` 後半の `setq` に依存する `require` モジュールおよび C レベル `autoload` モジュールの双方に対し、除外指定なしで OFF 対 ON の全 `obarray` `diffs=0` / `advisories=0` となることを自動検証する。
- __ビット単位アンインストール原状復帰テスト（`test/elpreload-dotfiles-test.el`）__: 導入前に `.emacs.d/` 配下の全既存ファイルの SHA-256 指紋を採取し（迷子ファイル 1 件で不一致になる自己検査付き）、ドロップイン導入 → ビルド → 高速起動 → 3 行削除＋`elpreload-clean`＋空 `elpreload/` 削除の後に既存ファイル全件の SHA-256 完全一致と `elpreload/` 不在を確認する。


### 変異テスト（Mutation Testing）

`scripts/mutation-test.py` が、ソースを 1 か所ずつ書き換えた変異体を一時ディレクトリの複製に作り、選んだ ERT テストが失敗するか（検出）を調べる。プロジェクトのファイルは読むだけで、実行の前後でハッシュを比較する。Python 3.12 と POSIX を要し、Windows では動かない。

```sh
# 変異体の一覧（実行しない）
python3 scripts/mutation-test.py --file elpreload.el --list
# 変更した行だけを、単体テストで検査する
python3 scripts/mutation-test.py --file elpreload.el --diff OLD/elpreload.el \
    --load elpreload-test --tests 'elpreload-test-' --jobs 8
```

- `--defun`・`--lines`・`--diff` で対象を絞る。`--tests` は Emacs の正規表現で指定する（選択肢は `\|`）。
- 等価な変異体とログ出力だけの変異体は、理由を付けて `test/mutation-exclusions.txt` に記録する。
- `elpreload-clean` のようにファイルを削除する処理を変異させるため、作業用の `HOME` と `TMPDIR` を持つ隔離環境（コンテナなど）の中で実行する。
- 対象は判定・変換・状態遷移のロジックである。ロジックを変更したときは変更行を対象に生存 0 を確認する。
- ファイル全体（`elpreload.el`・`elpreload-build.el`）を単体テスト（139 件）で実行した結果は、変異体 2,232 体のうち、検出 2,011、時間切れ 29、生存 0、エラー 2、除外 190 である（`--jobs 8` で約 35 分）。エラー 2 体は、`defgroup` のリテラルと `elpreload--exec-thunk` の `let` を除く変異で、テストが実行されず、検出に数えない。
- 除外 190 体は、`test/mutation-exclusions.txt` に理由を付けて記録している。内訳は、等価な変異（ハッシュ表の初期サイズ・`ignore-errors` が吸収する削除・`print-length` が t でも nil と同じ動作・同じ検査を呼び出し先が繰り返すもの）、Windows のドライブ文字のパスだけが通る分岐、診断だけが読む値である。
- 等価性・スケール・dotfiles のテストを含めて再実行しても、単体テストが生存させた変異体の追加の検出は 3% 程度だった（1,213 体のうち約 34 体）。変異テストは、単体テストだけで行う。
- ホスト・Emacs の版・PowerShell に依存するコード（Windows の分岐、`system-type` による大文字小文字の変換）は、POSIX のテスト環境で再現できない。変異テストの対象に含めず、除外に記録している。


## Windows 実機評価スクリプトの設計と非汚染保証

### 真の対照実験と `%TEMP%` 完全隔離アーキテクチャ

`scripts/eval-windows.ps1` と外部依存ゼロの軽量プローブ `scripts/eval-probe.el` は、ユーザの本番 `init.el` を __1 文字も編集せず__ に「Control（`elpreload` を読み込まず、起動しない）」対「Treatment（`-ElpreloadDir` の `elpreload` を起動する）」の厳密対照実験を行う。生成ファイルはすべて `%TEMP%\elpreload-eval-<日時>\` 配下へ隔離する。


### `init.el` の複製の作り方

`init.el` の複製は次のように作る。改行は LF にそろえる。

- 共通: `(require 'elpreload)` と、2 つ目以降の `(elpreload-boot)` を `(ignore)` に置き換える。行を削除しないため、他の式の中にあっても括弧の対応が保たれる。
- 挿入位置: 既存の最初の `(elpreload-boot)`、なければ `(package-initialize)` の直後、それもなければ先頭とする。両群とも同じ位置に挿入する。
- Control: 評価対象のディレクトリの `load-path` への追加だけを挿入する。`load-path` を写した変数が両群で一致する。
- Treatment: `load-path` への追加・`require`・起動を挿入する。
- 準備の段階で `elpreload-boot` が呼ばれなかった場合は、中断する。


### Linux での確認と隔離の方式

Linux 上でスクリプトの流れを確認するときは、`bash scripts/setup-pwsh.sh` で PowerShell 7.7.0（x86_64、ハッシュ固定）を `/tmp/elpreload_pwsh` に展開して実行する。展開先は `ELPRELOAD_PWSH_DIR` で変えられる。Windows PowerShell 5.1、`taskkill`、GUI フレームの挙動は再現しない。

- __軽量オーバーレイ方式（コピー不要・本番無変更）__: `%TEMP%` 配下に `overlay-vanilla/` と `overlay-bundled/`（各 3 ファイル: `early-init.el`・`init.el` のラッパーと、`init-vanilla.el` / `init-bundled.el`）を生成し、先頭で `user-emacs-directory` を元のユーザ環境へ自動復帰させることで、本番の `elpa/` や `mylisps/` を読み取り専用でそのまま参照する。
- __ネイティブコードの扱い__: 隔離先の `eln-cache` を `native-comp-eln-load-path` の先頭（新しいコンパイルの書込先）に置き、本番の `eln-cache` を 2 番目の検索先に加える。これにより Control は通常の起動と同じ `.eln` を使い、Treatment はバンドル内のモジュールをバイトコードで実行する（類型 D の差がそのまま計測に現れる）。
- __バンドル・ランタイム状態の完全隔離__: `ELPRELOAD_DIR=%TEMP%\...\elpreload` と `ELPRELOAD_EVAL_STATE_DIR=%TEMP%\...\emacs-state`（`auto-save-list`・`recentf`・`savehist`・`saveplace`・`bookmarks`・`tramp`）へ全書込先をリダイレクトし、終了時は `(let ((kill-emacs-hook nil)) (kill-emacs 0))` で本番履歴の上書きを抑止する。`kill-emacs-hook` を走らせないため、評価プロセスが取得した desktop のロックは終了前に解放する。先頭に追加する場合は、元の `init.el` の 1 行目の `lexical-binding` cookie を保ち、その次の行に挿入する。
- __残る書込の可能性__: `user-init-file` を本番の `init.el` に合わせるため、計測中に Customize の保存などが実行されると、本番の `init.el` または `custom-file` へ書き込まれる。通常の起動処理では実行されない。
- __ゼロ依存プローブによる対称性保証__: `eval-probe.el` はトップレベル `require` がゼロであり、Control 純粋計測ランでは `elpreload` も `elpreload-diag` も 1 バイトもロードされない。詳細比較ランでも起動完了・フック解除後に初めて `elpreload-diag` をロードするため、`obarray` が両群で完全対称になる。
- __導入済みの `init.el` の検証__: `elpreload-test-eval-script-existing-setup` は、`unless` で囲んだ記述と CRLF の改行で評価スクリプトを実行する。
- __PowerShell を使うテスト__: `elpreload-test-eval-script-existing-setup`・`elpreload-test-eval-script-argument-errors`（`-DisableLines`・`-ProbeChars` の不正な値）・`elpreload-test-find-slow-draw-names-the-slow-form`（疑似端末で GUI の起動を代用し、`script` コマンドも要る）の 3 件は、PowerShell 7（`pwsh` か `/tmp/elpreload_pwsh/pwsh`）がない環境では省略する。
- __非汚染と全工程計測の自動証明__: `test/elpreload-scale-test.el` の `elpreload-test-controlled-vanilla-vs-bundled-full-phases` にて、未導入 `init.el`（0 行＋シンボリックリンク `mylisps/`＋`recentf-mode` / `savehist-mode`）に対して Control 対 Treatment の全 `obarray` `diffs=0`、Control での `elpreload.loaded=false`、各フェーズの計測、`require`＋`load` 排他/包括時間、および元 `.emacs.d/` の 0 バイト非汚染を自動検証している。


### 起動全工程タイムラインと `load` / `require` 完全プロファイル

`after-init-hook` の終了から `emacs-startup-hook` の開始までは、`command-line-1` の開始と終了で分けて表に出す。この区間で読み込んだファイル名と `package-quickstart.el` の有無も `report.md` に出力する。`command-line-1` 以降の区間は、経過時間と CPU 時間、起動時のエコー領域メッセージの時間、画面の再描画（回数と最初に起きた段階）、詳細実行の CPU プロファイルも出力する。再描画の回数は、`pre-redisplay-function` の呼び出し（再描画 1 回につき 1 回）で数える。CPU 時間（`get-internal-run-time`）は、システムのタイマーの刻み（Windows では約 15.6 ms）で進むため、数十 ms の区間では意味を持たない。

描画が遅い式は `scripts/find-slow-draw.ps1`（実体は `eval-windows.ps1 -FindSlowDraw`）で探す。プローブの環境変数 `ELPRELOAD_EVAL_MAX_FORMS` が `init.el` の先頭から実行する式の数を指定する（`elpreload-probe--keep-forms` が、残りの式を削除する）。0 は `early-init.el` だけの測定になる。`-DisableLines` は、評価スクリプトが `init.el` の複製の指定行の先頭に `;; ` を付ける。付ける前に、`elpreload-probe-check-disable-lines`（バッチ）が、行の存在・コードを含むこと・文字列の途中でないこと・付けたあとに全体を `read` できること（括弧の対応）を検査し、満たさなければ計測の前に止める。`-ProbeChars` は、プローブの環境変数 `ELPRELOAD_EVAL_PROBE_CHARS` で、`after-init-hook`（優先度 99。`init.el` の通常のフックのあと、最初の再描画の前）に、`internal-char-font` で文字のフォントを検索し、時間とファミリを JSON の `char-lookups` に記録する。グラフィックの表示がないと、記録しない。打ち切った場合は、起動画面の表示で経路が変わらないように、プローブが `inhibit-startup-screen` を設定する。探索は、先頭 0 個と全部の測定から始め、増加分の半分を超える最小の式の数を二分探索で求める。

総起動時間（実経過時間）へのプロファイル負荷混入を防ぐため、計測を 5 段階へ分離し、起動開始から終了までの全工程を `report.md` へ出力する。

1. __準備（Step 1）__: `overlay-bundled` で `%TEMP%` 隔離先に `preload.elc` を同期ビルドし、元環境の旧 Emacs `.elc` を検出する。
2. __純粋起動計測 Control（Step 2）__: `overlay-vanilla`（`elpreload` 未ロード・プロファイラ無効）で `Runs` 回の総起動時間（実経過時間）・`init-time`・10 の起動フェーズ（プロセス起動→`early-init.el`→GUI フレーム/パッケージ初期化→`init.el`→`after-init-hook`→`command-line-1` まで（警告・`*scratch*`）→`command-line-1`（うち起動時のエコー領域メッセージ）→`emacs-startup-hook` まで→`emacs-startup-hook`→`window-setup-hook`）と終了オーバーヘッドを計測する。`init.el` の開始時刻は、フレーム生成の後、`init.el` の評価の直前に記録する。測定対象の `init.el` がエラーで中断した場合は、評価を失敗として止める。
3. __純粋起動計測 Treatment（Step 3）__: `overlay-bundled`（`elpreload` ON）で同条件の各フェーズ（`init.el` 内の `preload.elc` 読込時間内訳含む）を計測する。
4. __詳細プロファイル＋全 `obarray` 採取（Step 4）__: 専用ラン 1 回ずつで `early-init.el` 開始前から `load` と `require`（包括 `total-ms`・正味 `self-ms`）および `after-load-functions`（C 内部ネスト読込含む真の総ディスク読込数）を計測し、全 `obarray` スナップショットと `runtime-bench` を採取する。
5. __等価性判定とレポート生成（Step 5）__: 前回の `diff.json` を削除してから `elpreload-diag-compare-cli` で Vanilla 対 Bundled ON を比較し（終了コード 0・1 以外は失敗）、全工程内訳表・カテゴリ別表・遅い `load`/`require` Top 20・等価性判定を `report.md` / `summary.json` / `diff.json` へ出力する。
