# 実地確認の記録

このキット自身について、「実際に起きて、確かめられたこと」と「まだ確かめていないこと」を分けて記録します。修正の効果は次の実地の機会まで確かめられないことが多いので、起きたらここに足します（タスクごとの記録は、タスクファイルの「実地確認の記録」）。

## 確かめたこと

| いつ | 何を | 何で確かめたか |
|---|---|---|
| 2026-11-15 | スクリプトの通し（起票・一覧・担当の主張・二重の主張の拒否・push の競り負け・印・引き継ぎ・主張の喪失の検出・解放と保管・同期の競合・着手前の確認） | `tests/smoke.ps1` が全項目成功（初版 31 項目、作業ツリーのまとめ表示を足して 32 項目）（Windows 11、PowerShell 7.1.4、手元の bare リポジトリ 2 clone） |
| 2026-11-15 | PowerShell 7.1 では、外部コマンドの標準エラーを取り込むと例外になる | 通し試験が `git pull` の進み具合の出力で止まった。外部コマンドの呼び出しの間だけ、エラーの扱いを緩めて直した |
| 2026-11-15 | `preflight.ps1` の GitHub の確認（実際の認証と、手元の clone に対して） | 一時の設定で実行。`OK 認証 github.com: gh: <有効なアカウント>`、`OK push 先 … に push 可`、本流リモートの向き先の照合、`WARN ローカルの main は upstream/main より 6 コミット遅れ`、指定のアカウントがログインしていないときの `NG` と直し方（`! gh auth login --hostname github.com --web`）、終了コード 1 を確かめた |
| 2026-11-15 | この PC（A-MSI、`a-msi-claude`）への導入と、`auto-resume-global` との連携 | `install.ps1 -LinkAutoResume` で再開の指示 2 つ（`resumePrompt`・`rebootResumePrompt`）に案内が足され、ほかのキーは変わらないことを変更前の写しと比べて確かめた。2 回目は「案内は入っている。何もしない」 |
| 2026-11-15 | Git Credential Manager に github.com のアカウントが 2 つあると、入力を無効にした git が止まる | 指令リポジトリの同期が `Cannot prompt because user interactivity has been disabled` で失敗。`GCM_TRACE` で「Multiple accounts available - prompting user to select one」を確認。clone ごとに `credential.https://github.com.username` を固定して直し、`preflight.ps1` と `sync.ps1` が直し方を示すようにした |
| 2026-11-15 | GitLab の案件（vanilla）の `preflight.ps1` | `OK 認証 gitlab.com: glab: yzkn`、`OK push 先 … access_level=50`、`WARN ローカルの main は origin/main より 708 コミット遅れ`、過去のセッションの作業ツリー 39 本のうち未コミットの変更がある 1 本の検出 |
| 2026-11-19 | 受付の冒頭の案内（「この下に足してください」）に従って書いた依頼が、数えられていなかった | 利用者が 11/17 に GitHub の画面で `inbox.md` に 3 件書いたが、`status.ps1` は `inbox: 0`。件数は末尾の目印より下だけを数えていた。「手が空いた時に実行するタスク」の節を目印の上に足したとき（着手の順の追加）に、案内の位置と数える範囲がずれた。目印の位置に頼らず、`##` 見出しを数えるように直した（書き方の例の囲みと「手が空いた時」の節は除く）。`tests/smoke.ps1` に冒頭に書いた場合の項目を足した |
| 2026-11-19 | 自動起動のタスクの登録: `install.ps1 -EnableKick -KickIntervalMinutes 30` で、タスクスケジューラが `AutoLoopKick`（Logon・Event・Time、繰り返し `PT30M`）と `AutoLoopKickWeekly`（Weekly、木 08:06、`WakeToRun=True`）の XML を受け付けた | `Get-ScheduledTask` / `Get-ScheduledTaskInfo`（A-MSI、Windows 11）。`Start-ScheduledTask AutoLoopKick` で起動して結果 0、ほかのセッションが動いているので見送り、PC の状況（`state/pcs/<ID>.json`）を書いて push した |
| 2026-11-19 | 30 分ごとの起動が時刻どおりに動き、入力待ちのセッションを数えずに新しいセッションを起こし、起こされたセッションが `/auto-loop next` で優先度の高いタスクに着手した | `logs/auto-loop.log`: `19:50:06 [kick] 起こした: work … ready=4 … 手が止まっているセッション 1 件は数えない（waiting-input=1）`（利用者と話していたセッションが返答のあと入力待ちだった）→ `19:50:07 セッションを起動` → `19:50:50 [claim] claim 20261119-dashboard-rich-ui`（ready 4 件のうち、唯一の優先 high） |
| 2026-11-21 | 自動起動のセッションを終わらせる見張り（`idleCloseMinutes`。当時は kick-session.ps1 の中のスレッド）が、本番で一度も働いていなかった。判断待ち・完了のたびにウィンドウが溜まった | `logs/auto-loop.log` に `idle-close` の行が一度も無く、11/20 21:08 以降に起こした 10 件はどれも見張りで終わっていない（02:50 に起こしたセッションは 02:57 から入力待ちのまま 06:27 に利用者が閉じた。`kick-running.json` が残っていたので、後始末が動かずに終わったと推測）。入力待ちの間に記録は書き換わらない（実物の claude で 8 分間、remote-control あり・なし）、スリープしていない（21:02 以降スリープの記録なし）、同じスクリプトを手で動かせば本物の claude でも働く、までは確かめた。**原因（同じ日の 14:20 に確かめた）**: 開いているセッションは、同じ PC で別のセッションが起動するたびに、時刻の無いメタデータの行（`last-prompt`・`ai-title`・`bridge-session` など）を記録に書き足す。07:50〜12:50 に起こして入力待ちのままの 6 件の記録が、どれも 13:50（次のセッションの起動の時刻）に更新されていた。見張りはファイルの更新時刻で数えていたので、1 時間ごとの起動でのびて 60 分に届かなかった。最後の時刻つきの行で数えるように直し（`Get-SessionActivity`）、見張りを別のプロセス（`close-watch.ps1`）に替えて、開始・判断をログに残すようにした |
| 2026-11-21 | claude を強制終了すると、`kick-session.ps1` の後始末が動いて終わり、Windows Terminal のウィンドウも閉じる（claude の終了コードが 1 でも、スクリプトは 0 で終わる） | 試験のセッション 2 つを `taskkill /T /F` で終わらせ、ウィンドウの一覧（`CASCADIA_HOSTING_WINDOW_CLASS`）から 5 秒以内に消えたことを確かめた |
| 2026-11-21 | `close-watch.ps1`: 自動起動のセッション（何も担当しない）が入力待ちになって `settledCloseMinutes` 分で終わり、ウィンドウが閉じる。`auto-resume-global` の `resume-session.ps1` で再開したセッションも、`kick.ps1` が見張りを付け、触れたタスクが `waiting` なら終わる（再開中の印も消える） | 試験用の設定（`settledCloseMinutes=1`・試験用の指令リポジトリ）で、実物の claude を Windows Terminal で起動。ログ `07:20:19 [close-watch] 閉じた: kick … settled-close（入力待ち 2 分、担当したタスクは無い）。終わらせた: claude.exe` と `07:43:19 [close-watch] 閉じた: resume … settled-close（入力待ち 1 分、20991231-cwtest=waiting）`。途中で、印の `startedAt` が `ConvertFrom-Json` で日時に変わり、引数が空白で分かれて見張りが起動しない誤りを見つけて直した |
| 2026-11-21 | 本番の導入: 導入前から開いていた自動起動のセッション 7 件（07:50〜13:50 に起こしたもの）に `close-watch.ps1` を手で付けると、どれも入力待ちで、触れたタスクが `waiting`・保管済みだったので 2 秒で閉じ、Windows Terminal のウィンドウが 8 枚から 1 枚（利用者のセッション）になった | `logs/auto-loop.log` の `14:35:46 [close-watch] 閉じた: … settled-close（入力待ち 400 分、20261121-dashboard-improve=waiting …）` などと、`[kick] セッションが終わった` の 7 行。閉じる前に、記録・状態・ログを `~/.claude/auto-loop/work/20261121-close-on-wait/snapshot-20261121-142015/` に控えた。うち 2 件は、`taskkill` が孫のプロセスを終わらせられずに 0 以外で終わり、例外として `判断できなかった` と記録された（claude は終わっていた）。例外にしないよう直した |
| 2026-12-24 | クラウドのセッション（定期のタスク）から、リポジトリの読み書きができる範囲 | 診断用の定期のタスクを 2 回流し、空のコミットを `claude/` のブランチに push して、GitHub の側でも確かめた（ブランチは削除済み）。予めソースに選んだもの・`add_repo` で足したものは、公開・組織の非公開・個人の非公開とも読み書きできた。何もしなければ拒否。個人の非公開は、持ち主のアカウントに Claude GitHub App を入れる前は `repo_access_denied`、入れたあとに通った。PR の権限は、存在しないブランチを指定した作成が 422 になることで見た（PR は作っていない） |
| 2026-12-24 | Linux（クラウド、`pwsh` 7.4.6）での `tests/smoke.ps1` | `Start-Process -WindowStyle` が使えず、17 件成功したあと止まった。#95 で Windows のときだけ渡すように直し、最後まで流れるようになった（成功 254 / 失敗 8。同じ版の Windows は成功 290 / 失敗 0）。残りの 8 件は未調査。うち「b は競り負けて引き下がる」と「リモートの担当は a」は、試験が書く `pre-push` フックに実行権限が無く、Linux では動かないため（推測） |
| 2026-12-24 | クラウドの `cloud-claude` が、割り当てられたタスクを担当の主張から完了まで進めた（`templates/cloud-work.md`） | 作業の定期のタスクの 1 回目（約 8 分）で、`[cloud-claude] claim` → #95 の作成 → `status: review`。作業ブランチの名前は `loop/<タスク ID>/kit`。セッションが PR の通知を購読しており、#95 のマージの 17 秒後に同じセッションが再開して `done` にし、`archive/` に移した（次の定期の実行を待たなかった） |
| 2026-12-24 | 利用者の番になる PR に、利用者を担当者（assignee）に付けると、GitHub の通知が届く | #96 に `gh pr edit --add-assignee` で付け、`assignees` に入ったことを見た。通知が届いたことは利用者が確かめた。`gh api -X POST …/assignees` も、すでに付いている状態で通ることを見た |

## まだ確かめていないこと

| 何を | どうすれば確かめられるか |
|---|---|
| GitHub 上の指令リポジトリを、2 台の PC・別々のアカウントで読み書きする | 2 台で `install.ps1` → 同じタスクを両方から `claim` し、片方が終了コード 2 になること |
| `preflight.ps1` の GitLab の認証切れ・削除予定の検出（正常な場合は確かめた） | トークンが失効した状態で `NG 認証` と直し方が出ること。削除予定のプロジェクトで `NG push 先` が出ること |
| `preflight.ps1` の、指定のアカウントがログイン済みだが有効でないときの案内（`gh auth switch`） | `gh` に 2 つのアカウントでログインした PC で、有効でないほうを `project.md` に書いて実行する |
| 上限 → `auto-resume-global` の再開 → `/auto-loop resume` の一連 | `install.ps1 -LinkAutoResume` のあと、実際に上限で止まったとき。`~/.claude/auto-resume-global/logs/auto-resume.log` の再開の行と、タスクファイルのログの「再開:」の行の時刻を照らす |
| 分岐後の「仕上げ」の委任（止まったサブエージェントの作業ツリーを引き継ぐ） | 委任の実行中に中断が起きたとき。タスクファイルの「委任」の表が「停止 → 仕上げ中 → 完了」と進むこと |
| Claude Code 以外のエージェント（Copilot など）が `AGENTS.md` の手順で担当を主張する | 実際に 1 件通す |
| 利用者が GitHub の画面でタスクファイルに回答を書き、エージェントが次の同期で読む | `waiting` のタスクで試す。同じ箇所を同時に書いたときの競合の直し方も確かめる |
| macOS / Linux の `pwsh` での動作 | `tests/smoke.ps1` を流す |
| 自動起動（`AutoLoopKick`）: 実際のログオン・スリープ復帰のあとに `kick.ps1` が動き、新しいウィンドウでセッションが起きて `/auto-loop next` を実行する（間隔の起動では確かめた。ログオン・スリープ復帰の契機はまだ） | `install.ps1 -EnableKick` のあと、ログオン・スリープ復帰をまたぐ。`logs/auto-loop.log` の `[kick]` の行（起こした・見送りの理由）と、タスクファイルのログの `next:` の行を照らす |
| 自動起動: `-Trigger` なしの起動で、ログの `起動のきっかけ:` の推定（`wake` / `logon` / `interval`）が実際のきっかけと合う（推定の作りは smoke で確かめた。2026-12-11 の手元の値では、08:54 の起動の 3 分前にログオン〈explorer の起動 08:51〉があり、`logon` と推定される） | スリープ復帰・ログオン・間隔の起動のあとに、`logs/auto-loop.log` の `[kick] 起動のきっかけ:` の行と、直前の `[sleep]` の行・ログオンの時刻を見比べる。explorer を再起動したあとの 10 分は、ログオンと誤って推定しうる |
| 自動起動: `AutoLoopKickWeekly`（週の解除時刻の 6 分後）が、その時刻に PC を起こして動く（登録と、間隔の起動は確かめた） | 次の週の解除時刻（A-MSI では 11/26 08:06）のあとに、`logs/auto-loop.log` の `起動のきっかけ: weekly` の行。スリープ中なら、電源のスリープ解除タイマーが有効か |
| 確認の復帰: `AutoLoopKickCheck` が `kick.checkWakeTimes` の時刻に PC を起こし、`kick.ps1 -Trigger check` が動いて次の時刻を登録し直す。やることが無ければ PC がまた眠る。週の上限を使い切っている間は、解除より後の時刻に登録される（時刻の計算と XML は smoke で確かめた） | 予定外のスリープのあと、`logs/auto-loop.log` の `起動のきっかけ: check` と `確認の復帰のタスク AutoLoopKickCheck: registered（次 …）` の行、直後の `[sleep]` の System Idle の行。`Get-ScheduledTaskInfo AutoLoopKickCheck` の NextRunTime |
| スリープの印: 上限のスリープの確認の画面で `sleepState` が `pending` → `sleeping` になり、ダッシュボードに「スリープ中」と出る。起きたあとの見回りで消える（書き込みと消す条件は smoke で確かめた） | 上限で止まったとき、指令リポジトリの `[<ID>] pc-power` のコミットと、ダッシュボードの PC の表 |
| 自動起動: 権限の確認待ちや、15 分を超えるツールの実行を、止まっているとみなしてしまわないか（入力待ちを数えないこと・手を動かしているセッションで見送ることは確かめた） | 長い試験を流している間に `kick.ps1 -DryRun` して、`SKIP ほかのセッションが動いている` になるかを見る。権限の確認で止まったまま 15 分を過ぎたときの判断（`stale`）と、30 分を過ぎて別のセッションの claim が通ること（`stale-timeout`。2026-12-23 に期限を付けた）も見る |
| 自動起動: 記録が書かれなくなったセッションを終わらせる見張り（`idleCloseMinutes`）。別のプロセスに替えたあと、本番で働くか（スレッドのときは働かなかった）。長い処理（試験など）の途中で終わらせてしまわないか | 起こされたセッションを放置し、`[close-watch] 閉じた: … idle-close` の行と、そのときの作業の状態を確かめる。`[close-watch] 見張りを始めた` の行が無ければ、見張りが起動していない |
| 判断待ち・完了で終わらせる見張り（`settledCloseMinutes`）を本番で: 実際のタスクを `waiting` / `done` にしたセッションが 5 分後に閉じる。判断待ちにしたあと別のタスクを続けているセッションは閉じない。サブエージェントが動いている間は閉じない | 自動起動を有効にした PC で、`logs/auto-loop.log` の `[close-watch]` の行（始めた・見送り・閉じた）と、タスクファイルのログの時刻を照らす |
| 自動再開したセッションの見張り: 本番の上限からの再開のあと、`kick.ps1` が見張りを付け、判断待ち・完了で閉じる。`auto-loop` 以外の作業の再開は閉じない | 上限からの再開のあとの `[kick] 再開したセッション … 見張りを付けた` と `[close-watch]` の行 |
| 自動起動: `keep_session` のセッションが `doing` のまま入力待ちになったとき、`keepIdleMinutes` のあとの起動が `--chrome` で新しいセッションを起こし、担当の印が移り、前のセッションが閉じる。前のセッションが開いている間に、新しいセッションが Chrome につながるか（判断と印の移動は smoke で確かめた） | `logs/auto-loop.log` の `[kick] 起こした: … 保つセッションの手が止まった=<ID>`、`[claim] … 印のセッション … は手放している（keep-idle）`、`[close-watch] 閉じた` の行と、タスクファイルのログ |
| 自動起動・再開: PC の再起動のあと（Chrome が動いていない）に、`chrome: true` のタスクのセッションが `--chrome` で始まり、Chrome が起動して拡張機能につながる（起動の処理と、起動後に開いていたセッションからつながることは 2026-12-17 に確かめた。起動・再開の一連は未確認） | `logs/auto-loop.log` の `[chrome] Chrome を起動した`、再開のウィンドウの `Claude in Chrome を有効にします`、セッションの `tabs_context_mcp` の結果 |
| Claude Desktop への引き継ぎ: `computer_use` のタスクを `waiting`（`wait: command`）にしたあとの自動起動で、Desktop の Code の下書きが指令リポジトリのフォルダーと `/auto-loop resume <ID>` で開き、送信するとそのセッションで Computer use のツールが使え、`claim` が継続になる（2026-12-19: 下書きが開き、送信は利用者が押すことを確かめた。残りは、送信後に Computer use のツールが使えることと、Desktop の版で URL の経路が変わらないか。スケジュール済みタスクで送信まで自動にしたときは、その実行で同じことを確かめる） | `computer_use` のタスクを `waiting`（`wait: command`）にして `kick.ps1` を動かし、Desktop の画面と、ログの `desktop` の行・`state/desktop-handover/<ID>.json` を見る |
| 自動起動: 上限の解除待ちのとき（復帰タスクが登録されている）に見送る | 上限で止まった状態で `kick.ps1 -DryRun` を実行し、`SKIP 上限の解除待ち` が出ること |
| 自動起動: 復帰タスクが無いまま上限で止まっているとき（手でスリープ解除した・対象外のセッション）に、セッションの記録から見送る | 上限で止まった状態で復帰タスクを無効にし（または `auto-resume-global` の対象外のフォルダで止め）、`kick.ps1 -DryRun` で `SKIP 上限の解除待ち（セッションの記録: …` が出ること。解除のあと、普通の応答が書かれたら見送らなくなること |
| 手が空いたときの作業を 1 件、定義から起票して行い、`最終実施:` が書き換わる | 通常のタスクが無い状態で `/auto-loop next` を実行する |
| スキルの説明文での自動適用（「ループの状態を見せて」などで起動するか） | 導入後の会話で確かめる |
| クラウドの `cloud-claude` の作業のうち、途中で止まった作業を次の実行が続けること・届かない非公開リポジトリで案内の質問を書いて待つこと（`templates/cloud-work.md`） | 1 回で終わらないタスクを割り当て、次の実行が作業ブランチから続けること。App の対象に入っていないリポジトリのタスクが `waiting`（`wait: command`）になり、質問に App の対象への追加と招待の手順が書かれること |

## 記録の足し方

- 「いつ・何が起き・何で確かめたか（ログの行・コマンド・画面）」を 1 行で
- 期待と違ったら、「確かめたこと」に事実を書き、直したなら何を直したかを添える。原因が断定できないときは「推測」と書く
