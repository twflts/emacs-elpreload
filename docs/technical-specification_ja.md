# `elpreload` 技術仕様書

[English](./technical-specification.md) | 日本語


## 概要

`elpreload` は、Emacs 起動時に読み込まれる多数の Emacs Lisp ファイルを単一のバイトコンパイル済みファイル（`preload.elc`）へ集約し、特に Windows 環境におけるファイルオープン回数と `load-path` 探索負荷を削減するパッケージである。
パッケージディレクトリや既存の `.el`・`.elc` を変更せず、`init.el` への 3 行の追加で導入でき、その 3 行を削除すれば次回から元の通常起動へ戻る非侵襲ドロップイン構成を採用する。
結合・実行方式には **Lazy-Thunk Bundling（フォーマット版 2）** を採用し、単一ディスク読込と Vanilla 同一の評価順序・機能的等価性を両立する。


## 範囲

### 対象

- 対応 Emacs: GNU Emacs 29.1 以上（依存パッケージなし、Emacs 標準ライブラリのみ）
- 対象設定構成: `package.el`・`leaf`・`use-package`・`el-get`・`auto-compile`・ユーザ独自ライブラリ（直接 `load` を含む）
- 公式 `package-quickstart` との併用: autoloads 集約は `early-init.el` の `(setq package-quickstart t)` に委ね、`elpreload` は起動中に実評価されるライブラリ本体を集約する
- 対象機能: 起動ロード収集、個別キャッシュ経由の非同期／同期ビルド、遅延サンクによる高速起動、設定変更・保存・パッケージ更新への自動追従、異常系フォールバック、診断・等価性検証ツール


### 対象外

- C 層のメモリヒープダンプ（`dump-emacs-portable` / `.pdmp`）の生成・管理
- `early-init.el` からの `(elpreload-boot)` 呼び出し（GUI フレーム未生成および `package-activate-all` 以前の順序逆転を防ぐため）
- 動的モジュール（`.dll`・`.so`・`.dylib`）および Native Compilation 成果物（`.eln`）の単一ファイル埋め込み
- 起動後に初めて遅延ロードされるパッケージ（`:defer`・未使用 `autoload`）の事前評価
- ネットワーク通信およびクラウド同期（すべての処理はローカルファイルシステム上で完結する）


## アーキテクチャとモジュール構成

### ファイル構成と責務分離

起動時のファイルオープン数を最小化するため、パッケージを以下の 3 ファイルへ分離し、起動パスでは `elpreload.el` のみを読み込む。

- `elpreload.el`: 起動エントリポイント（`elpreload-boot`）、状態・定数・エラー型の単一正本、遅延サンク実行エンジン、起動中限定ディスパッチ、起動ロードの記録（`elpreload--start-trace`）、`watch-dirs` の判定、`elpreload-rebuild-on-next-boot`・`elpreload-status`、および他 2 ファイルへの `autoload` 定義
- `elpreload-build.el`: 収集結果からの `manifest.eld` の生成、バッチサブプロセスによる個別バイトコンパイルキャッシュ管理、`preload.elc` 生成、ロック制御、鮮度検証、`elpreload-rebuild`・`elpreload-clean`（必要時のみ `autoload`）
- `elpreload-diag.el`: バンドル検査、起動ロードプロファイラ、ランタイムベンチマーク、全 `obarray` スナップショット採取・保存・差分比較（診断コマンド実行時のみ `autoload`）

起動中に読み込むライブラリは `elpreload.el`（または `.elc`）と `preload.elc` の 2 ファイルである。ほかに `state.eld` を読み、設定ファイル（最大 8 件）を `stat` する。`elpreload-build.el` は、収集の完了時・`stale` の再ビルド・`idle-strict` の検証など、起動の完了後に必要になった時点で読み込む。
収集の開始時にも `elpreload-build.el` を読み込まない。読み込むと、その依存（`bytecomp`・`cl-lib`・`regexp-opt`）が収集の対象から外れ、収集中の環境も通常起動と異なるためである。


### 全体動作フロー

```mermaid
flowchart TD
    A["init.el で (elpreload-boot) 呼出"] --> B{"バイパス指定・設定変更・<br/>retrace・preload.elc 不在?"}
    B -- "いいえ（VALID / STALE）" --> C["preload.elc を 1 回 load<br/>（全モジュールのサンクをメモリ登録）"]
    C --> D["起動中限定の require / load アドバイス＋<br/>.elc 限定ハンドラを装着"]
    D --> E["元の呼出点でメモリ内評価<br/>（after-init-hook 終了まで継続）"]
    E --> F["emacs-startup-hook でアドバイス・<br/>ハンドラ・サンク表を完全解放"]
    B -- "はい（通常起動＋収集）" --> G["after-load-functions で<br/>after-init-hook 終了までのロード完了順を記録"]
    G --> H["emacs-startup-hook で<br/>manifest.eld を原子保存"]
    H --> I["バッチ Emacs で個別キャッシュ更新と<br/>単一 preload.elc を原子生成"]
```


### 呼び出し位置と収集区間の不変条件

`(elpreload-boot)` の呼び出し位置は `init.el` 内（OS・文字コード設定およびパッケージ初期化の直後、重いパッケージ設定の前）とする。
収集（`after-load-functions` 登録）は `(elpreload-boot)` 呼び出し時点で開始し、`after-init-hook` の最後（depth `100`）で記録を止める。`manifest.eld` の保存とビルドの開始は `emacs-startup-hook` で行う。
次回の高速起動でメモリから供給する区間も、`(elpreload-boot)` から `after-init-hook` の終了までである。収集区間とディスパッチ区間を一致させることで、供給されないモジュールをバンドルに入れない。呼び出し点より前の環境初期化や `package-quickstart` との順序逆転も構造的に発生しない。
ディスパッチを `emacs-startup-hook` まで延ばす案は採らなかった。コマンドライン引数のファイルを開く処理まで対象が広がり、起動ごとにバンドルの内容が変わるためである。


## フォーマット版 2（Lazy-Thunk Bundling）と `preload.elc` 構造

### `preload.elc` のバイナリ・トップレベル構造

`preload.elc` は Emacs の C 実装バイトコードローダが直接読み込める標準 `.elc` 形式とし、unibyte バッファから `no-conversion` で書き出す。
ファイル先頭から以下の順に構成する。

1. **`.elc` バイナリヘッダ**: 先頭キャッシュ `.elc` から抽出した `;ELC<major-ver>\0\0\0\n` および先頭コメント行。
2. **バージョン・フォーマット検証**: `elpreload-format-version`（整数 `2`）と `emacs-version` の完全一致を確認し、不一致なら `elpreload-incompatible-error` を送出する。
3. **実行コンテキスト検証**: トレース時の `(system-type gui|tty)` と現在の `(elpreload--current-context)` を照合し、不一致ならモジュールを 1 件も登録せずに `elpreload-context-mismatch-error` を送出する。
4. **Native Compilation ガード**: `comp--no-native-compile` ハッシュテーブルへ `load-file-name` を登録し、結合済み `preload.elc` に対する JIT Native Compilation の暴走を防ぐ。
5. **レジストリ初期化**: `(elpreload--init-registry <manifest-hash> <module-count>)` を呼び出し、5 つのインメモリハッシュテーブル（`elpreload--loaded-files`・`elpreload--feature-thunks`・`elpreload--path-thunks`・`elpreload--sans-thunks`・`elpreload--basename-thunks`）を確保する。
6. **C レベル `autoload` ハンドラ正規表現**: バンドル対象の `.elc` パス集合から事前生成した `regexp-opt` パターンを `elpreload--handler-regexp` へ設定する。
7. **モジュール単位のサンク登録ブロック**: 対象モジュールごとに、コンパイル済みトップレベル式をクォートデータとして登録する（`#$` を含むモジュールだけ、直前で `load-file-name` を設定する。次節）。`(elpreload-boot)` 時点ではモジュール本体を評価しない。


### `#1=` 循環参照ラベルと `#$` リーダトークンの処理

バイトコンパイル済み `.elc` には、トップレベル式ごとの循環参照ラベル（`#1=` / `#1#`）と、読込ファイルパスへ展開される `#$` トークンが含まれる。

- **`#$` の厳密解決**: 本体バイト列に `#$` トークンを含むモジュールに限り、登録直前に `(setq load-file-name <loaded> load-true-file-name <true-loaded>)` を出力する。Emacs リーダはクォート式内部の `#$` も読込時の `load-file-name` へ展開するため、各モジュールの元パスが正確に埋め込まれる（`#$` を含まないモジュールでは `setq` を省略する）。
- **`#1=` 循環参照の分離**: 本体バイト列で `#[0-9]+=` を含むトップレベル S 式が 1 個以下のモジュールは名前空間衝突が起きないため `(elpreload--reg ... '( <body...> ))` で一括登録する（トップレベル式 0 件の空モジュールは `(elpreload--reg ... nil t)` で登録する）。`#[0-9]+=` を含むトップレベル S 式が 2 個以上のモジュールのみ `elpreload-build--split-top-level-forms` で分割し、`(elpreload--reg ... nil)` の後ろに各 S 式を `(elpreload--rf '<slice>)` として独立したトップレベル読込単位で出力し、末尾に `(elpreload--rf-done)` を置く。これにより、複数トップレベル式が同じ `#1=` 番号を再利用してもリーダの名前空間が衝突しない。


### メモリ内サンク構造と起動中限定ディスパッチ

各モジュールのサンクレコードは 5 要素ベクタ `[loaded true-loaded lexical-p forms executed-p]` で表現し、`elpreload--exec-thunk` が以下の順序で評価する。

1. `elpreload--in-progress` スタックで同一モジュールの再帰深度を定数 `elpreload-max-recursive-thunk-depth`（4、かつ `recursive-load-depth-limit` 以下）に制限し、`skk-vars` ↔ `skk` のような正当な相互 `require` をメモリ内で完結させつつ無限再帰を防止する。
2. `load-file-name`・`load-true-file-name`・`load-in-progress`（`t`）・`current-load-list`（`(list loaded)`）を束縛し、`forms` の各要素を `(eval form lexical-p)` で順次評価する。
3. 評価完了後に `(nreverse current-load-list)` を `load-history` へ追加し、`executed-p` を `t`、`elpreload--short-circuit-count` を加算する。
4. `elpreload--current-mem-load` を束縛して `(do-after-load-evaluation loaded)` を実行する。ユーザフックの例外は個別捕捉して `*elpreload-log*` へ記録し、正常な起動を中断させない。

起動中のディスパッチは以下の 3 経路で元の呼び出し点へ介入する。

- **`require` アドバイス（`:around`、depth `-50`）**: 既に `featurep` なら `current-load-list` へ `(require . feature)` のみ記録して即返却する。未提供なら `filename` または `elpreload--feature-thunks` を検索し、一致サンクを実行して対象 feature が提供されればディスク読込を行わない。サンクを実行しても feature が提供されない場合は、`require` と同じエラー（`Loading file ... failed to provide feature`）を送出し、同じファイルをディスクから再評価しない。
- **`load` アドバイス（`:around`、depth `-50`）**: `elpreload--lookup-thunk` が、絶対パス／`~/` 起点パスの完全一致、`nosuffix=nil` 時の拡張子除去一致、ディレクトリ区切りを含まない一意ベース名一致の順に検索する。`nosuffix`・`must-suffix` に矛盾する呼び出しは短絡せず通常の `load` へ委譲する。
- **C レベル `autoload` 捕捉（`.elc` 限定 `file-name-handler-alist`）**: C 実装の `Fautoload_do_load` は Lisp の `load` アドバイスを経由せず直接 `Fload` を呼ぶため、`elpreload--handler-regexp` に一致する `.elc` パスのみ `elpreload--autoload-file-handler` で捕捉する。`file-exists-p`・`file-readable-p`・`file-directory-p`・`file-newer-than-file-p`（`load-prefer-newer` 有効時に `.el` を新しすぎると誤判定させない）・`load` の 5 操作のみ処理し、`.el` ソースファイルの `file-truename` 等には一切干渉しない。フォールバック委譲時は `file-name-handler-alist` から自エントリを一時除外して `openp` による仮想 `fd=-1` 経由の `fdopen` 失敗を防ぐ。
- **ネイティブコンパイル済みの呼び出し元**: `.eln` の関数からの `require`・`load` はトランポリンを生成しないため（次節）、両アドバイスを経由しない。そのうち `.elc` ハンドラの正規表現に一致するパスの読込だけをメモリから供給し、それ以外はディスクから読み込む。


### 起動後クリーンアップと Native Compilation 共存

- **`after-init-hook` 継続と完全解放**: Emacs は `after-init-hook` 実行直前に `after-init-time` を設定するため、`after-init-hook` に `elpreload--mark-after-init-start`（depth `-100`）と `elpreload--mark-after-init-end`（depth `100`）を置き、同フック中のロード（`skk-preload` 等）もサンクから供給する。`emacs-startup-hook`（depth `90`）の `elpreload--remove-short-circuit` が、両アドバイス・`file-name-handler-alist` エントリ・`after-init-hook` マーカー・サンクハッシュテーブルをすべて削除・解放する（`elpreload-watch-after-save` が `nil` なら `elpreload--loaded-files` も併せて解放する）。万一フックが飛ばされた場合も、各アドバイスとハンドラ先頭で `(and after-init-time (not elpreload--in-after-init-hook))` を検知して自己解除する二重ガードを持つ。
`after-init-hook` の関数がエラーを送出すると `elpreload--mark-after-init-end` は実行されないが、`normal-top-level` は `command-line` を `unwind-protect` で呼ぶため `emacs-startup-hook` は実行され、`elpreload--remove-short-circuit` が解放する。
- **Native Compilation の読込とトランポリンの抑止**: 起動中限定アドバイスの `advice-add` / `advice-remove` は、`elpreload--call-without-native-comp-loading` の中で実行する。Emacs 30 以降は `native-comp-enable-subr-trampolines` を `nil` に束縛すれば、`comp` の読込と `.eln` トランポリンの生成が起きない。Emacs 29 の `advice--add-function` は、この変数によらず、`native-compile` feature があればプリミティブへの advice の追加時に `(require 'comp)` を実行する。そのため Emacs 29 では、`features` から `native-compile` を除いた値を動的束縛する（`features` は C 側で non-special とされているため、関数内で `defvar` を宣言する）。


## フェーズ別処理仕様

### 収集（Trace）フェーズ

`elpreload-boot` が収集モードへ入ると、`after-load-functions` へ記録関数を登録し、`after-init-hook` の最後で解除する。`emacs-startup-hook` で `elpreload-build.el` を読み込み、`manifest.eld` を原子保存する。
C 実装の `Frequire` も最終的に `after-load-functions` を発火させるため、呼び出し点以降の全ロードを正確な完了順（post-order）で捕捉できる。
各ロードパスから実ソース（`.el` / `.el.gz`、無ければ `.elc`）と提供 `features`、シンボリックリンク先を含むエイリアスを解決し、除外規則に該当するものを省く。

除外の規則は次のとおりである。定数 `elpreload-default-exclude-regexps` の照合は、大文字小文字を区別する（Windows はパスを小文字に正規化してから照合する）。

- 既定の正規表現: `package-quickstart.el`・`.elc`、`*-autoloads.el`・`.elc`・`.el.gz`・`.elc.gz`、`*-pkg.el`・`.el.gz`（公式 `package-quickstart` との重複防止）
- 既定の正規表現: `early-init.el*`・`init.el*`・`per-init.el*`・`per-init-after.el*`・`subdirs.el*`・`site-start.el*`（`.el`・`.elc`。設定エントリの再帰防止）
- 既定の正規表現: `elpreload.el*`・`elpreload-build.el*`・`elpreload-diag.el*`・`eval-probe.el*`・`eval-harness.el*`・`init-vanilla.el*`・`init-bundled.el*`（自己バンドル防止）
- 既定の正規表現: `*-theme.el*`（テーマ定義）、`*.so` / `*.dll` / `*.dylib`（動的モジュール）、`/term/*-win.el*`（端末初期化）
- `custom-file`: 正規表現ではなく、実体パスの一致で除外する
- 利用者の指定: `elpreload-exclude-features`（提供する feature）と `elpreload-exclude-regexp-list`（パスの正規表現）。いずれも先頭 64 件だけを使う。変更は次の再収集から反映される


### ビルド（Build）フェーズ

親プロセスが `build.lock` の排他取得・タイムアウト監視・解放を一元管理し、子プロセス（`emacs -Q --batch`）がキャッシュ構築と結合を実行する。
Windows のコマンドライン長制限を回避するため、`load-path` は引数ではなく `manifest.eld` 経由で引き渡す。

1. `manifest.eld` と `cache/<emacs-version>/meta.eld` を安全読込（`read-circle` は `nil`）する。`manifest.eld` がない状態で `elpreload-rebuild` を実行した場合は、`load-history` から合成する。このとき、Emacs に事前読込（ダンプ）されたライブラリ（`preloaded-file-list`）は除く。次に、モジュール数が `elpreload-max-files`（既定 500）を超過する場合は先頭 500 件で打ち切ってログ警告する。
2. 各モジュールについて、負キャッシュ（`no-byte-compile`）確認、既存キャッシュ鮮度・`;ELC<major-ver>` マジック確認を行い、未キャッシュ時のみ一時ファイル経由で `byte-compile-file` を実行する。
   - コンパイル中に読み込まれたファイル（`after-load-functions`）を `meta.eld` の `:dependencies` に記録する。1 つでも mtime・サイズが変わるか消えた場合は、全キャッシュを破棄して再コンパイルする。ワーカーは 1 プロセスで順にコンパイルし、先に読み込んだマクロは後続のファイルにも効くため、ファイル単位の依存にはしない。
   - 記録は初回の状態を保持し、ビルド中の変更は次のビルドで検出する。キャッシュを再利用した分の記録は引き継ぐ。
   - `:dependencies` のない `meta.eld` と、`:unresolved` のないキャッシュの記録（どちらも、この記録を持たない版のビルド結果）は、再利用せずに再コンパイルする。依存とマクロの呼び出しを判定できないためである。
   - コンパイル時は `byte-compile-dynamic-docstrings` を `nil` に強制し、ファイルローカル変数で `t` が指定されていても `#@` オフセット参照が生成されないよう抑止する。
   - コンパイル前後でソースの mtime・サイズが変化した（TOCTOU）場合は 1 回だけ再コンパイルし、再変化時は `stale` を記録する。
   - ソース不在かつ既存 `.elc` のみのモジュールは、`;ELC<major-ver>` 一致かつ `#@` 動的 docstring 非含有を確認できた場合のみ採用する。
3. **未定義のマクロを呼ぶファイルの除外**: ワーカーは `emacs -Q` のため、知らないマクロは関数呼び出しとしてコンパイルする。コンパイル中に `byte-compile-normal-call` を通る、ワーカーで未定義の名前を記録し（`meta.eld` の `:unresolved`）、`manifest.eld` の `:macros`（収集したセッションのマクロ名）に含まれる名前があるファイルは、バンドルに入れない。そのファイルは起動時に通常どおりディスクから読み込まれるため、導入前と同じ展開になる。マクロが原因でコンパイル自体が失敗した場合も同じ扱いとし、失敗率に数えない。除外したモジュールは `manifest.eld` に `:excluded macro` として残し、次の再ビルドで再判定する。ビルド結果の `:macro-excluded` がファイルと名前を示し、`*elpreload-log*` に記録される。
   - `:macros` のない `manifest.eld`（この判定を持たない版の収集結果）では除外しない。再収集（`elpreload-rebuild-on-next-boot`）で有効になる。
   - コンパイルの対象外（ソースのない `.elc`）は、導入前と同じバイトコードのため判定しない。
   - 一覧と照合する方式を採り、ワーカーへ定義元を読み込ませる方式は採らなかった。利用者のライブラリの読み込みは副作用を伴うためである。
4. コンパイル対象が 0 件、または失敗率（コンパイルエラー数 ÷ 除外・`no-byte-compile` を除いた対象数）が `elpreload-max-failure-ratio`（既定 0.10）を超過した場合は `elpreload-build-error` でビルドを中止し、既存の `preload.elc` を保全する。
5. 有効キャッシュを完了順で一時ファイルへ結合し、先頭 `;ELC<major-ver>` と非空を検証後、`preload.elc` → `manifest.eld` → `meta.eld` → `state.eld` の順で原子置換する。
6. 未参照の旧キャッシュおよび孤立一時ファイルを清掃し、親プロセスの `unwind-protect` / sentinel で `build.lock` を必ず解放する。


### 高速起動（Fast Boot）フェーズと更新追従

`elpreload-boot` は、起動の完了後（`after-init-time` が設定済み）に呼ばれた場合、`*elpreload-log*` に記録して `nil` を返し、状態・カウンタ・フックを変更しない。`init.el` の読み直しなどが該当する。この時点ではディスパッチを装着できず、収集を始めても完了しないためである。
起動中は以下の順序で分岐判定を行う。

1. 緊急バイパス（`EMACS_NO_PRELOAD` 非空かつ `"0"` 以外、または `elpreload-bypass-predicate` が非 `nil`）なら即座に通常起動へ移行する。
2. `elpreload-directory` の安全境界検証に失敗した場合は警告を出して通常起動へ移行する。
3. `preload.elc` が不在・シンボリックリンク、永続状態が `broken` または `retrace`、`elpreload-auto-retrace-on-config-change` 有効時に設定ファイルの mtime・サイズ変化を検知、または `watch-dirs` モードで `elpreload-watch-paths`（先頭 8 件）のいずれかが `preload.elc` より新しい場合は、通常起動＋収集モードへ入る（`watch-dirs` の検知時は状態を `stale` にする）。ディレクトリの mtime はエントリの追加・削除・改名でだけ変わるため、編集を検知するにはファイルを指定する。
4. 上記以外では `gc-cons-threshold` を一時的に最低 64 MiB へ引き上げ、`load-file-name`・`load-true-file-name`・`current-load-list` を `unwind-protect` で保護しつつ `(load bundle-file nil t t)` を実行する（`file-name-handler-alist` は変更しない）。
5. 読込成功時は起動中ディスパッチと `after-save-hook` を装着する。`idle-strict` モードのアイドル検証と、永続状態が `stale` かつ `elpreload-auto-rebuild-on-stale` が非 `nil` のときのデバウンス再ビルドは、最初のアイドル時に予約する（起動中に `elpreload-build.el` を読み込まないため）。

起動後の更新検知は以下の 2 系統で構成する（両方 `nil` にすれば起動後の常駐フックを完全にゼロにできる）。

- **パッケージマネージャ連携（`elpreload-hook-package-managers`、既定 `t`）**: `eval-after-load` で遅延装着し、`package.el`（`package-install`・`package-upgrade`・`package-delete`・`package-vc-install` 実行前後で `package-alist` が変化した場合のみ）および `el-get`（`el-get-install`・`el-get-update`・`el-get-remove`）の更新時に永続状態を `retrace` へ遷移させる。バージョン付き ELPA ディレクトリ置換後の旧マニフェスト固着を防ぐため、`stale` ではなく `retrace` を用いる。
- **ファイル保存検知（`elpreload-watch-after-save`、既定 `t`）**: `after-save-hook` で保存パス（および `file-truename`）が `elpreload--loaded-files` に含まれる場合、`stale` 永続化とデバウンス（2.0 秒）後の非同期再ビルドを予約する。検知できるのは `preload.elc` を読み込んだセッションでの保存だけであり、Emacs の外での編集は `idle-strict` か手動の再ビルドで反映する。非同期ビルドの実行中に保存した場合は、ビルドの終了後に `stale` として扱い、再ビルドを予約する（実行中のビルドが古いソースを読んだ可能性があるため）。
- **自動ビルドの回数制限**: 自動のビルド（収集後のビルド、`stale` のデバウンス再ビルド）の失敗は、マニフェストハッシュごとに数え、同じハッシュでは定数 `elpreload-max-auto-rebuild-attempts`（3 回）で止める。ハッシュが変わる（設定変更などで収集結果が変わる）と 0 から数え直し、成功すると 0 に戻る。手動の `elpreload-rebuild` の失敗は数えない。


## 公開インタフェースとデータスキーマ

### エラー型・状態・鮮度モード

- **エラー型階層（`define-error`）**:
  - `elpreload-error`（基底エラー）
  - `elpreload-incompatible-error`: フォーマット版または `emacs-version` 不一致
  - `elpreload-context-mismatch-error`: 実行コンテキスト（`system-type` または GUI / TTY）不一致
  - `elpreload-unsafe-directory-error`: `elpreload-directory` 安全境界違反
  - `elpreload-lock-error`: `build.lock` 取得失敗・競合
  - `elpreload-build-error`: ビルド中止（対象 0 件・失敗率超過・サブプロセス異常終了）
- **バンドル状態（`elpreload-valid-states`）**: `missing`・`valid`・`stale`・`retrace`・`building`・`broken`
- **鮮度検証モード（`elpreload-valid-freshness-modes`）**: `manual`（既定、ソースの検査なし）・`watch-dirs`（起動時に `elpreload-watch-paths` の先頭 8 件を `stat`）・`idle-strict`（起動後アイドル 10 秒時に `while-no-input` で全ソース照合）。いずれのモードでも、`elpreload-auto-retrace-on-config-change` が非 `nil` なら、起動時に設定ファイルを `stat` する


### 永続ファイル構成とスキーマ

生成物は `elpreload-directory`（既定 `(locate-user-emacs-file "elpreload/")`）配下に閉じ、元のパッケージディレクトリや `init.el` は一切変更しない（`elpreload-diag-write-snapshot` の保存先を変えた場合を除く）。

- `preload.elc`: 結合済み単一バイトコードファイル（対応する `preload.el` は生成せず `auto-compile-on-load-mode` の不要発火を防ぐ）
- `preload.elc.broken`: 読込失敗時に退避された破損バンドル
- `state.eld`: 永続状態 plist（`:format-version`・`:state`・`:updated-at`・`:manifest-hash`・`:config-stats`・`:auto-rebuild-attempts`・`:last-error`）
- `manifest.eld`: トレース結果 plist（`:format-version`・`:emacs-version`・`:context`・`:config-stats`・`:manifest-hash`・`:load-path`・`:macros`・`:modules`（各要素 `:source`・`:loaded`・`:aliases`・`:features`・`:mtime`・`:size`、除外時は `:excluded`））
- `cache/<emacs-version>/<sha1>.elc`: Emacs バージョン別に分離した個別バイトコンパイルキャッシュ（ファイル名は正規化パスの 40 文字 SHA-1）
- `cache/<emacs-version>/meta.eld`: ビルドメタデータおよび負キャッシュ plist（`:format-version`・`:emacs-version`・`:entries`（正規化パス → `:mtime`・`:size`・`:status`・`:unresolved`）・`:dependencies`（読み込んだファイル → `:mtime`・`:size`）。`:unresolved` のない項目と、`:dependencies` のない `meta.eld` の全項目は再コンパイルする）
- `build.lock`: 並行ビルド排他用 plist（`:pid`・`:created-at`・`:host`）
- `build.lock.stale.<pid>.<n>`: 陳腐ロックの回収時の退避名（通常は直後に削除する）
- `*.tmp.<pid>.<n>`: 原子置換用の一時ファイル。ビルドの子プロセスを強制終了すると残り、タイムアウト（`elpreload-build-timeout-seconds`）を過ぎた後のビルド・`elpreload-clean` で削除する
- `snapshot.eld`: `elpreload-diag-write-snapshot` の既定の保存先（`elpreload-clean` では削除しない）


### 主要カスタム変数・定数・環境変数

- **カスタム変数（規模・時間）**: `elpreload-directory`・`elpreload-max-files`（500）・`elpreload-max-file-bytes`（10 MiB）・`elpreload-build-timeout-seconds`（300 秒）・`elpreload-max-failure-ratio`（0.10）・`elpreload-idle-check-delay`（10 秒）
- **カスタム変数（鮮度・除外・自動追従・バイパス）**: `elpreload-freshness-mode`（`manual`）・`elpreload-watch-paths`（`nil`）・`elpreload-exclude-features`・`elpreload-exclude-regexp-list`・`elpreload-bypass-predicate`・`elpreload-auto-build-on-trace`（`t`）・`elpreload-auto-rebuild-on-stale`（`t`）・`elpreload-auto-retrace-on-config-change`（`t`）・`elpreload-config-files`（設定すると自動検出の一覧を置き換える）・`elpreload-watch-after-save`（`t`）・`elpreload-hook-package-managers`（`t`）
- **定数（カスタマイズ不可）**: `elpreload-max-exclude-entries`（64）・`elpreload-max-watch-paths`（8）・`elpreload-max-config-files`（8）・`elpreload-log-max-lines`（2,000 行、`*elpreload-log*`）・`elpreload-rename-retry-count`（3 回）・`elpreload-rename-retry-interval`（0.2 秒）・`elpreload-max-auto-rebuild-attempts`（3 回）・`elpreload-rebuild-debounce-seconds`（2.0 秒）・`elpreload-lock-future-skew-seconds`（60 秒）・`elpreload-startup-cleanup-hook-depth`（90）・`elpreload-max-recursive-thunk-depth`（4）
- **環境変数**:
  - `EMACS_NO_PRELOAD`: 非空かつ `"0"` 以外で 1 回限りの緊急バイパス
  - `ELPRELOAD_DIR`: `elpreload-directory` の一時上書き（評価ハーネス・テスト用）
  - `ELPRELOAD_EVAL_BUILD`: `"1"` でトレース／stale 時の自動非同期ビルドを抑止（対照実験用）
  - `ELPRELOAD_DIAG_PROFILE`: `"1"` で `elpreload-diag-enable-startup-profiler` を自動有効化
  - `ELPRELOAD_MAX_FILES`・`ELPRELOAD_MAX_FILE_BYTES`・`ELPRELOAD_MAX_FAILURE_RATIO`: 親プロセスがビルドの子プロセスへ設定値を渡す（利用者は設定しない）
  - `ELPRELOAD_BASE_SNAP`・`ELPRELOAD_BUNDLED_SNAP`・`ELPRELOAD_DIFF_JSON`・`ELPRELOAD_STRICT_HOOK_ORDER`: `elpreload-diag-compare-cli` の入力・出力・判定方式
  - `ELPRELOAD_EVAL_*`・`ELPRELOAD_LIB_DIR`: `scripts/eval-windows.ps1` が評価用の子プロセスへ渡す（`scripts/eval-probe.el` が読む）
  - `ELPRELOAD_TEST_DOTFILES`: 実設定の複製を使うテストのフィクスチャの場所
- `EMACS_NO_PRELOAD` の判定より前に、パッケージマネージャへの更新検知の advice を登録する。そのため、バイパス中も更新時の `retrace` 予約は働く


### 公開コマンド

- **基本運用（`elpreload.el` / `elpreload-build.el`）**:
  - `elpreload-boot`: 起動時初期化エントリポイント（非対話）
  - `M-x elpreload-rebuild-on-next-boot`: 次回起動時の通常起動＋再収集＋再ビルドを予約（`retrace`）
  - `M-x elpreload-rebuild`: バンドル再ビルド（前置引数 `C-u` で同期実行）
  - `M-x elpreload-status`: 現在状態・モジュール数・読込時間・短絡件数・スキップ件数を表示
  - `M-x elpreload-clean`: `elpreload-directory` 配下の成果物・キャッシュを安全削除（`building` 中または生存ロック中は拒否）
- **診断・等価性検証（`elpreload-diag.el`）**:
  - `M-x elpreload-diag-inspect-bundle`: バンドルメタデータとモジュール一覧を `*elpreload-inspect*` へ表示
  - `M-x elpreload-diag-runtime-bench`: ランタイム処理速度を計測しエコーエリアへ表示
  - `M-x elpreload-diag-capture-snapshot`: セッション状態を採取しサマリを `*elpreload-snapshot*` へ表示（戻り値 plist）
  - `M-x elpreload-diag-write-snapshot`: スナップショットを指定パス（既定 `~/.emacs.d/elpreload/snapshot.eld`）へ保存
  - `M-x elpreload-diag-compare-files`: 2 つの `.eld` スナップショットを比較し差分・速度比を `*elpreload-diff*` へ表示


## 状態遷移・並行制御・異常系仕様

### バンドル状態遷移表

| 現状態        | イベント                                   | 次状態              | 主な副作用                               |
|---------------|--------------------------------------------|---------------------|------------------------------------------|
| `missing`     | 起動                                       | `missing`（収集中） | トレース開始、`manifest.eld` 保存        |
| `missing`     | ビルド開始                                 | `building`          | `build.lock` 作成                        |
| `valid`       | 起動（正常読込）                           | `valid`             | サンク登録、起動中ディスパッチ装着       |
| `valid`       | 起動（コンテキスト不一致）                 | `valid`             | 非破壊フォールバック（退避・収集なし）   |
| `valid`       | 起動（`watch-dirs` で更新検知）            | `stale`（収集中）   | 通常起動＋再収集＋自動再ビルド           |
| `valid`       | 起動（設定変更検知）                       | `missing`（収集中） | 通常起動＋再収集＋自動再ビルド           |
| `valid`       | 起動（版不一致・読込例外）                 | `broken`            | `.broken` 退避、収集抑止、通常起動       |
| `valid`       | 保存検知・鮮度不一致                       | `stale`             | `state.eld` 更新、デバウンス再ビルド     |
| `valid`       | `elpreload-rebuild-on-next-boot`・PKG 更新 | `retrace`           | `state.eld` 更新、旧 `preload.elc` 維持  |
| `retrace`     | 起動                                       | `missing`（収集中） | 通常起動＋再収集＋自動再ビルド           |
| `stale`       | 起動（`manual`/`idle-strict`）             | `stale`             | 旧 `preload.elc` 読込、再ビルド予約      |
| `broken`      | 起動                                       | `missing`（収集中） | 退避済みのため通常起動＋再収集           |
| `building`    | ビルド成功                                 | `valid`             | 正本置換、`build.lock` 解放              |
| `building`    | ビルド成功（ビルド中にソース変更）         | `stale`             | 正本置換、次の再ビルドを予約             |
| `building`    | 非同期ビルド中の保存検知                   | `building`          | 終了後に `stale` 化して再ビルドを予約    |
| `building`    | 失敗・タイムアウト・`C-g`                  | 直前状態            | 一時・ロック削除、旧 `preload.elc` 維持  |
| `building`    | `elpreload-rebuild` / `clean`              | `building`          | 拒否（重複実行・破壊防止）               |
| 非 `building` | `elpreload-clean`                          | `missing`           | 正本・退避・キャッシュ削除、タイマー停止 |

表の状態は `state.eld` の値である。コンテキスト不一致で通常起動したセッションでは、`state.eld` は `valid` のまま残り、セッション内の `elpreload--state`（`elpreload-status` の表示）は初期値の `missing` になる。


### 並行制御と Windows ファイルロック対策

- **排他ロックと陳腐ロック回収**: `build.lock` は `write-region` の排他モード（`excl`）で作成する。既存ロックが同一ホストかつ `list-system-processes` 上で PID 生存中であり、タイムアウト（`elpreload-build-timeout-seconds`）以内で未来時刻（現在 + 60 秒超）でなければ取得を拒否する。異ホストのロックはタイムアウト超過時のみ陳腐扱いとする。陳腐ロックは一意名へ `rename-file` で原子退避してから削除し、TOCTOU 競合を防ぐ。
- **子プロセス管理と `C-g` 安全終了**: バッチ子プロセスの `process-query-on-exit-flag` は `nil` とする。同期ビルド中の `C-g` や異常終了時は、`unwind-protect` で子プロセスの停止とロックの解放を必ず実行する。`C-g`（`quit`）は捕捉して直前の状態を `state.eld` に戻し、`:last-error` に記録してから再送出する。強制終了した子プロセスの一時ファイルは、タイムアウトを過ぎた後のビルドか `elpreload-clean` で削除する。
- **Windows ファイルロック・パス正規化**: 別プロセスが `preload.elc` を読込中の `rename-file` 失敗に対して、0.2 秒間隔で最大 3 回リトライする（`elpreload--rename-with-retry`）。パス比較は Windows でバックスラッシュを `/` へ変換し、パス全体を小文字にする（`.elc` ハンドラ正規表現には大文字・小文字ドライブ両方を登録）。個別キャッシュファイル名は 40 文字の SHA-1 として Windows `MAX_PATH` 超過を避ける。


### 外部入力の境界検証と安全境界

- **`elpreload-directory` の安全境界**: 読込・削除・書込の前に `elpreload--safe-directory-p` で検証し、ルート（`/`・ドライブ直下）・`$HOME`・`user-emacs-directory` そのもの・シンボリックリンク・書込不可ディレクトリ・他の利用者が所有するディレクトリ（Windows を除く）を拒否する。他の利用者のディレクトリ（`/tmp` の下など）を拒否するのは、そこに置かれた `preload.elc` を読み込まないためである。
- **設定値の境界検証**: 数値上限・秒数・失敗率・鮮度モードは使用前に型・範囲・NaN・無限大を検証し、不正値は警告のうえ既定値へフォールバックする。除外正規表現の構文エラー（`invalid-regexp`）は該当項目のみ無視し、64 件超過時は先頭 64 件のみ適用する。
- **データファイルの安全読込**: `state.eld`・`manifest.eld`・`meta.eld`・`build.lock`・スナップショットは `read-circle` を `nil` に束縛して読み込み、空・破損・想定外型は安全側へ倒す。
- **利用者向けエラー出力**: エコーエリアおよび警告には要約のみを表示し、詳細（パス・例外詳細・サブプロセス出力）は `*elpreload-log*`（最大 2,000 行）へ集約する。


### 失敗分類と異常系の挙動

- **隔離（当該ファイルのみスキップしてビルド継続）**: 個別 `.el` のバイトコンパイルエラー、`no-byte-compile: t`、10 MiB 超過、消失・読取不可、ソース不在かつ `#@` 含有またはバージョン不一致 `.elc`。
- **非破壊フォールバック（退避・状態変更・収集なし）**: `elpreload-context-mismatch-error`（GUI 生成バンドルの TTY 起動や別 OS 共有）。
- **破壊隔離フォールバック（`.broken` 退避＋収集抑止のうえ通常起動）**: `elpreload-incompatible-error` または `preload.elc` 読込中の任意例外。途中までロードされた不完全環境から誤った `manifest.eld` を作らないため、当該起動では収集を開始しない。
- **継続（ログ記録のみ）**: アイドル鮮度検証の失敗、`do-after-load-evaluation` 内ユーザフックの例外、非同期ビルドのロック競合・タイムアウト。
- **ビルド中止（旧 `preload.elc` 保全）**: 対象 0 件、失敗率 10% 超過、ディスク容量・書込権限不足、子プロセス起動失敗・非 0 終了、一時ファイル検証失敗。


## 既知の制約

- **起動の完了後に読み込まれるマクロ**: `:macros` は収集した起動の完了時点の一覧である。定義元がその時点で未読み込みのマクロを `require` せずに関数内で使うファイルは検出できず、呼び出し時に `invalid-function` になる。
- **コンパイル時だけ使うライブラリの変更**: 起動の鮮度確認はバンドルのモジュールを対象とする。起動時に読み込まないライブラリ（`eval-when-compile` だけで使うものなど）の変更は自動では検出せず、次の再ビルドで反映する。
- **バンドル内のモジュールはバイトコードで動く**: 結合した `preload.elc` は JIT Native Compilation の対象外である。


## 主な設計決定と検討した代替案

### 主な設計決定と理由

- **Lazy-Thunk Bundling（フォーマット版 2）**: 1 回のディスク読込で全モジュールのバイトコードを展開しつつ評価を元の呼び出し点へ遅延させることで、`init.el` 途中変数依存やフック登録順序のズレを例外リストなしで根本解消するため。
- **3 ファイル構成（起動時は `elpreload.el` のみ読込）**: ビルド機能と診断機能を `autoload` 分離し、通常起動時のディスク I/O とメモリ使用量を最小化するため。
- **`.elc` 限定の `file-name-handler-alist` 捕捉**: C 実装 `Fautoload_do_load` を Lisp 層から確実に捕捉しつつ、`.el` ソースに対する `file-truename` 等の標準挙動を一切壊さないため。
- **`after-init-hook` 継続と `emacs-startup-hook` 完全解放**: `after-init-hook` 内で遅延ロードされる重いライブラリ（`skk-preload` 等）も高速化対象に含めつつ、起動完了後の通常編集パスにはアドバイス・ハンドラ・サンク表を一切残さないため。
- **コンテキスト不一致の非破壊フォールバック**: 同一ホームディレクトリで GUI と `emacs -nw` を使い分けるユーザ環境で、正常な GUI 用バンドルを誤って `.broken` へ退避しないため。


### 検討した代替案と却下理由

- **C 層ポータブルダンプ（`dump-emacs-portable` / `.pdmp`）**: 起動は最速だが、Emacs 実行バイナリや `.pdmp` 引数の管理、GUI リソース・ネットワーク状態との整合、パッケージ更新ごとの再ダンプ運用が重く、非侵襲ドロップイン要件を満たさないため却下。
- **一括先行評価方式（v1 フォーマット）**: `(elpreload-boot)` 時点で全モジュールを即時評価する方式は実装が単純だが、`init.el` 後半で設定される変数に依存するパッケージやフック順序のズレを防ぐため手動除外リストが増殖するため、v2 遅延サンク方式へ置換。
- **ソース結合後の単一ファイル再バイトコンパイル**: ファイル単位の `lexical-binding`・`eval-when-compile`・ファイルローカル変数が混在し結合時に意味論が壊れるため却下し、個別キャッシュコンパイル後の `.elc` 無変換結合を採用。
- **元パッケージディレクトリの `.elc` 直接書き換え**: アンインストール時の原状復帰が困難であり、パッケージマネージャと競合するため却下し、すべての成果物を `elpreload-directory` 配下へ隔離。


## 参照

- テスト設計と機能的等価性の評価方針: [testing-and-equivalence_ja.md](./testing-and-equivalence_ja.md)
- パッケージ概要・利用方法（英語）: [README.md](../README.md)
- パッケージ概要・利用方法（日本語）: [README_ja.md](../README_ja.md)
