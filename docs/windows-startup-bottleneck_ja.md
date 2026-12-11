# Windows 版 Emacs の起動ボトルネックと `elpreload` の高速化原理

[English](./windows-startup-bottleneck.md) | 日本語


## 概要

Windows 版 GNU Emacs の起動が遅くなる主因は、Emacs のシングルスレッド Lisp 評価ループが起動時に数百個の個別ファイル（`elpa/` パッケージや自作ライブラリ）を __逐次（シーケンシャル）__ に探索・オープン・読込するためである。
Emacs 27.1 以降には Portable Dumper（`emacs.pdmp`）が標準搭載されているが、含まれるのはビルド時に組み込まれた標準 Lisp ライブラリに限られる。 [^1]
ユーザ環境で導入したパッケージ群は起動ごとにディスクから個別に読み込まれ、Windows のファイルシステムフィルタ層および同期リアルタイムウイルス対策スキャンの負荷がファイル数分だけ直列に積み上がる。

`elpreload` は、起動時に読み込まれる Emacs Lisp ライブラリ群を単一のバイトコンパイル済みファイル（`preload.elc`）へ事前集約する。
次回起動時は `preload.elc` を 1 回だけディスクから読み込んで全モジュールのサンクをメモリへ登録し、後続の `require`・`load`・`autoload` をディスク I/O なしのメモリ内評価へ切り替えることで、ファイルオープン・フィルタ通過・同期スキャンの回数を大幅に削減する。


## 通常起動と `elpreload` 導入時の処理シーケンス比較

Emacs の `init.el` 評価はシングルスレッドかつ同期的に進行するため、ある `require` / `load` / `autoload` のファイル探索・オープン・スキャン・読込・評価が完了するまで次の処理へ進めない。
そのため、1 ファイルあたりの I/O 遅延は並列化されず、起動時ロード数 N に比例して総起動時間（実経過時間）へ直列に加算される。


### 通常起動（`elpreload` なし）の処理シーケンス

```mermaid
sequenceDiagram
    autonumber
    participant Init as init.el
    participant Emacs as Emacs Lisp/C
    participant Flt as Windows FltMgr.sys
    participant Def as Microsoft Defender
    participant Disk as NTFS / Win32

    Note over Init,Disk: シングルスレッドで数百個のライブラリを 1 件ずつシーケンシャルに読み込む
    loop 起動時ロード対象 N モジュール（例 200〜300 件以上）を直列処理
        Init->>Emacs: require / load / autoload
        loop load-path 各ディレクトリ x 拡張子候補 .elc / .elc.gz / .el / .el.gz
            Emacs->>Flt: ファイル存在確認・オープン要求
            Flt->>Disk: ディレクトリ走査 / ファイル検索
            Disk-->>Emacs: 未検出なら次の候補へ
        end
        Emacs->>Flt: 該当 .elc / .el のオープン要求
        Flt->>Def: 事前コールバック（同期リアルタイム保護）
        Def->>Def: 同期スキャン実行（Open now, scan now）
        Def-->>Flt: スキャン完了
        Flt->>Disk: NTFS から実ファイル読込
        Disk-->>Flt: ファイルデータ
        Flt-->>Emacs: 事後コールバック完了・データ返却
        opt Native Compilation 有効かつ .eln が存在する場合
            Emacs->>Flt: LoadLibraryW で対応 .eln DLL を個別オープン
            Flt->>Def: 同期スキャン実行
            Def-->>Flt: スキャン完了
            Flt->>Disk: DLL マッピング
            Disk-->>Emacs: モジュールハンドル返却
        end
        Emacs->>Emacs: フォーム評価・provide 登録
        Emacs-->>Init: 完了後、次のモジュールへ進む
    end
```


### `elpreload` 導入時（2 回目以降の起動）の処理シーケンス

```mermaid
sequenceDiagram
    autonumber
    participant Init as init.el
    participant Emacs as Emacs Lisp/C
    participant Flt as Windows FltMgr.sys
    participant Def as Microsoft Defender
    participant Disk as NTFS / Win32

    Note over Init,Disk: 単一集約ファイル preload.elc を 1 回だけ読み込み、以降はメモリ内で完結する
    Init->>Emacs: (elpreload-boot)
    Emacs->>Flt: preload.elc を 1 回だけオープン要求
    Flt->>Def: 事前コールバック（同期スキャン 1 回のみ）
    Def-->>Flt: スキャン完了
    Flt->>Disk: NTFS から preload.elc を一括読込
    Disk-->>Emacs: 単一ファイル読込完了
    Emacs->>Emacs: 全モジュールのサンクをメモリ内ハッシュ表へ登録（未評価）
    Emacs-->>Init: 起動中限定ディスパッチを装着して返却

    loop 以降の全 require / load / autoload（元の評価順序を維持）
        Init->>Emacs: require / load / autoload
        Emacs->>Emacs: メモリ内ハッシュ表からサンクを引いて即座に評価（ディスク I/O ゼロ）
        Emacs-->>Init: 完了
    end

    Note over Init,Emacs: emacs-startup-hook でディスパッチとサンク表を完全解放
```


### 構造比較の要点

| 観点               | 通常起動（`elpreload` なし）            | `elpreload` 導入時（バンドル対象）  |
|--------------------|-----------------------------------------|-------------------------------------|
| 読込単位           | モジュール単位の個別ファイル（N 回）    | 単一ファイル `preload.elc`（1 回）  |
| パス・拡張子探索   | ロードごとに `load-path` × 拡張子走査  | メモリ内ハッシュ表で `O(1)` 照合    |
| フィルタ / AV 通過 | ファイルオープンごとに N 回直列発生     | `preload.elc` オープン時の 1 回のみ |
| 評価タイミング     | 元の `require` / `load` / `autoload` 点 | 元の呼出点と完全同一                |
| 起動後の常駐負荷   | なし                                    | 起動中のディスパッチは全解放（※）  |


※ 既定では、自動追従用の `after-save-hook` とパッケージマネージャへの advice が残る。`elpreload-watch-after-save` と `elpreload-hook-package-managers` を `nil` にすると残らない。


## Windows で個別ファイル読込がボトルネックになる 3 要因

### 1. `emacs.pdmp` の適用範囲と `load-path` × 拡張子候補の乗算探索

GNU Emacs 27.1 以降では Portable Dumper（`emacs.pdmp`）がビルド時に `loadup.el` で組み込まれた標準 Lisp ライブラリ群をダンプし、起動時に高速復元する。 [^1]
しかし、ユーザが `elpa/` に導入したパッケージや自作ライブラリは `emacs.pdmp` に含まれないため、起動ごとに通常の Lisp ロード経路で個別に読み込まれる。

Emacs の `require`・`autoload`・`load` は内部で共通の `load` 関数を呼び出し、相対ライブラリ名を `load-path` の各ディレクトリから先頭順に探索する。 [^2] [^3]
各ディレクトリでは `get-load-suffixes` が返す拡張子候補を順に試行する仕様であり、Auto Compression モード有効時の既定候補は `(".elc" ".elc.gz" ".el" ".el.gz")`（さらに `must-suffix` が `nil` なら `""` と `".gz"`）となる。 [^4]
また、`load-prefer-newer` が非 `nil` の場合は最初の一致で探索を止めず、全拡張子候補を検査して最新ファイルを選ぶ。 [^4]

`package.el` は `elpa/` 配下のインストール済みパッケージごとに個別ディレクトリを `load-path` へ追加するため、パッケージ数が増えるほど「起動時に読み込むファイル数」と「1 回のロードあたりの `load-path` 走査・存在確認回数」が乗算的に増加する。


### 2. Windows のミニフィルタスタックと NTFS 上の同期リアルタイムスキャン

Windows ではアプリケーションのファイル I/O 要求が直接ファイルシステムドライバ（NTFS 等）へ届くわけではない。
カーネルモードの Filter Manager（`FltMgr.sys`）が対象ボリュームのファイルシステム I/O スタックへ接続され、登録されたミニフィルタドライバ（ウイルス対策・バックアップ・暗号化・クラウド同期等）を高度（altitude）順に呼び出す構造になっている。 [^5]
具体的には、1 回のファイル I/O ごとに `FltMgr.sys` が登録済みミニフィルタの事前コールバック（preoperation callback）を高高度から低高度の順で呼び出してから下位ドライバへ転送し、完了時には事後コールバック（postoperation callback）を逆順（低高度から高高度）で呼び出す。 [^5]

さらに、ウイルス対策フィルタ（`FSFilter Anti-Virus` 高度帯 `320000-329999`）のうち、Windows 標準の Microsoft Defender ウイルス対策は、通常の NTFS ボリューム（システムドライブ `C:` や `D:` 等）において __同期型のリアルタイム保護モード（"Open now, scan now"）__ で動作する。 [^6] [^7]
Microsoft の公式ドキュメントでは、同期型リアルタイム保護はファイルを開く操作の処理中に同期的にスキャンを実行する挙動と明記されており、これがパフォーマンスへ影響することが示されている。 [^6]

実際、Microsoft は多数の小ファイルを扱う開発者ワークロードの I/O 遅延を軽減するため、ReFS ベースの __Dev Drive__ を導入した。 [^7]
Dev Drive では既定でウイルス対策以外のフィルタを無効化し、信頼済み Dev Drive 上に限り Microsoft Defender を非同期のパフォーマンスモード（"Open now, scan later": ファイルオープン完了後へスキャンを遅延）へ切り替える仕組みを採っている。 [^6] [^7]
一方で、通常の NTFS ボリュームは Defender パフォーマンスモードの対象外であると明記されている。 [^6]

したがって、標準的な Windows の NTFS 環境で Emacs が起動時に数百個の `.el`・`.elc`・`.eln` ファイルを逐次オープンすると、1 ファイルごとに `FltMgr.sys` 経由のミニフィルタコールバック群と同期リアルタイムスキャンの遅延が積み上がる。


### 3. Native Compilation（`.eln`）でも解消しないモジュール単位の DLL ロード

Native Compilation（`libgccjit` によるネイティブコード化）を有効にしても、起動時のファイルオープン回数に起因するボトルネックは自動的には解消しない。

まず、Native Compilation 有効時の `load` は、`load-path` 上で `.elc` ファイルを見つけたあとに対応する `.eln` ファイルを探して読み込む順序をとる。 [^2]
次に、各 `.eln` ファイルはプラットフォーム固有の共有ライブラリ（Windows では `.dll` に相当）であり、単一アーカイブへ結合されるわけではない。 [^8]
GNU Emacs の C 実装では、`src/comp.c` が `src/dynlib.c` の `dynlib_open_for_eln` を呼び出し、Windows 上で `.eln` ファイルをモジュールごとに Win32 の `LoadLibraryW` API で個別にロードする。 [^9] [^10]

ネイティブコード化により Lisp 関数の CPU 実行速度はバイトコード比で通常 2.5〜5 倍に向上する [^8] が、起動時に多数の `.eln` を個別 DLL として開く構成では、ファイルオープン・DLL マッピング・セキュリティ検査がモジュール数分だけ発生する点は変わらない。


## `elpreload` の高速化メカニズムと実測結果

### なぜ単一集約（Lazy-Thunk Bundling）が効くのか

`elpreload` は Emacs C 層のヒープダンプ（`emacs.pdmp`）を作り直すのではなく、Lisp 層で起動時に実際に読み込まれるモジュール群のバイトコード（`.elc` 相当）を 1 個の `preload.elc` へ集約する。
通常の「全ファイルを先頭で一括 `eval` する結合」と異なり、各モジュールのコンパイル済みフォームを未評価のサンクとしてメモリ内ハッシュテーブルへ登録し、後続の `init.el` や `after-init-hook` が元の順序で `require`・`load`・`autoload` を呼んだ瞬間にメモリ内で評価する（Lazy-Thunk Bundling）。

この方式により、以下の 2 点を両立する。

1. __OS 境界越えの I/O 回数を N 回から 1 回へ圧縮__: `preload.elc` のオープン 1 回で全バンドル対象モジュールをメモリへ取り込むため、バンドル対象のファイルオープンに伴う `FltMgr.sys` 通過・Defender 同期スキャン・NTFS 読込が起動あたり 1 回に集約される。`require` と Lisp からの `load` は `load-path` の探索も省く。C 実装の `autoload` 経由の読込は、`openp` が `load-path` の手前のディレクトリを探索したうえで、`.elc` のパスがハンドラに一致した時点でメモリから供給する。
2. __Vanilla と同一の評価順序を維持__: `init.el` の途中で変数を設定してからパッケージを読み込む構成や、フック登録順序に依存する設定を壊さずに高速化できる。詳細なバイナリ構造およびディスパッチ仕様は [技術仕様書](./technical-specification.md) を参照する。


### Windows 実機での対照実験結果

Windows GNU Emacs 31.1 GUI 環境（Native Compilation 有効、`package-quickstart` 有効）で、本番 `init.el` を変更しないオーバーレイ対照実験（未導入 Vanilla 0 行 対 `elpreload` 3 行追加、各条件でウォームアップ 1 回＋本計測 5 回、2026-12-09 に計測）を実施した結果は次のとおりである。

| 計測指標                         | 未導入（Vanilla） | `elpreload` 導入時 | 変化                |
|----------------------------------|-------------------|--------------------|---------------------|
| 実ディスク読込回数               | 271 回            | 25 回              | -246 回（-90.8%）   |
| `init.el` 実行時間（中央値）     | 1,175.8 ms        | 748.8 ms           | -427.0 ms（-36.3%） |
| 総起動時間（実経過時間・中央値） | 1,554.3 ms        | 1,115.9 ms         | -438.4 ms（-28.2%） |

導入後の実ディスク読込回数が 0 ではなく 25 回残るのは、`(elpreload-boot)` 呼び出し前に実行される `early-init.el`・`package-quickstart` の読込・Emacs 本体初期化の読込に加え、バンドル対象外に除外したモジュール（`.eln` 実行を維持したい機能やデータファイル等）が引き続き通常どおり読み込まれるためである。
各ファイルの内訳は、この計測では集計していない。

短縮するのはファイルの読込にかかる時間である。導入後の総起動時間 1,115.9 ms のうち、`init.el` 実行時間が 748.8 ms（`preload.elc` の読込 167.2 ms を含む）を占める。残りは、プロセス起動・GUI フレームの作成・`after-init-hook` などで、導入の有無で変わらない。
計測手順および全 `obarray` 等価性検証の詳細は [テスト設計・等価性評価](./testing-and-equivalence_ja.md) を参照する。


## 参考文献

[^1]: Free Software Foundation, "Building Emacs — GNU Emacs Lisp Reference Manual", <https://www.gnu.org/software/emacs/manual/html_node/elisp/Building-Emacs.html>（閲覧日: 2026-12-06、原典 `doc/lispref/internals.texi` emacs-30 ブランチと照合）
[^2]: Free Software Foundation, "How Programs Do Loading — GNU Emacs Lisp Reference Manual", <https://www.gnu.org/software/emacs/manual/html_node/elisp/How-Programs-Do-Loading.html>（閲覧日: 2026-12-06、原典 `doc/lispref/loading.texi` emacs-30 ブランチと照合）
[^3]: Free Software Foundation, "Library Search — GNU Emacs Lisp Reference Manual", <https://www.gnu.org/software/emacs/manual/html_node/elisp/Library-Search.html>（閲覧日: 2026-12-06、原典 `doc/lispref/loading.texi` emacs-30 ブランチと照合）
[^4]: Free Software Foundation, "Load Suffixes — GNU Emacs Lisp Reference Manual", <https://www.gnu.org/software/emacs/manual/html_node/elisp/Load-Suffixes.html>（閲覧日: 2026-12-06、原典 `doc/lispref/loading.texi` emacs-30 ブランチと照合）
[^5]: Microsoft Learn, "Filter Manager Concepts", <https://learn.microsoft.com/en-us/windows-hardware/drivers/ifs/filter-manager-concepts>（閲覧日: 2026-12-06）
[^6]: Microsoft Learn, "Protect Dev Drive using performance mode", <https://learn.microsoft.com/en-us/defender-endpoint/microsoft-defender-endpoint-antivirus-performance-mode>（閲覧日: 2026-12-06）
[^7]: Microsoft Learn, "Set up a Dev Drive on Windows 11", <https://learn.microsoft.com/en-us/windows/dev-drive/>（閲覧日: 2026-12-06）
[^8]: Free Software Foundation, "Native Compilation — GNU Emacs Lisp Reference Manual", <https://www.gnu.org/software/emacs/manual/html_node/elisp/Native-Compilation.html>（閲覧日: 2026-12-06、原典 `doc/lispref/compile.texi` emacs-30 ブランチと照合）
[^9]: Free Software Foundation, GNU Emacs `src/dynlib.c` (`dynlib_open` / `dynlib_open_for_eln`), <https://github.com/emacs-mirror/emacs/blob/emacs-30/src/dynlib.c>（閲覧日: 2026-12-06）
[^10]: Microsoft Learn, "LoadLibraryW function (libloaderapi.h)", <https://learn.microsoft.com/en-us/windows/win32/api/libloaderapi/nf-libloaderapi-loadlibraryw>（閲覧日: 2026-12-06）
