---
name: inbox-capture
description: Chromeウィンドウを選択して全タブのURLを取得し、記事を要約してInkdropのinbox当日まとめノート（inbox YYYY-MM-DD）にセクションとして追記し、各記事に読了判定（即読了/要約で十分/後で読む）を付ける。URL を引数で直接渡すことも可。同日2回目以降は既存ノートに追記。「タブを inbox に入れて」「今日の記事をまとめて」を頼まれたら使う。日次運用想定（macOS + Chrome 専用）。
---

# inbox-capture

Chrome ウィンドウから URL を取得し、記事を fetch して要約し、Inkdrop の inbox ノートブックの **当日まとめノート**（`inbox YYYY-MM-DD`）に追記する。入力は不要（起動後にウィンドウを選ばせる）。特定 URL を直接処理したいときだけ引数で渡す。

一般的な sandbox / `gh` 優先 / `$TMPDIR` で sandbox 判定しない、等の罠は CLAUDE.md の該当ルールに従う。本 skill はそれらの **inbox 固有の現れ方**だけを各所に書く。

## 前提: Inkdrop MCP の呼び出し方針

1Password（`op run`）の認証が走るため、CLI ごとに呼び出し方を確認してから始める。

- **全 CLI 共通（Claude Code / Codex / Antigravity）**: 起動時に Inkdrop MCP を登録しない（`~/dotfiles/.mcp.json` は空、Codex は `enabled = false`、Antigravity は `antigravity mcp enable inkdrop` しない）。登録すると CLI 起動ごとに `op run` が走って 1Password の承認が出る（Claude Code は 1 起動で接続を 2 本張り 2 回）うえ、承認と `npx` 解決が 30 秒に収まらず `CONNECT_TIMEOUT` で結局使えない（2026-11 の MCP ログで確認）。代わりに MCP サーバーの stdio へ JSON-RPC を直接流す単発実行にする。`mcp__inkdrop__*` ツールは前提にしない。
  - 短いクエリ: `echo '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search-notes","arguments":{"keyword":"..."}}}' | op run --env-file=~/dotfiles/coding-agents/inkdrop.op.env -- npx --prefer-offline -y @inkdropapp/mcp-server`
  - 長いテキスト（ノート本文）は「1Password 認証爆発の防止」の `jq --rawfile` 形式を必ず使う。

`jq --rawfile` 経路は Antigravity 専用ではない。**どの CLI でも、既存本文が大きいノートへの追記はこの経路**（理由は Phase 2）。

## Phase 0: URL 取得

**引数で URL が渡されたら Phase 0 を飛ばす**: 1 行 1 URL でリストファイルに書き、それを系統A の `fetch-batch.sh` に渡す（ウィンドウ一覧は出さない）。以下は引数なしのとき。

1. ウィンドウ一覧: `~/dotfiles/coding-agents/skills/inbox-capture/scripts/list-windows.sh`（出力 `番号|ウィンドウID|タブ数|タイトル`）
2. 一覧をチャットに**全件そのまま**提示し、「どのウィンドウ（番号）を処理しますか？」と聞く。
3. 指定番号の行の**ウィンドウID**で `~/dotfiles/coding-agents/skills/inbox-capture/scripts/window-urls.sh <ウィンドウID>` を実行。

- **番号ではなく ID を渡す**: 番号は前面順（z-order）で、一覧取得後にユーザーがウィンドウを触るだけで別ウィンドウを指す（実例: 19 タブのつもりが別ウィンドウの 2 件が返った）。ID はウィンドウが閉じるまで不変。番号を渡すと「no Chrome window with id」で落ちる。
- **`window-urls.sh` を引数なしで実行しない**: fzf に落ちてターミナルを占有しフリーズする。番号は必ず聞いてから ID に引き直して渡す。回帰テストは `scripts/test-window-urls.sh`（osascript を stub。`TMPDIR` が書けない環境は `TEST_TMPDIR=<書ける場所>`）。
- **sandbox 下の osascript 失敗に注意**: 両スクリプトは内部で osascript を使う。sandbox では Apple Events がブロックされ「アプリケーションは実行されていません (-600)」という誤解を招くエラーになる。**これを Chrome 未起動と判断しない**。両スクリプトは settings.json の `sandbox.excludedCommands` で sandbox 外に出してある（`list-windows.sh*` / `window-urls.sh *`）。それでも -600 が出たら**除外パターンの不一致**を疑う: 照合はコマンド文字列の先頭に対して行われるので、`mkdir … && window-urls.sh` のような複合コマンドや別表記のパスでは外れる（単独で、SKILL.md 記載のパスどおりに呼ぶ）。また `*` なしの完全一致パターンは引数なし呼び出しにも効かなかった（実測）。それでも駄目なときだけ `dangerouslyDisableSandbox` を検討し、その後に未起動を疑う。
- **ウィンドウ一覧が空（exit 0 で出力なし）なら残留 playwright Chrome を疑う**: playwright MCP は `--user-data-dir=~/Library/Caches/ms-playwright-mcp/...` で別インスタンスの Chrome を起動する。残っていると AppleScript の宛先がそちらへ向き `count of windows` が 0 を返す（エラーにならない）。判別は `pgrep -f "ms-playwright-mcp/mcp-chrome"`、当たったら `browser_close` で閉じてから再実行する。**使ったブラウザは必ず `browser_close` で閉じる**（閉じ忘れは次回の Phase 0 を壊す。これが本 skill の browser_close 規定の正本）。
- macOS + Google Chrome 専用。

## Phase 1（並列）: fetch + 要約 ∥ 当日ノート準備

系統 A と B を**並列**に走らせる。MCP の起動コストを fetch の待ち時間で隠すのが狙い。

### 系統A: fetch → 要約 → 読了判定

**全 URL を 1 回のコマンドで並列 fetch する。URL ごとに `ax` / `gh` を個別 Bash 呼び出ししない。**

```bash
~/dotfiles/coding-agents/skills/inbox-capture/scripts/fetch-batch.sh -o <出力ディレクトリ> <URLリストファイル>
```

- **理由（実測）**: 遅さの原因は `ax` ではなく往復回数。個別呼び出しは 12 件で 35 tool use / 257 秒、一括並列は **6 秒 / 1 tool call**。`ax` をやめず往復を畳む。
- 出力は `manifest.tsv`（`idx / kind / status / title / path / url`）+ URL ごとの `NNN.md` / `NNN.pdf`。
- **セクション見出しは `title` 列をそのまま使う。記事タイトルを自分で作文しない**（HTML はページの `<title>`、それ以外は本文の先頭見出し）。`title` が空のときのフォールバック: **PDF** は1ページ目の表題、**HTML / GitHub** は本文の先頭見出し。要約は出力ファイル群を **Read で並列に読んで**行う（PDF は Read の `pages` 引数。10 ページ超は `pages` 必須・1回最大20。全ページは読まない）。

`status` の意味と対応:

| status | 意味 | 対応 |
|---|---|---|
| `ok` | 本文取得済み・打ち切りなし | 要約へ |
| `partial` | ax が「N more result(s) hidden」を報告＝**末尾が欠けている** | `-b` を上げて該当 URL だけ取り直す（結論は末尾に多い） |
| `empty` | 取得はできたが本文が空（JS 描画 SPA） | **playwright / chrome-devtools でスナップショットを取り自分で抽出・要約**（`.playwright-mcp/` に残るが gitignore 済み。使ったら Phase 0 のとおり `browser_close`）。WebFetch は playwright も使えないときの最終手段 |
| `failed` | 取得失敗。理由は `NNN.err` | 下記「取得失敗の扱い」 |

- **`status` は自動検出の下限であって十分性の保証ではない**。`ok` でも本文が薄いなら `empty` と同じエスカレーション（playwright）に載せる。判断するのは status でなく読んだ自分。
- 主な引数: `-b <budget>`（HTML の `ax --budget`、既定 6000）/ `-j <並列数>`（既定 8。429 が出るホストは下げる）/ `-o <出力先>`。URL は 1 回で何件でも可（制御するのは同時接続数）。
- **`fetch-batch.sh` は URL の種類によらず常に `dangerouslyDisableSandbox` を付けて実行する**。sandbox 内では ① ネットワーク許可リスト外のホストが proxy に拒否され、`NNN.err` に `403 not in this command's allowed_domains` と出る（**サイトの 403 ではない**。実測: 非 GitHub の 2 件が全滅）② `~/.config/gh` の読み取りが拒否され `gh` が全滅する（404 でも認証切れでもない）。どちらも sandbox 起因なので「取得失敗」に積まない。sandbox 外での実行が拒否されたら、`.err` に出たホストを Bash の `allowed_domains` に並べて取り直す（条件を変えた取り直しで、再試行に当たらない）。inbox 固有の注意:
  - **`sandbox.excludedCommands` の `gh *` は効かない**: 照合はコマンド先頭に対してで、`fetch-batch.sh` の**内部から**呼ばれる `gh` は sandbox の外に出ない。スクリプト自体が除外対象でない限り「`gh *` があるから大丈夫」の根拠にしない。
  - **`dangerouslyDisableSandbox` が拒否されたら sandbox 内で走らせて終わりにしない**: GitHub 系だけ静かに失敗する。① GitHub 系 URL を別リストに分け `gh` で取り直す（`gh` 単体なら `excludedCommands` の `gh *` が効く）② それも拒否ならユーザーに permission 追加を求める、の順で対応し、**取れなかった旨を必ず報告する**。

**振り分け規則**（スクリプトが URL から自動判定。`--plan <URL>` で判定だけ確認、回帰テストは `scripts/test-fetch-batch.sh`）:

| ファミリ | 判定 | 取得手段 |
|---|---|---|
| GitHub 系 | `github.com` / `gist.github.com` / `raw.githubusercontent.com` の**全パス** | `gh`（repo ルート→readme、blob/tree→contents、gist→`gh gist view`、issues/pull/releases/discussions→対応コマンド。未対応パスも最も近い `gh api` に落とす） |
| PDF | `.pdf` 終端、または本文が `%PDF-` で始まる（**content-type で判定**） | `ax -o` で保存 → Read の `pages` |
| その他 HTML | zenn / Qiita / ニュース等 | `ax --md` |

ファミリで判断し既知ホストの列挙で判断しない（列挙だと未掲載サブパスが未定義になる）。**GitHub 系を `gh` 以外で取ると本文が薄くなり週次判定を誤らせる。**

**取得失敗の扱い**（正本。系統A の `failed` とタイムアウト節はここを参照）: 4xx / 5xx / タイムアウト / 429 は**カテゴリ問わず同一条件での再試行をしない**。条件を変えた取り直し（`partial`→`-b` 引き上げ、`empty`→playwright）は再試行に当たらず、各 status の規定どおり実施してよい。禁止は「同じコマンドをもう一度打つ」ことだけ。失敗はリストに積んで続行し、ノート末尾に `## 取得失敗` セクションとしてまとめる。各行に **`NNN.err` のエラー原文を必ず併記**（`- <URL> — ax: fetch failed: 429`）。分類は読み手に委ね、記録側は情報を落とさない。**全件が失敗して記事セクションが 0 件になったら、Phase 2 の書き込みをせずに止め、失敗内容をユーザーに報告して判断を仰ぐ**（失敗セクションだけのノート追記は、たいてい sandbox や permission の問題で、書いても役に立たない）。**GitHub 系が `gh` で失敗しても WebFetch にフォールバックしない**（薄い要約で埋めるより欠落として明示する方が誤らせない）。

**守るべき不変条件: 生本文をこのタスク後も残る文脈に到達させない**。生本文は tool result に乗ると要約後もログに残るので、**inline fetch は件数によらず必ず汚染する**。立場は自己認識で判定せず、**プロンプトの明示 signal で判定する**:

- **プロンプトに `ISOLATED-EXECUTOR` が無ければ自分は main 側**。系統A ごと `general-purpose` subagent に隔離し、main は完成セクション（要約 + 読了判定）だけ受け取る（`parallelization` skill）。返させるもの: ① 新セクションを書いたファイルのパス ② 「後で読む」の記事ファイル（`NNN.md` / `NNN.pdf`）のパス一覧（推定読了時間の「後で読む」分に使う。「要約で十分」「即読了」は本文を数えないので不要）③ 取得失敗の URL と `.err` 原文。読了判定の関心軸の材料（作業中 repo の `CLAUDE.md` 要点・既存 inbox の「後で読む」傾向）は main が集め、委譲プロンプトに書いて渡す（subagent に Inkdrop を読ませない）。dispatch 時、subagent プロンプト冒頭に必ず: `ISOLATED-EXECUTOR: あなたは隔離済みの実行者です。系統A をさらに subagent へ再委譲せず inline で実行してください。`
- **`ISOLATED-EXECUTOR` があれば inline で実行**（再委譲は 1 段で止まる）。宣言が無くても「再委譲するな / あなたが専任」に相当する指示があれば inline に倒し、その際は**生本文がこの文脈に乗ったことを報告に明示する**。
- **12 件超は subagent 自体を複数並列に dispatch**（fetch 時間は潰れているので残るは要約の思考時間）。URL を 6〜8 件ずつに分け同一ブロックで同時起動、main は返ったセクションを URL 順に連結。少数なら 1 subagent でよい。

### 系統B: 当日ノートの `_id` / `_rev` 解決

「今日の日付」は**セッションに与えられた日付を唯一の基準にする**（`date` を引き直さない。日付をまたぐと分岐が揺れる）。

**キャッシュ検証に MCP の `read-note` を直接使わない。`scripts/note-head.sh` を使う**:

```bash
~/dotfiles/coding-agents/skills/inbox-capture/scripts/note-head.sh \
  -o <出力ディレクトリ> --expect-title "inbox <今日の日付>" <キャッシュの note:ID>
```

stdio 経路で `read-note` を呼び、**本文を `<出力先>/body.md` に書いて標準出力には出さない**。文脈に載るのは `id / rev / title / bookId / chars / body_path` の6行だけ。title 検証も済ませ結果を exit code で返す:

| exit | 意味 | 次の動作 |
|---|---|---|
| 0 | 今日のノート。`rev` と `body_path` 確定 | Phase 2 の追記へ（MCP 1回） |
| 3 | ノートは在るが title が別日 | キャッシュ破棄し 2b へ |
| 4 | ノートが無い（404 / not_found） | キャッシュ破棄し 2b へ |
| 5 | 呼び出し未完了（タイムアウト / 認証 / 接続断） | **キャッシュを破棄しない**。1回だけ再試行、駄目なら中断してユーザーに報告 |
| 2 | 引数エラー | 呼び出しを直す |

- **`read-note` を直接呼ぶと既存本文が丸ごと文脈に載る**（当日ノートは 20 件で 60,000 字超。以降の作業が潰れる。実測 23,743 字浪費）。title を確かめたいだけなら本文は要らない。**`--expect-title` を省略しない**（`read-note` の成功は「今日のノート」を保証しない。ノートは削除されず残り続ける）。1Password が走るため sandbox 外で実行（`dangerouslyDisableSandbox`）。

キャッシュが無い / 破棄した場合（2b）: `search-notes` で `book:inbox title:"inbox YYYY-MM-DD"` を検索 → ヒットなら `_id` をキャッシュ保存し `note-head.sh` で本文と `_rev` を取得 / ミスなら新規作成扱い（`list-notebooks` で bookId を解決し Phase 2 で create-note）。回帰テストは `scripts/test-note-head.sh`（MCP を stub。オフライン・認証なし。`TMPDIR` が書けない環境は `TEST_TMPDIR=<書ける場所>`）。

## Phase 2（1回のみ）: 一括書き込み

Phase 1 で揃った全セクションをまとめて当日ノートに書く。**MCP 呼び出しは 1 回だけ**。

- 新規作成: `create-note`。**`status: "active"` を必ず指定**（省略すると `none` になり表示されない）。作成された `_id` を `~/.cache/inbox-capture/today-note-id` に保存する（**キャッシュ書き込みは sandbox 内で失敗**する＝`~/.cache` は書き込み許可外。`dangerouslyDisableSandbox` を付ける。恒久対策は settings.json の `sandbox.filesystem.allowWrite` に `~/.cache/inbox-capture` を追加、設定済み）。
- 追記: `update-note`。**引数はノートの配列 `notes` で包む**（複数ノート一括更新の形。直下に `_id` 等を置くと `expected array, received undefined at notes` で弾かれる。2026-11 時点の `@inkdropapp/mcp-server`）。各要素は `_id` / `_rev` / `body` / `title` / `bookId` / `status: "active"`（`noteId` ではない。`id` / `rev` / `title` / `bookId` は `note-head.sh` の出力をそのまま使う）。例: `jq -nc --rawfile body <連結先> --arg id <id> --arg rev <rev> --arg t "<title>" --arg b <bookId> '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"update-note","arguments":{"notes":[{"_id":$id,"_rev":$rev,"body":$body,"title":$t,"bookId":$b,"status":"active"}]}}}'`。応答も配列で、各要素の `ok` / `rev` を確認する（各ノートは独立に保存され、1 件の失敗は他をロールバックしない）。引数エラーが出たら推測で直さず `tools/list` の `inputSchema` を見る（`jq -nc '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'` を同じ stdio 経路に流す）。**既存本文を絶対に消さず末尾にセクションを追加するだけ**。
  - **既存本文が大きいときは MCP の `body` 引数を使わない**: `update-note` は body 全文を引数に取り、既存本文（20 件で 60,000 字超）を main の文脈に載せてしまう。この規模では**全 CLI 共通で** `jq --rawfile` + stdio 経路（下記）を使う。
  - **連結はファイル上で行う**: 新セクションだけをファイルへ書き、追記なら `{ cat <body_path>; printf '\n'; cat <新セクション>; } > <連結先>`、新規作成なら `{ printf '# inbox <今日の日付>\n\n'; cat <新セクション>; } > <連結先>` で作って `jq -nc --rawfile body <連結先>` に渡す（既存本文の末尾が改行で終わるかは読まずに分からないので、区切りの改行を必ず挟む）。`body_path` は `note-head.sh` が書いた既存本文で**一度も文脈に載っていない**。文脈に置くのは追記する新セクションだけ。
  - **連結先に `reading-time.sh apply` をかけてから `jq` に渡す**（新規作成時も同じ）。既存本文を文脈に載せずに冒頭行だけ書き換えられる唯一の経路。詳細は「推定読了時間」。
- **`bookId` は inbox ノートブックの実 `_id`**（例 `book:51GBqxKj`。`^(book:|trash$)` 必須で表示名 `inbox` や `book:inbox` では通らない。`list-notebooks` の `name == "inbox"` から引く）。混同注意: `search-notes` の `book:inbox` は**表示名フィルタ**でそのまま使える。実 `_id` を要求するのは `create-note` / `update-note` の `bookId` だけ。
- **タグは付けない**（週次で「育てる」判定して昇格したときだけ）。日次ノートの既読管理も**タグではなく `status`** で行う——ユーザーがその日の分に目を通したら `completed` にする運用なので、作成時の `active` は「未読」を意味する。タグを状態管理に使うと `notebooklm-judge` の全タグ走査に偽の昇格候補として出てくる。

## ノート本文のフォーマット

```markdown
# inbox 2026-05-02

> 推定読了時間: 今日 約 6 分（要約 8 本）/ 後で読む 約 36 分（要約 + 記事 4 本）

## [記事タイトル1]

- URL: https://...
- 読了判定: 要約で十分 / 後で読む / 即読了

### 要約

[5〜10行。読み返して「なぜ保存したか」「何が書かれているか」が両方分かる粒度]

### メモ



---

## [記事タイトル2]
...
```

- 冒頭の `> 推定読了時間:` 行は**手書きせず `reading-time.sh` に生成・更新させる**（下記「推定読了時間」）。
- **要約は散文のみ。Mermaid 図・表は使わない**（`note-taking` skill は図を勧めるが、**日次要約ではこの skill が優先**。理由: 5〜10 行方針と衝突。図解は週次で「育てる」判定を受けて個別ノート化するとき）。
- **ノート間リンクは `[タイトル](inkdrop://note/<id>)`**（`note:` プレフィックスを落とす。`[[wiki-link]]` 記法は無い。詳細は `note-taking` skill）。
- 要約の粒度は 5〜10 行（「何が書かれているか」+「なぜ気になるか」）。長大な記事も**要約だけで完結する量**に留める（深読みは週次）。
- `### メモ` は**ユーザー専用欄**。取得上の注記・関連づけ・読了判定の理由などをClaudeが書き込むことはせず、常に空欄で出力する。人間が後から自由に書き込む欄なので、**追記時に既存のメモを消さない**。

## 読了判定

日次の時点で読むかを決める。**「即読了」と「要約で十分」はここで完了**し週次で再判定しない。「後で読む」だけが週次の対象。

**関心軸を先に判定する**（分量軸と同時に見ると、短くて関心の中心にある記事がどちらにも当てはまる）:

1. **深読みして知識化したいか？** → Yes なら**分量に関わらず「後で読む」**。「誰の関心か」の参照元は、作業中リポジトリの `CLAUDE.md` と `.claude/plans/` の進行中タスク、既存 inbox で「後で読む」が付いた記事の傾向。推定であり誤ることもあるが、`### メモ` には書かず判定結果だけ残す（週次で人間が覆せる）。
2. No のときだけ分量で振る → その場で読み切れた量なら「即読了」、そうでなければ「要約で十分」。

| 判定 | 目安 | 週次 |
|---|---|---|
| 即読了 | 取得本文 5,000 字以下でその場で読み切れた | 対象外（完了） |
| 要約で十分 | 取得本文 5,000 字超・関心の周辺・概観で足りそう | 対象外（完了） |
| 後で読む | 関心の中心・深読みで知識化したい | weekly-review で 育てる/捨てる |

字数は**取得した本文**（`NNN.md`）で測る（原文の長さは手元にない。明らかなナビゲーション・リンク列は差し引いて見てよく、効くのは 5,000 字の境界付近だけ）。GitHub の README やツール紹介ページは通常の記事として扱う。**`wc -m`（文字数）を使い `wc -c`（バイト数）と混同しない**（日本語は 1.7〜2.2 倍ずれ判定が1段狂う）。**PDF は `NNN.pdf` しか出ないのでページ数を代理指標に**（目安: 10 ページ以下で「即読了」相当）。非記事ページ（EC 商品一覧・検索結果・ダッシュボード等）は要約対象を**列挙の要点**（件数・分類・価格帯・在庫や締切）にし、分量軸は「一覧を見て判断が済むか」で読む。

## 推定読了時間

ノート冒頭（`# inbox YYYY-MM-DD` の直下）に、読了時間の推定を **2 つに分けて** 1 行置く。Phase 2 の連結後・MCP 送信前に刻む。

- **今日**: 「即読了」と「要約で十分」の**要約テキストだけ**。この 2 判定は要約で完結するので、記事本文は数えない。
- **後で読む**: 「後で読む」の**要約 + 記事本文**。週次で育てる/捨てるを決める前に実際に読む分。

1. 振り分け: **今回書く記事セクションだけ**を渡す（`## 取得失敗` は判定行が無いので自動で除外される。判定行はあるが 3 判定のどれでもないセクションがあると、そのセクション名を出して exit 2 で止まる）→ `~/dotfiles/coding-agents/skills/inbox-capture/scripts/reading-time.sh split <新セクション.md> <出力ディレクトリ>`。`today.md` / `later.md` が書かれ、標準出力は `<today の本数> <later の本数>`。
2. 今日分: `estimate <出力ディレクトリ>/today.md`
3. 後で読む分: `estimate <出力ディレクトリ>/later.md <「後で読む」の NNN.md / NNN.pdf...>`（要約と本文を 1 回で足す）
4. 刻む: 同 `apply --today <分> --today-count <today の本数> --later <分> --later-count <later の本数> <連結先>`（更新後の行を標準出力に返す）

- **`apply` は既存行に加算する（置換しない）**。同日 2 回目以降も渡すのは**今回増えた分だけ**でよい。行が無ければ `# ` 見出しの直下に挿入する。旧形式（`約 N 分（要約 N 分 + 記事 N 分 / N 本）`）の行が残っていたら**加算せず exit 2 で止まる**（今日 / 後で読むに分けられず、黙って誤集計するより落とす）。旧形式は 2026-11-29 以前に作ったノートにだけある。**黙って行を消して再実行しない**——消すとそれまでの分の時間が失われ、元の記事ファイルも残っていないので再計算できない。旧行を残すか消すかをユーザーに確認してから進める。
- 速度は CJK 500 字/分・英文 250 語/分。URL は数えない。時間は切り上げ。
- **スライドは「枚数 × 0.5 分」（`-s` で変更）、論文 PDF は 2 分/ページ（`-p`）**。スライド判定は自動で、次のどちらかに当たればスライド:
  - **URL がスライド系ホスト**: `speakerdeck.com` / `docs.google.com/presentation` / `slideshare.net` / `docswell.com` / `researchmap.jp/<user>/presentations/`。URL は記事ファイルと同じディレクトリの `manifest.tsv` から**ファイル名の番号（`NNN`）で引く**ので、後から同じ番号で取った添付 PDF（researchmap の発表資料など）も元の行の URL で判定される。テキスト（`.md`）は `slide_N.jpg` 等の画像リンクの種類数を枚数とし（speakerdeck の形式）、マーカーが無ければ文字数で数える（遅い側）。
  - **横向きの PDF**（1 ページ目の幅 > 高さ）。`pdfinfo` がサイズを返さなければ論文扱い。
  - **前提**: `estimate` には `fetch-batch.sh` の出力ファイルを**元の場所のまま**渡す（コピーや移動をすると `manifest.tsv` が引けず、文字数・論文扱いに戻る）。同じ番号で別ファイルを足すときは番号を変えない。
- **PDF のページ数は `pdfinfo`（poppler）で数える**。`mdls` は `$TMPDIR` が Spotlight 索引外で答えず、生バイト走査は PDF 1.5+ の圧縮ページツリーを取りこぼすので、どちらも fallback。**全滅したら 0 分にせず exit 2 で落ちる**（黙って合計から消えるより落ちる方が良い）。`brew install poppler`。
- 渡すファイルが 0 件でもエラーにならず `0` を返す（「後で読む」が 0 本の日・全件取得失敗の日）。
- 取得失敗した記事は本文が無いので、どちらの分にも本数にも入れない（`## 取得失敗` に残るので欠落は追える）。
- 回帰テストは `scripts/test-reading-time.sh`（オフライン・認証なし。`TMPDIR` が書けない環境は `TEST_TMPDIR=<書ける場所>`）。

## タイムアウト

- **fetch**: 10 秒（`fetch-batch.sh` が `ax -m 10` で強制。`gh` はタイムアウト指定なし）。リトライしない（「取得失敗の扱い」）。
- **MCP（stdio 単発実行、全 CLI 共通）**: 60 秒（`op run` 認証 + `npx` 起動を含む）。失敗時 1 回だけリトライ可。

## ⚠️ 1Password 認証爆発の防止

- **原因を直さずにリトライしない**: `op run` 経由のコマンドが失敗したとき（環境変数パスのミス、JSON フォーマットエラー、コマンドインジェクション警告など）、修正せず再実行を繰り返すとユーザーに大量の 1Password 認証ポップアップが出る。
- **JSON は `jq` で組み立てる**: 長い Markdown を MCP へ送るとき、シェルの文字列補間（`echo '{"body": "'$BODY'"}'`）や Python 迂回をしない。**必ず `jq -nc --rawfile body <ファイル>` でエンコードと 1 行化**。例: `jq -nc --rawfile body ./tmp.md '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"create-note","arguments":{"body":$body,"title":"inbox ...","bookId":"book:...","status":"active"}}}' | op run --env-file=~/dotfiles/coding-agents/inkdrop.op.env -- npx --prefer-offline -y @inkdropapp/mcp-server`
- **`No accounts configured for use with 1Password CLI.` は推測で手順を重ねる前に `op --debug account list` を見る**: `note-head.sh` の exit 5 で `read-note.err` にこれが出たら（`op account list` も空）、まず debug 出力に `Group Containers/2BUA8C4S2C.com.1password/...: operation not permitted` が無いか確認する。出ていれば macOS（27 以降）が `op` を実行するターミナルアプリのフルディスクアクセス欠如で 1Password アプリのデータ読み取りを拒否している——CLI 連携のオン/オフ・アプリ再起動・`op signin` では直らない。対処は「システム設定 → プライバシーとセキュリティ → フルディスクアクセス」に当該ターミナルアプリを追加して再起動（実例: macOS 更新後、アプリ側の設定を 3 回疑って空振りし、debug 1 行で特定）。切り分けの注意: ユーザーの `!` コマンドはこの session 内で走るので独立した確認にならず、別ターミナルで試しても**そのターミナルにもフルディスクアクセスが無ければ同じく空**になり判別できない。この失敗は認証ポップアップを出さないが、原因が直るまで `op run` を再試行しない。
- **テストノートを作らない**: 認証やペイロード調査のために本番 DB へ空ノート（`{"body": "test"}` 等）を作らない。作ったら直ちに `update-note` で `status: "dropped"`。調査は `op run` を通さないローカルの `jq` 出力確認に留める。
