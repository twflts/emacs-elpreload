# elpreload

[English](./README.md) | 日本語

__elpreload__ は Emacs の高速な起動を行うための Emacs Lisp パッケージである。

Emacs 起動時に読み込まれる Emacs Lisp ファイルを単一のバイトコンパイル済みファイル（`preload.elc`）へ集約し、ファイルオープン回数と起動時間を削減する。短時間に大量のファイル読み込みを削減するため、特に Windows 環境での起動速度の高速化に寄与する。
init.el に 3 行を追加するだけで導入でき、その 3 行を削除すれば次回から元の通常起動へ戻る。パッケージディレクトリや既存の `.el`・`.elc` は変更不要であり、起動速度以外に影響を与えず、環境を汚染しない。


## 動作環境

- GNU Emacs 29.1 以上（検証環境: Windows の GNU Emacs 31.1 GUI での実機評価、Linux の GNU Emacs 29.3・30.2・31.1 での ERT テスト）
- 依存パッケージなし（Emacs 標準ライブラリのみ）


## Windows 版 Emacs の起動における課題と高速化の仕組み

Emacs 標準の Portable Dumper（`emacs.pdmp`）にはビルド時のコアライブラリのみが含まれ、`elpa/` パッケージや自作ライブラリは含まれない。
そのため通常起動では、Emacs のシングルスレッド処理が数百個のファイルを __シーケンシャルに 1 件ずつ__ 探索・オープン・読込する。

Windows 環境では以下の 3 要因が重なり、この個別読込が起動時間の大きなボトルネックになる。

- __`load-path` × 拡張子候補の探索__: 相対ロードごとに `load-path` の各ディレクトリと複数拡張子（`.elc`・`.elc.gz`・`.el`・`.el.gz`）を順に試行する
- __ミニフィルタと同期リアルタイムスキャン__: 通常の NTFS ボリュームでは、ファイルオープンごとに `FltMgr.sys` 経由のミニフィルタ群と Microsoft Defender の同期スキャン（"Open now, scan now"）が直列に走る
- __Native Compilation（`.eln`）の個別 DLL ロード__: `.eln` は共有ライブラリ（Windows では `.dll`）であり、モジュールごとに `LoadLibraryW` で個別ロードされる

`elpreload` は起動時ロード対象を単一のバイトコンパイル済みファイル（`preload.elc`）へ事前集約し、ディスク読込を 1 回へ圧縮したうえで後続の `require`・`load`・`autoload` をメモリ内評価へ切り替える。

```mermaid
sequenceDiagram
    participant Init as init.el
    participant Emacs as Emacs Lisp/C
    participant Win as Windows FltMgr / Defender
    participant Disk as NTFS ディスク

    rect rgba(220, 80, 80, 0.08)
        Note over Init,Disk: elpreload なし（通常起動）— 数百個のファイルをシーケンシャルに個別読込
        loop 起動時ロード対象 N ファイル（直列処理）
            Init->>Emacs: require / load / autoload
            Emacs->>Win: load-path x 拡張子探索 + .elc / .el / .eln オープン
            Win->>Win: ミニフィルタ通過 + 同期リアルタイムスキャン（毎回）
            Win->>Disk: 個別ファイル読込 / LoadLibraryW (.eln)
            Disk-->>Emacs: ファイル内容返却
            Emacs-->>Init: 評価完了後に次へ進む
        end
    end

    rect rgba(60, 180, 100, 0.08)
        Note over Init,Disk: elpreload あり — 単一集約ファイル preload.elc を 1 回だけ読込 + メモリ内評価
        Init->>Emacs: (elpreload-boot)
        Emacs->>Win: preload.elc を 1 回だけオープン
        Win->>Win: ミニフィルタ通過 + 同期スキャン（1 回のみ）
        Win->>Disk: preload.elc を一括読込（1 回のみ）
        Disk-->>Emacs: 全モジュールのサンクをメモリへ登録
        loop 以降の全 require / load / autoload（元の順序を維持・ディスク I/O ゼロ）
            Init->>Emacs: require / load / autoload
            Emacs->>Emacs: メモリ内サンクを即座に評価
            Emacs-->>Init: 完了
        end
    end
```

詳細な解説および詳細シーケンス図は [Windows 版 Emacs の起動ボトルネックと高速化原理](./docs/windows-startup-bottleneck_ja.md) を参照のこと。


## 高速化の計測サンプル

Windows GUI の実環境設定に対して、`scripts/eval-windows.ps1` の隔離オーバーレイ比較（未導入 Vanilla 0 行 対 `elpreload` 3 行追加）で計測したサンプル結果を以下に示す。


### 計測前提・環境

- __環境__: Windows、GNU Emacs 31.1 GUI（Native Compilation 有効、`package-quickstart` 有効）
- __設定規模__: `load-path` 104 項目（うち `elpa/` 73 パッケージ: `leaf`・`el-get`・`ddskk`・`treemacs`・`magit`・`consult`・`markdown-mode` 等＋自作ライブラリ群）
- __生成バンドル__: `preload.elc` 8.46 MB（集約 233 モジュール: 標準ライブラリ 106・`elpa/` 77・自作ライブラリ 50）
- __計測方法__: 各条件ウォームアップ 1 回＋本計測 5 回（`preload.elc` 生成済みの 2 回目以降起動）。2026-12-09 の計測である


### 計測結果

| 計測指標                              |       未導入（0 行） |                   `elpreload`（3 行） |                変化 |
|---------------------------------------|---------------------:|--------------------------------------:|--------------------:|
| 総起動時間（実経過時間・中央値）      |           1,554.3 ms |                            1,115.9 ms | -438.4 ms（-28.2%） |
| 総起動時間（実経過時間・最小 / 最大） | 1,550.0 / 1,571.4 ms |                  1,103.4 / 1,140.5 ms |                   - |
| `emacs-init-time`（中央値）           |           1,284.4 ms |                              857.4 ms | -427.0 ms（-33.2%） |
| `init.el` 実行時間（中央値）          |           1,175.8 ms | 748.8 ms（内 `preload.elc` 167.2 ms） | -427.0 ms（-36.3%） |
| 実ディスク読込回数（`after-load`）    |               271 回 |                  25 回（短絡 245 回） |   -246 回（-90.8%） |
| 起動中 GC 回数 / 所要時間             |       2 回 / 0.017 s |                        2 回 / 0.017 s |            変化なし |


### 結果の前提・注意点

- __2 回目以降の起動が対象__: 初回起動時は通常どおり起動しながら裏で `preload.elc` を生成するため、短縮効果は 2 回目以降の起動から現れる
- __短縮幅は環境と構成規模に依存__: `(elpreload-boot)` から `after-init-hook` の終了までに読み込むパッケージ数が多い Windows 環境ほど効果が大きい。短縮が小さい場合と、遅くなる場合は、次の節を参照する
- __短絡件数__: メモリからモジュールを実行した回数である。同じファイルへの `load` は呼ぶたびに実行し、起動中に要求されなかったモジュールは実行しないため、バンドルしたモジュール数（233）とは一致しない
- __残存する 25 回のディスク読込__: `(elpreload-boot)` 呼び出し前の処理（`early-init.el`・Emacs 本体初期化・`package-quickstart` の読込）およびバンドル除外ファイルは通常のディスク読込のまま残る。この計測は `package-quickstart` を有効にしている。無効の場合は、`elpa/` の autoloads 読込が加わるため、`early-init.el` で `(setq package-quickstart t)` を併用すると、その分も削減できる
- __起動後の実行速度__: 起動後の基本ベンチマーク比（ON / 未導入）は 0.95〜1.07 倍（`list-map`・`regexp-match`・`hash-lookup`・`path-expand`・`s-replace`）とほぼ同等である。`dash` のフィルタは 1.27 倍で、バンドルしたコードは `.eln` ではなくバイトコードで動くためである。実行時の CPU 負荷が高く `.eln` のネイティブ実行を維持したいライブラリは `elpreload-exclude-features` で除外できる


### 効果がない・遅くなる場合

`elpreload` が短縮するのは、`(elpreload-boot)` から `after-init-hook` の終了までの、ファイルの読み込みにかかる時間である。次の場合は短縮が小さいか、導入しない場合より遅くなることもある。

- __起動で読み込むファイルが少ない__: `elpreload` の処理が短縮分を上回り、遅くなる
- __起動時間の多くが読み込み以外__: 画面の描画、`init.el` 内の計算、外部プロセスやネットワークの待ちは変わらない
- __読み込みが対象の区間の外__: `early-init.el`、パッケージの有効化、`(elpreload-boot)` より前の行、`after-init-hook` より後の読み込みは変わらない
- __ファイルの読み込みがもともと速い__: Linux・macOS などでは短縮が小さい。未導入の起動が速いほど、短縮は小さくなる
- __`init.el` での位置が不適切__: 後ろに置くと対象が減る。`file-name-handler-alist` を `nil` にする処理より前に置くと短絡が減る
- __高速化の対象外の起動__: 初回、設定の変更後の再収集、GUI と TTY を切り替えた起動は通常の速さである
- __バンドルしたコードの計算が多い__: `.eln` ではなくバイトコードで動くため、起動中・起動後の処理が遅くなる


#### 実測の例

Windows、GNU Emacs 31.1 GUI、2026-12-09 の各 5 回の中央値である。

| 構成                                   |    未導入 | `elpreload` |   変化 |
|----------------------------------------|----------:|------------:|-------:|
| 233 モジュール                         | 1554.3 ms |   1115.9 ms | -28.2% |
| 7 モジュール（設定を持たない最小構成） |  420.8 ms |    451.2 ms |  +7.2% |

- 最小構成では、GC が 9 回から 12 回に増え（約 26 ms）、`elpreload` 本体の読み込み（バイトコンパイルしていない状態で約 12 ms）が加わった
- 233 モジュールの構成でも、ある時点では、起動の最後の画面の描画に約 280 ms かかり、導入の有無で変わらなかった。原因は `init.el` の記号の文字が使うフォントの初回の使用で、`elpreload` の対象外である
- 同じ構成で、起動後の `dash` の処理のベンチマークは、1.27 倍の時間になった。計算の多いライブラリは `elpreload-exclude-features` で除外できる

効果は、`scripts/eval-windows.ps1` で自分の構成を計測して確認する（「診断・デバッグ・等価性評価」の節）。起動時間が短くならない場合は、`init.el` に追加した行を削除する。


## 導入方法

### 1. ファイルの配置

`elpreload.el`・`elpreload-build.el`・`elpreload-diag.el` を __専用ディレクトリ__（例: `~/.emacs.d/site-lisp/elpreload/`）へ配置する

`file-expand-wildcards` 等で起動時に自動一括ロードされるディレクトリ直下へは置かない。一括ロードに巻き込まれると、遅延 `autoload` 用の `elpreload-build.el`・`elpreload-diag.el` まで毎回起動時に読み込まれ、高速化効果が損なわれる（MELPA 等のパッケージマネージャ経由では自動で専用ディレクトリへ配置されるため配慮不要）

更新するときは、`init.el` の `load-path` が指すそのディレクトリのファイルを置き換え、古い `elpreload*.elc` があれば削除する。別の場所にコピーを増やすと、`load-path` の順で古い版が読み込まれたり、一括ロードで二重に読み込まれたりする


### 2. `init.el` への 3 行追加（必須）

`early-init.el` ではなく __`init.el`__ へ以下の 3 行を追加する。

```elisp
;; init.el
;; 1. 基本環境設定（user-emacs-directory・OS/文字コード設定・package-archives 等）
;;    init.el 内で (package-initialize) を呼んでいる場合は、この上に残す。

;; 2. ここに elpreload の 3 行を追加（パッケージ設定・自作ライブラリ読込の直前）
(add-to-list 'load-path (expand-file-name "site-lisp/elpreload" user-emacs-directory))
(require 'elpreload)
;; elpreload-* のオプションを変更する場合は (elpreload-boot) の前に記述する
(elpreload-boot)

;; 3. パッケージ設定（leaf / use-package）および自作ライブラリの読込
;;    ここから after-init-hook の終了までのロードが高速化される
```

配置位置の判断基準は以下のとおりである。

- __`init.el` に `(package-initialize)` がある場合__: `(package-initialize)`（または利用中のパッケージマネージャ初期化）の __直後__、かつ `leaf` / `use-package` / `require` や自作ライブラリ読込の __直前__ に置く
- __`init.el` に `(package-initialize)` がない場合__: Emacs 27.1 以降は `init.el` 実行前にパッケージが自動初期化される（`package-enable-at-startup` が非 `nil` の場合）。そのため、OS 判定・文字コード等の基本設定の __直後__、パッケージ設定や `require` / `load` の __直前__（`init.el` の前半）に置くだけでよい
- __`early-init.el` に置かない理由__: `early-init.el` は GUI フレーム生成および `package-activate-all` より前に実行されるため、ここに置くとロード順の整合性を保ちにくく、`package.el` が設定する `load-path` も確定していない
- __`init.el` の後半に置いた場合__: `elpreload` がメモリから供給するのは、`(elpreload-boot)` の呼び出し時点から `after-init-hook` の終了までのロードであり、収集も同じ区間で行う。後半に置いても安全に動作するが、対象モジュール数が減り短縮幅も小さくなる
- __`file-name-handler-alist` を一時的に `nil` にしている場合__: `init.el` で退避して `nil` にする処理より __後__ に置く。前に置くと、`elpreload` のハンドラが無効になって短絡が減り、退避した変数にもハンドラが残る


### 3. `early-init.el` での `package-quickstart` 併用（任意・推奨）

各 `elpa/` パッケージの autoloads 読込も 1 ファイルへ集約する場合は、`init.el` とは別の __`early-init.el`__ へ以下を追記する。

```elisp
;; early-init.el
(setq package-quickstart t)
```

追記後、Emacs 内で `M-x package-quickstart-refresh` を 1 回実行する。`package-quickstart.el` がないと、Emacs は `init.el` より前に `package.el` とその依存ライブラリを読み込む。この読み込みは `elpreload` の対象外である。生成されるファイルは絶対パスを含むため、複数の端末で共有しない。

`init.el` の `(package-initialize)` は、Emacs 27 以降では通常不要である（起動時にパッケージは有効化済み）。呼ぶと、全パッケージの情報とアーカイブの一覧を読み直す。`(unless (bound-and-true-p package--initialized) ...)` で囲んでも、起動時の有効化はこの変数を設定しないため、呼び出しは省略されない。


### 4. 初回起動と動作確認

1. __Emacs を 1 回起動する__: 初回は通常どおり起動しながらロード対象を自動収集し、起動の完了時（`emacs-startup-hook`）にバックグラウンドで `preload.elc` の生成を始める。生成中の `M-x elpreload-rebuild` は拒否される。生成の失敗は `*elpreload-log*` に記録される
2. __Emacs を再起動する__: 2 回目以降の起動では単一の `preload.elc` を 1 回だけ読み込み、後続の `require`・直接 `load`・`autoload` 呼出点でメモリ内サンクとして実行する（Lazy-Thunk Bundling）。これにより、`init.el` 途中で設定される変数やフック登録順序を Vanilla と同一に保ったまま高速化する
3. __動作の確認__: `M-x elpreload-status` を実行し、状態が `valid` かつバンドル対象モジュール数・短絡件数が表示されることを確認する


### 特殊な構成での注意点（`eval-and-compile`）

`init.el` をバイトコンパイルする構成で `(eval-and-compile ...)` ブロック内へ記述する場合は、コンパイル時の誤実行を防ぐため `(unless (bound-and-true-p byte-compile-current-file) ...)` で囲むか、同ブロックの外へ配置する。

```elisp
(unless (bound-and-true-p byte-compile-current-file)
  (add-to-list 'load-path (expand-file-name "site-lisp/elpreload" user-emacs-directory))
  (require 'elpreload)
  (elpreload-boot))
```

評価スクリプト `scripts/eval-windows.ps1` は、`(require 'elpreload)` と `(elpreload-boot)` がこの形のまま書かれていれば、入れ子の深さに関係なく認識する。`leaf` や `use-package` の `:require` で読み込む書き方は認識できず、未導入側にも elpreload が読み込まれる。


## アンインストール・緊急バイパス

アンインストール（恒久的な無効化）も、一時的なバイパス（元の通常起動へ戻す操作）も、__基本手順は同じで `init.el` に追加した 3 行を削除またはコメントアウトするだけ__である。元の `.el` / `.elc` やパッケージディレクトリは一切変更していないため、次回起動から即座に元の通常起動へ戻る。

- __アンインストール / 無効化（共通の基本手順）__: `init.el` へ追加した 3 行を削除またはコメントアウトする
- __生成ファイルも含めて完全に掃除する場合__: 3 行削除前に `M-x elpreload-clean` を実行し、その後に空になった `elpreload-directory`（既定 `~/.emacs.d/elpreload/`）を手動で削除する。`elpreload-clean` は `preload.elc`・`preload.elc.broken`・`manifest.eld`・`state.eld`・`build.lock`・`cache/`・タイムアウトを過ぎた一時ファイルを削除し、`elpreload-diag-write-snapshot` の `snapshot.eld` などは残す。`elpreload` が書き出すファイルは、スナップショットの保存先を変えない限り、すべて同ディレクトリ内に閉じる
- __`init.el` を編集せず 1 回だけバイパスする場合__: 環境変数 `EMACS_NO_PRELOAD=1` を指定して Emacs を起動する。バイパス中も、パッケージマネージャへの更新検知の advice は登録される


## 設定変更への自動追従と次回再構築

- __設定ファイル変更の自動検知__: `init.el`・`early-init.el`・`custom-file`・`per-init.el`・`per-init-after.el` の更新（パッケージの追加・削除・設定変更）を起動時に軽量 `stat` で検知し、自動的に通常起動＋再収集＋再ビルドへ切り替える（`elpreload-auto-retrace-on-config-change`、既定 `t`）。`elpreload-config-files` を設定すると、この自動検出の一覧を置き換える（追加ではない）。Customize で `custom-file` を保存した場合も、次回の起動は再収集になる
- __バンドル済み `.el` 編集の自動検知__: `mylisps/*.el` 等を Emacs 内で保存した際、`after-save-hook` で自動的に `stale` 化しデバウンス再ビルドする（`elpreload-watch-after-save`、既定 `t`）。検知するのは `preload.elc` を読み込んで起動したセッションでの保存だけである。Emacs の外での編集（`git pull` など）や、初回・再収集のセッションでの保存は、既定の `manual` モードでは検知しないため、`M-x elpreload-rebuild` を実行するか、`elpreload-freshness-mode` を `idle-strict` にする
- __次回起動時の明示的な再構築予約__: 設定変更後に確実に作り直したい場合は __`M-x elpreload-rebuild-on-next-boot`__ を実行する。既存の `preload.elc` は安全に残したまま、次回起動時に必ず通常起動＋再収集＋再ビルドを行う
- __GUI / TTY コンテキスト保護__: GUI で生成したバンドルを TTY（`emacs -nw`）や別 OS で起動した場合は、モジュール評価前に自動検知して非破壊で通常起動へフォールバックする（`.broken` 退避や `manifest.eld` 上書きは行わない）


## 主なコマンドと設定

### ビルド・キャッシュ管理コマンド

- `M-x elpreload-rebuild`: 既存の `manifest.eld`（前回収集済みのモジュール一覧）を基に、__今すぐ__ `preload.elc` を再ビルドする（通常はバックグラウンド実行、前置引数 `C-u` で同期実行）。バンドル済み `.el` の中身だけを更新したときや、自動ビルドが失敗・無効のときに使う
- `M-x elpreload-rebuild-on-next-boot`: 次回 Emacs 起動時に通常起動でロード対象を __最初から再収集（フル再トレース）して再ビルド__ する予約を行う（`state=retrace`、既存 `preload.elc` は新バンドル成功まで保持）。パッケージの追加・削除、`init.el` の読込順変更、`elpreload-exclude-features` の変更など、バンドル対象の一覧や順序そのものが変わったときに使う
- `M-x elpreload-clean`: `elpreload-directory`（既定 `~/.emacs.d/elpreload/`）配下のバンドル・キャッシュ・状態ファイルを削除する（ディレクトリ自体とスナップショットは残す）。ビルド中・他プロセスのロック中は拒否する。アンインストール時やキャッシュを初期化したいときに使う


### ステータス・確認コマンド

- `M-x elpreload-status`: 現在の状態（`valid`・`stale`・`retrace` 等）・読込モジュール数・`preload.elc` 読込時間・短絡件数・バンドルファイルの有無をエコーエリアに表示する
- `M-x elpreload-diag-inspect-bundle`: `preload.elc` のサイズと、バンドルに含まれるモジュール一覧（読込順）を `*elpreload-inspect*` バッファに表示する（ランタイム計測や OFF 対 ON の差分比較コマンドは「[診断・デバッグ・等価性評価](#診断デバッグ等価性評価)」を参照）


### 主な設定オプション

- `elpreload-freshness-mode`: 鮮度検証方式（既定 `manual` / 代表パス確認 `watch-dirs` / 起動後アイドル検証 `idle-strict`）
- `elpreload-watch-paths`: `watch-dirs` で起動時に更新時刻を確認するファイル・ディレクトリ（先頭 8 件、既定 `nil`）。ディレクトリの更新時刻はエントリの追加・削除・改名でだけ変わるため、編集を検知したいファイルは個別に指定する
- `elpreload-auto-retrace-on-config-change` / `elpreload-config-files`: 設定ファイル変更時の自動再収集設定
- `elpreload-watch-after-save` / `elpreload-hook-package-managers`: 起動後更新検知フックの有効/無効（両方 `nil` にすると起動後常駐フックをゼロにできる）
- `elpreload-exclude-features`: Native Compilation（`.eln`）実行やロード順を維持するためバンドルから除外する feature 一覧
- `elpreload-exclude-regexp-list`: 追加で除外するパス正規表現一覧


## 既知の制約

- __依存先を `require` していないマクロ__: ビルドは `emacs -Q` でコンパイルするため、収集した起動の完了時点でマクロだった名前を、定義なしで呼び出すファイルは、バンドルに入れず通常どおりディスクから読み込む。該当ファイルは `*elpreload-log*`（ビルド結果の `:macro-excluded`）と `M-x elpreload-diag-inspect-bundle` で確認できる。そのライブラリに `require` を追加すると、次の再ビルドからバンドルに入る。この判定を持たない版から elpreload を更新した場合は、`M-x elpreload-rebuild-on-next-boot` で収集し直す
- __起動の完了後に読み込まれるマクロ__: 定義元が起動の完了時点で未読み込みのマクロは検出できず、そのマクロを `require` せずに関数内で使うと、その関数の呼び出しで `invalid-function` になる。該当ライブラリに `require` を追加するか、`elpreload-exclude-features` に追加して `M-x elpreload-rebuild-on-next-boot` を実行する
- __ライブラリの変更と再コンパイル__: コンパイルが読み込んだライブラリ（マクロの定義元と、マクロが呼ぶ関数の定義元を含む）のどれかが変わると、次の再ビルドでは全ファイルを再コンパイルする。ただし、起動時に読み込まず、コンパイル時だけ使うライブラリの変更は、自動では検出しない。`M-x elpreload-rebuild` で反映する
- __高速化の対象区間__: メモリから供給するのは `(elpreload-boot)` から `after-init-hook` の終了までのロードである。それ以降（コマンドライン引数のファイルを開く処理、`emacs-startup-hook` など）のロードは、収集の対象外であり、通常どおりディスクから読み込む
- __起動完了後の `elpreload-boot`__: `init.el` の読み直しなど、起動の完了後に呼んだ場合は何もしない。設定の変更は次回の起動で反映される。
- __ネイティブコンパイル済みの呼び出し元__: `.eln` にコンパイルされた関数が呼ぶ `require`・`load` は起動中の advice を経由しない。`.elc` を対象にした `file-name-handler-alist` で捕捉できない場合はディスクから読み込む
- __GUI と TTY の共用__: バンドルを生成したときと異なる実行形態（GUI と `emacs -nw`、別 OS）で起動すると、そのセッションは通常起動になり、再収集もしない
- __Emacs の更新__: `emacs-version` が変わると、既存の `preload.elc` は読込時に不一致として `preload.elc.broken` へ退避され、警告が表示される。次の起動で再収集し、その次の起動から高速化される
- __モジュール数の上限__: 501 件目以降のモジュールはバンドルせず、`*elpreload-log*` に記録する（`elpreload-max-files`、既定 500）
- __除外設定の変更__: `elpreload-exclude-features`・`elpreload-exclude-regexp-list` の変更は、再収集（`M-x elpreload-rebuild-on-next-boot`）の後に反映される


## 診断・デバッグ・等価性評価

`elpreload-diag.el` により、バンドル内容の確認・ランタイム速度計測・OFF と ON の機能等価性比較を行える。

- `M-x elpreload-diag-inspect-bundle`: `preload.elc` のサイズ・含まれるモジュール一覧（読込順）を `*elpreload-inspect*` バッファに表示する
- `M-x elpreload-diag-runtime-bench`: リスト処理・正規表現・ハッシュ・パス展開・パッケージ関数の実行速度を計測し、エコーエリア（`*Messages*`）に表示する
- `M-x elpreload-diag-capture-snapshot`: 現在のセッション状態（`features`・`auto-mode-alist`・フック・マイナーモード・主要変数・キーバインド・アドバイス・`find-function`・全 `obarray`・`*Warnings*`・ランタイム速度）を採取し、サマリを `*elpreload-snapshot*` バッファへ表示する（ファイル保存は行わずメモリ上の plist を返す）
- `M-x elpreload-diag-write-snapshot`: 上記スナップショットを指定パス（既定 `~/.emacs.d/elpreload/snapshot.eld`）へ `.eld` ファイルとして保存する
- `M-x elpreload-diag-compare-files`: `elpreload-diag-write-snapshot` で保存した 2 つのスナップショット（OFF と ON）を比較し、差分とランタイム速度比を `*elpreload-diff*` バッファに表示する


### Windows 実機での評価（PowerShell・本番 `init.el` 無変更の対照実験）

ユーザが普段使っている Windows Emacs と `init.el` を __1 文字も編集せず__ に、`%TEMP%\elpreload-eval-<日時>\` へ軽量オーバーレイを自動生成して「Control（elpreload を読み込まない）」対「Treatment（`-ElpreloadDir` の elpreload を起動する）」の対照実験を実行する。`init.el` に導入済みの記述があれば、複製の中でその呼び出しを置き換え、同じ位置で起動する。記述がなければ `(package-initialize)` の直後（なければ先頭）に追加する。起動の各フェーズの内訳（OS/C 初期化・`early-init.el`・パッケージ/GUI 初期化・`init.el`・`preload.elc`・各フック・`command-line-1`・終了オーバーヘッド）、`load`/`require` 排他・包括時間 Top 20、カテゴリ別内訳、全 `obarray` 機能等価性、ランタイム速度比を `report.md` へ出力する。バンドルと履歴ファイルの書込先は一時ディレクトリへ向け、本番の `~/.emacs.d/` へは書き込まない（計測中に Customize の保存などを実行した場合を除く）。

```powershell
# 実戦と同じ GUI 起動で 5 回ずつ対照実験し、全工程内訳・等価性レポートを生成
powershell -ExecutionPolicy Bypass -File .\scripts\eval-windows.ps1 -Runs 5 -Mode gui

# emacs.exe のパスを明示し、フック順序の差も不一致として扱う場合
powershell -ExecutionPolicy Bypass -File .\scripts\eval-windows.ps1 -EmacsPath "C:\emacs\bin\emacs.exe" -Runs 5 -StrictHookOrder
```

出力先は既定で `%TEMP%\elpreload-eval-<日時>\`（`report.md`・`summary.json`・`diff.json`・各スナップショット）となる。

主な引数は次のとおりである（詳細は `Get-Help .\scripts\eval-windows.ps1 -Detailed`）。

| 引数                    | 既定                                | 内容                                                         |
|-------------------------|-------------------------------------|--------------------------------------------------------------|
| `-EmacsPath`            | `emacs.exe`                         | 計測する `emacs.exe`                                         |
| `-InitDir`              | Emacs が返す `user-emacs-directory` | 計測する設定のディレクトリ（読み取りのみ）                   |
| `-ElpreloadDir`         | スクリプトの親                      | 評価する `elpreload` のディレクトリ                          |
| `-OutputDir`            | `%TEMP%\elpreload-eval-<日時>\`     | 生成物の出力先                                               |
| `-Mode`                 | `gui`                               | `gui`（実際の GUI 起動）か `batch`                           |
| `-Runs` / `-WarmupRuns` | 5 / 1                               | 各条件の本計測とウォームアップの回数                         |
| `-TimeoutSeconds`       | 120                                 | 1 回の起動の時間切れ                                         |
| `-StrictHookOrder`      | なし                                | フックの順序の差も不一致とする                               |
| `-DisableLines`         | なし                                | `init.el` の指定行を複製の側で外す（「行を外した計測」）     |
| `-ProbeChars`           | なし                                | 文字のフォント検索を計測する（「文字のフォント検索の計測」） |


#### 起動時の描画が遅い式の探索

`report.md` の行 7a（起動時のエコー領域のメッセージ）が長い場合は、`scripts/find-slow-draw.ps1` で原因の式を探す。`init.el` の先頭から N 個の式だけを実行し、N を二分探索で絞り込む。`elpreload` は読み込まず、本番の `~/.emacs.d/` は評価スクリプトと同じ隔離のもとで読み取るだけである。結果は出力先の `slow-draw.md` に書き出す。

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\find-slow-draw.ps1 -EmacsPath "C:\emacs\bin\emacs.exe"
```

- 1 回の探索で起動を 30 回程度行い、そのたびにウィンドウが一時的に開く（`-Runs` で 1 ステップの回数を変えられる）
- 時間が増える式の行番号と先頭の文字、その前後の時間を表示する
- 大きな 1 つの式（`(eval-and-compile ...)` のブロックなど）の中が原因の場合は、その式までしか特定できない。複数の式が重なる場合は、時間の増加の半分に達する位置を示す


#### 行を外した計測

`eval-windows.ps1` と `find-slow-draw.ps1` の `-DisableLines` は、`init.el` の指定した行を、複製の側でコメントにして計測する。`init.el` 自体は編集しない。どの文が遅いかを、1 行ずつ外して確かめるときに使う。

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\eval-windows.ps1 -Runs 1 -Mode gui -DisableLines 345,353 -EmacsPath "C:\emacs\bin\emacs.exe"
```

- 行番号は、`init.el` の行番号をカンマで区切って指定する。未導入側と `elpreload` 側の両方の複製で、その行の先頭に `;; ` を付ける
- 外す行は、コードを含む行で、文字列の途中から始まらず、外したあとも括弧が対応する行に限る。守られていない場合は、計測の前に、理由と行番号を表示して止める
- 括弧が対応しない行（複数行の式の先頭の行など）は、その式の行をすべて指定する
- 外した行の一覧は、画面と `report.md`（`slow-draw.md`）に出力する
- 評価スクリプトの画面の最後に、行 7a の値（未導入と `elpreload` あり）を表示する（GUI のとき）


#### 文字のフォント検索の計測

`-ProbeChars`（16 進のコードポイントをカンマで区切る）は、文字ごとのフォントの検索時間と、見つかったフォントのファミリを計測する。`init.el` の終了時に、最初の再描画の前に、指定した順に 1 回ずつ検索する（`internal-char-font`、描画と同じ検索）。設定したフォントにない文字は、全フォントの検索になり、時間がかかる場合がある。GUI のときだけ動作する。

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\eval-windows.ps1 -Runs 1 -Mode gui -ProbeChars 25B8,25B2 -EmacsPath "C:\emacs\bin\emacs.exe"
```

- 結果は、画面の `Char lookup` の行と、`report.md` の表に出力する
- 検索が前倒しになるため、行 7a は短くなり、`after-init-hook` の時間が増える。合計の時間は、変わらない
- 時間は、文字ではなく、フォントを最初に使うときにかかる場合がある。同じフォントで表示する 2 つ目の文字は速い。順序を変えて 2 回測り、文字に固有の時間か、フォントの初回の時間かを確かめる


## テストの実行

```sh
make check             # 厳格バイトコンパイル + 全 ERT テスト
make test-unit         # 単体・異常系・セキュリティ ERT テスト（約 7 秒）
make test-dotfiles     # 実設定の複製でのドロップイン・原状復帰テスト
make test-equivalence  # OFF vs ON 全 obarray 等価性・反例 ERT テスト
make test-scale        # 100 拡張 use-package/leaf 混在・非汚染・評価プローブと評価スクリプトのテスト
```

テストの検出力の確認には、変異テストのスクリプト `scripts/mutation-test.py`（Python 3.12、POSIX）を使う。手順は [テスト設計・等価性評価](./docs/testing-and-equivalence_ja.md) を参照する。

`test-dotfiles`・`test-equivalence`・`test-scale` の一部のテストは、実際の `.emacs.d` の複製を前提とする。環境変数 `ELPRELOAD_TEST_DOTFILES` に、そのディレクトリ（読み取り専用で使い、テストは一時ディレクトリへ複製してから実行する）を指定する。ディレクトリがない環境では、それらのテストは skip される。評価スクリプトを実行する 3 件のテストは、PowerShell 7（`pwsh`。`bash scripts/setup-pwsh.sh` で導入できる）がない環境で skip される。


## 設計・調査・テストドキュメント

- Windows 起動ボトルネックと高速化原理: [docs/windows-startup-bottleneck_ja.md](./docs/windows-startup-bottleneck_ja.md)
- 技術仕様書: [docs/technical-specification_ja.md](./docs/technical-specification_ja.md)
- テスト設計・等価性評価の詳細: [docs/testing-and-equivalence_ja.md](./docs/testing-and-equivalence_ja.md)


## ライセンスと AI 支援

- __ライセンス__: GNU General Public License 第 3 版以降（SPDX 識別子: `GPL-3.0-or-later`）。全文は [LICENSE](./LICENSE) を参照する
- __AI 支援__: 本プロジェクトの作成には Antigravity（`Gemini 4 Neon`）と Claude（`claude-opus-5-5`）の支援を用いている
