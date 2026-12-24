# auto-loop-engineering

ループエンジニアリング（AI エージェントに、長時間・複数案件の作業を、中断と再開をまたいで進めさせる）のためのひな形です。技術スタックやプログラミング言語には依存しません。

- **指令リポジトリ**のひな形: 複数の案件を横断して、依頼と作業の状態を Markdown で管理する GitHub リポジトリ
- **`auto-loop` スキル**（Claude Code）: 起票・着手前の確認・担当の主張・状態の記録・再開・委任・完了の報告の手順と、そのスクリプト
- **運用の手引き**: 承認の境界、役割分担、報告の型、既知の落とし穴

上限の解除時刻に PC を起こしてセッションを再開する仕組みは、別のスキル `auto-resume-global`（Windows 専用）が受け持ちます。このキットは、その**再開のあとに何を読んで続けるか**を受け持ちます。2 つのスキルの**正本は、どちらもこのキット**（`skills/auto-loop/`・`skills/auto-resume-global/`）です。[yzkn/skills](https://github.com/yzkn/skills) は配布先で、`claude-skill-auto-loop`・`claude-skill-auto-resume-global` として配っています（配布の手順は [DISTRIBUTION.md](skills/auto-resume-global/DISTRIBUTION.md)）。2 つは別々に導入でき、`auto-loop` が `auto-resume-global` の決まったもの（設定のキーなど）を読むだけです（[design.md の 1.1](docs/design.md#11-2-つのスキルの関係)）。

## 関係するリポジトリ

| リポジトリ | 役割 | 公開 |
|---|---|---|
| [aiyzkn/auto-loop-engineering](https://github.com/aiyzkn/auto-loop-engineering)（ここ） | キット。スキル（`auto-loop`・`auto-resume-global`）の正本、指令リポジトリのひな形、手引き | 公開 |
| [aiyzkn/loop-control](https://github.com/aiyzkn/loop-control) | 指令リポジトリの実物。このキットのひな形（`skills/auto-loop/assets/control-repo/`）から作り、依頼・タスク・PC の状況を置く。コード・スクリプトは置かない | 非公開 |
| [aiyzkn/loop-control-dashboard](https://github.com/aiyzkn/loop-control-dashboard) | 指令リポジトリを、ブラウザから見て操作するページ（GitHub Pages）。データは置かず、利用者のトークンで指令リポジトリを読み書きする | 公開 |
| [yzkn/skills](https://github.com/yzkn/skills) | スキルの配布先（`claude-skill-auto-loop`・`claude-skill-auto-resume-global`） | 公開 |

- **向き**: キット → 指令リポジトリ。指令リポジトリは、キットのひな形から作る。各 PC のスクリプト（キットの `install.ps1` が `~/.claude/skills/auto-loop/` に写す）が、指令リポジトリを読み書きする。指令リポジトリの中身（タスク・状態）は、キットには戻さない
- **決まりの同期**: 指令リポジトリの決まり（`AGENTS.md`・`policy.md`・`templates/`）は、キットのひな形と同じに保つ。変えるときはキットのひな形を先に直して PR にし、指令リポジトリにも同じ変更を入れる（指令リポジトリで先に直したときは、キットにも戻す）。指令リポジトリの側の書き換えは、利用者の承認が要る（エージェントの書いてよい範囲の外）
- **ダッシュボード**: 指令リポジトリの形（先頭のキー・節の名前・`inbox.md` の書き方）を読むので、決まりの形を変えるときは、ダッシュボードの読み取り（`parse.js`）・書き込み（`edit.js`）も合わせて直す

## 考え方

| 課題（実際に起きたこと） | このキットの答え |
|---|---|
| 作業の状態が会話の中にしかなく、再開のたびに会話を読み直した | 状態の正本を、会話の外の**タスクファイル**（指令リポジトリ）に置く |
| 認証切れ・push 先の削除予定を、作業の最後で知った | 着手・再開・公開操作の前に**着手前の確認**（`preflight`）を行う |
| 作業が GitHub / GitLab の複数のアカウント・リポジトリに分かれている | 指令は 1 つのリポジトリに集め、案件ごとに「どのホストの、どのアカウントの、どれが本流か」を書く |
| 複数の PC・複数のエージェントが同じ作業に手を付けうる | 担当を**git の push の先着**で決める（`claim`）。担当していないタスクは書き換えない |
| セッションが分岐すると、止まったサブエージェントを呼び戻せない | 委任を起動の前に記録し、作業ツリーに残った変更を新しいエージェントに**仕上げ**させる |
| サブエージェントの push・PR 作成が権限の確認で止まった | 外部への公開操作は**親だけ**。承認が要る操作は計画の時点で洗い出し、最後にまとめる |
| 「提案だけ」のつもりが、どこまで進めてよいか曖昧 | 依頼ごとに**段階**（提案だけ / 実装まで / マージまで）を明示する |

設計の根拠と、元になった作業の教訓との対応は [docs/design.md](docs/design.md) にあります。

## 構成

```
skills/auto-loop/                 スキル（そのまま ~/.claude/skills/ に置ける）
  SKILL.md                        入口。サブコマンドごとに references/ を読む
  references/                     setup / status / intake / start / next / preflight / checkpoint / resume / delegate / finish / pause
  scripts/                        PowerShell 7 のスクリプト（下の表）
  assets/control-repo/            指令リポジトリのひな形
skills/auto-resume-global/        上限の解除時刻に PC を起こして再開するスキル（正本。yzkn/skills に配布）
skills/auto-loop-muse/            Muse 専用のカスタムスキル（正本。Claude Code には導入しない）
docs/
  design.md                       設計と根拠、未解決の論点
  operations.md                   運用の手引き（人の動き・役割分担・落とし穴）
  field-checks.md                 実地確認の記録（いつ・何が起き・何で確かめたか）
tests/smoke.ps1                   スクリプトの通し試験（一時フォルダで完結）
```

| スクリプト | 役割 |
|---|---|
| `install.ps1` | この PC への導入（スキルの写し、`~/.claude/auto-loop/` の用意）。何度実行しても安全 |
| `new-control-repo.ps1` | 指令リポジトリをひな形から手元に作る（GitHub には触れない） |
| `preflight.ps1` | 着手前の確認（認証・push 先・本流のリモート・作業ツリー） |
| `status.ps1` | 全案件の状態の要約 |
| `new-task.ps1` | タスクファイルの作成 |
| `claim.ps1` | 担当の主張・印・解放・引き継ぎ |
| `answer.ps1` | 会話で受けた利用者の回答を、タスクファイルの「利用者への質問と回答」に決まった形で転記する。未回答が無くなれば `waiting` から `doing` に戻して送る |
| `sync.ps1` | 指令リポジトリの同期（コミット → 取り込み → 送信） |
| `pause.ps1` | エージェントの一時停止（`state/pause.json`。全 PC・クラウド）の設定（`-Days`・`-Until`）・解除（`-Off`）・表示。止めている間は自動起動・上限からの再開・クラウドの起票が動かない |
| `boost.ps1` | 並列数を上げる期間（`state/boost.json`。全 PC）の設定（`-Days`・`-Until`・`-Sessions`）・解除（`-Off`）・表示。使用上限に余裕がある期間だけ、同じ PC で同時に動かすセッションを 2〜4 に増やす |
| `kick.ps1` / `kick-session.ps1` | 起動時（ログオン時）・スリープ解除時（と、設定すれば一定間隔・週の上限の解除時刻）に、手を動かしているセッションが無く、やることがあれば新しいウィンドウでセッションを起こす（`install.ps1 -EnableKick` で有効にしたときだけ。Windows 専用。判断だけを見るのは `kick.ps1 -DryRun`） |
| `kick-poll.ps1` | `kick.pollMinutes` 分ごと（既定 3 分）の見回り。ダッシュボードの即時実行の印があれば `kick.ps1` を呼ぶ。ほかに、PC の状況の更新、完了から日が経ったタスクのアーカイブ、依存の条件を満たしたタスクの完了を行う（`install.ps1 -EnableKick` で登録する。Claude は使わない） |
| `close-watch.ps1` | 自動起動・自動再開したセッションの見張り。入力待ちになり、担当したタスクが判断待ち・完了などになったら、セッションを終わらせてウィンドウを閉じる（`kick-session.ps1`・`kick.ps1` が、ウィンドウを出さずに起動する） |
| `hold-awake.ps1` | 指定した分だけ PC のスリープを止める。`kick-poll.ps1` が、作業中のセッションがあるときに見回りのたびに起動し直す（`kick.holdAwake`。Claude Code は作業中でもスリープを止めないため） |
| `chrome-check.ps1` | Claude in Chrome のために、Chrome が動いているかを確かめる。`-Start` なら、動いていないときに起動する（拡張機能がつながったかまでは分からない） |
| `desktop-handover.ps1` | Computer use が要るタスク（`computer_use`）を Claude Desktop に引き継ぐ。`/auto-loop resume <タスク ID>` を入れる下書きの URL を出し、`-Open` なら開く |
| `pc-sleep-note.ps1` | スリープの予定と入った時刻を PC の状況に書く。`auto-resume-global` の `sleep-prompt.ps1` が呼ぶ |
| `statusline-usage.ps1` | Claude Code のステータスラインに挟み、利用率（5 時間・週）を書き出す。表示は元のコマンドに任せる（`install.ps1 -CaptureUsage` で有効、`-NoCaptureUsage` で戻す） |

## Muse 専用のスキル（auto-loop-muse）

`skills/auto-loop-muse/` は Muse 専用のカスタムスキルである。Claude Code には導入しない。Claude Code への導入は、既定の `skills/auto-loop` のままである。

- **対象**: 指令リポジトリで `cloud-muse` に指名されたタスクの実施だけを行う。実施とは実装とテストとドキュメント執筆と推敲である。
- **行わないこと**: タスクの起票やステータスの更新は行わない。指令リポジトリへの書き込みも行わない。実施の結果は会話と定期実行の報告で伝え、状態の更新は利用者またはほかのエージェントに任せる。
- **導入**: このリポジトリの `skills/auto-loop-muse/` を、Muse の custom-skills フォルダ（`~/workspace/custom-skills/`）に写す。スキル名は `auto-loop-muse` である。フォルダ名と `skill.yaml` の `name` が `auto-loop-muse` で一致していることを確かめる。`skill.yaml` は Muse のカスタムスキル用のメタデータであり、Claude Code のスキルが `SKILL.md` の先頭に書く frontmatter とは別物である。
- **定期実行**: Muse の `cron.add` で 20 分ごとの定期ジョブを作る。Windows の `kick.ps1` やタスクスケジューラ、`auto-resume-global` は使わない。1 回の実行では指名されたタスクを 1 件だけ進め、指名されたタスクがなければ Muse 専用の手が空いた時の定義を 1 件だけ行う。
- **配布**: `yzkn/skills` への配布はしない。配布先は Claude Code のスキルだけを扱う。

このスキルは筆者の環境（指令リポジトリ `aiyzkn/loop-control`、担当 ID `cloud-muse`、タイムゾーン `Asia/Tokyo`、定期ジョブの ID `loop-control-cloud-muse-20m`）に合わせて書いてある。自分の環境で使うときは、この 4 つを自分のものに読み替えること。

## 始め方

前提: Git、PowerShell 7（`pwsh`）、Claude Code。GitHub / GitLab を使う案件では `gh` / `glab`。

```powershell
# 1. 指令リポジトリを手元に作る（すでにあるなら clone する）
pwsh -NoProfile -File skills/auto-loop/scripts/new-control-repo.ps1 -Path <場所>\loop-control

# 2. リモートを非公開で作って送る（利用者が行う。1 のスクリプトがコマンドを示す）

# 3. この PC に導入する（ID は <PC>-<道具>[-<アカウントや用途>]）
pwsh -NoProfile -File skills/auto-loop/scripts/install.ps1 -AgentId pc1-claude-main -ControlRepoPath <場所>\loop-control

# 4. 確かめる
pwsh -NoProfile -File $HOME\.claude\skills\auto-loop\scripts\preflight.ps1

# 5. ダッシュボードも用意する（下）
```

**ダッシュボードも併せて導入します。** [aiyzkn/loop-control-dashboard](https://github.com/aiyzkn/loop-control-dashboard) は、指令リポジトリをブラウザ（スマートフォンを含む）から見て操作するページです（表示・書き換え・並べ替え・依頼の登録・PR のマージ）。データは置かず、利用者の GitHub のトークンで指令リポジトリを読み書きします。

- 指令リポジトリが `aiyzkn/loop-control` なら、公開済みのページ <https://aiyzkn.github.io/loop-control-dashboard/> を開き、トークンを作って入れるだけです（作り方はページの右上の「トークン」の中と、ダッシュボードの README の「使い方」）
- 別の指令リポジトリなら、ダッシュボードをフォークし、`app.js` の `CONFIG`（`org`・`owner`・`repo`）を合わせて GitHub Pages を有効にします
- トークンは利用者が作り、ページにだけ入れます（エージェントには渡さない）。PC ごとの作業は要りません。PC の状況をページに出すには、自動起動（`install.ps1 -EnableKick`）を有効にします

着手の順（着手のたびの優先度の判定・緊急・単独・同時に動かすセッション・手が空いたときの作業）は、指令リポジトリの `AGENTS.md`「7. 着手の順」と、手順 `/auto-loop next` にあります。

上限で止まっても自動で再開させたいときは、`auto-resume-global` も導入します（[skills/auto-resume-global/README.md](skills/auto-resume-global/README.md) の「導入」。パスは `skills/auto-resume-global/` に読み替える）。

あとは Claude Code で `/auto-loop setup`（案件の登録、名簿への追加、`auto-resume-global` との連携、ダッシュボードの案内）に進みます。2 台目以降の PC では、指令リポジトリを clone して 3 から行います（ダッシュボードは PC に依らないので、1 回だけ）。

日々の使い方は [docs/operations.md](docs/operations.md) にあります。

## 名前の決まり

スキル・実行時のフォルダ・ログの名前を、配布名 `auto-loop` にそろえています（`~/.claude/skills/auto-loop/`、`~/.claude/auto-loop/`、`logs/auto-loop.log`）。似た名前の別物を作ると、人の運用ミスの原因になるためです。

## 確かめたこと・確かめていないこと

- スクリプトは `tests/smoke.ps1`（2026-12-23 時点で 269 項目）で、起票・一覧・担当の主張・二重の主張の拒否・push の競り負け・引き継ぎ・主張の喪失の検出・解放と保管・同期の競合・着手前の確認を確かめています（Windows 11、PowerShell 7.1、手元の bare リポジトリ）
- 実際の作業で通して使った記録は [docs/field-checks.md](docs/field-checks.md) に足していきます。まだ確かめていないことも、そこにあります

## ライセンス

[Apache License 2.0](LICENSE)
