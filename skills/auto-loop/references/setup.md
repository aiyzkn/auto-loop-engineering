# setup — この PC の登録

PC（とエージェント）ごとに 1 回行う。何度行っても安全（あるものは残す）。

## 手順

1. **現状を確かめる。** `~/.claude/auto-loop/config.json` があれば読み、`agentId` と `controlRepoPath` を利用者に示す。足りないものだけを進める
2. **指令リポジトリを用意する。** 利用者に、どれかを確かめる
   - すでにある → URL を聞いて clone する（場所は利用者に確かめる。既定の案は、ほかのリポジトリと同じ親フォルダ）
   - これから作る → 手元に作る。リモートの作成と push は**利用者が行う**（スクリプトが最後にコマンドを示す。指令には案件の内情が入るので非公開にする）

     ```
     pwsh -NoProfile -File <scripts>/new-control-repo.ps1 -Path <場所>
     ```
3. **エージェントの ID を決める。** 形は `<PC>-<道具>[-<アカウントや用途>]`（例 `pc1-claude-main`）。指令リポジトリの `roster.md` を読み、**すでにある ID と重ならない**ことを確かめる。利用者に案を示して決めてもらう
4. **導入する。**

   ```
   pwsh -NoProfile -File <scripts>/install.ps1 -AgentId <ID> -ControlRepoPath <場所>
   ```

   スキルを `~/.claude/skills/auto-loop/` に写し（そこから実行しているときは写さない）、`~/.claude/auto-loop/` に設定とフォルダを作る
5. **名簿に足す。** `roster.md` に自分の行を足し、`sync.ps1 -Message 'setup: <ID> を登録'` で送る
6. **自動再開と連携する（任意。利用者の了承を得てから）。** `auto-resume-global` が入っていれば、再開の指示に「`/auto-loop resume` を実行する（担当中のタスクが無ければ `/auto-loop next`）」案内を足す（前の版の案内が入っていれば、置き換える）。グローバルの設定を書き換えるので、変更の内容を示して了承を得る（控えは `~/.claude/auto-loop/state/` に残る）

   ```
   pwsh -NoProfile -File <scripts>/install.ps1 -NoCopy -LinkAutoResume
   ```
7. **起動時・スリープ解除時の自動起動を有効にする（任意。利用者の了承を得てから。Windows 専用）。** 上限で止まったセッションが無くても、ログオン時・スリープ復帰時に、やることがあれば新しいウィンドウでセッションを起こし、`/auto-loop next` を実行させる。タスクスケジューラにタスク `AutoLoopKick` を登録するので、何が起きるか（下の表）を示して了承を得る。`auto-resume-global` が導入済みのときだけ動く

   ```
   pwsh -NoProfile -File <scripts>/install.ps1 -NoCopy -EnableKick     # 止めるときは -DisableKick。一定間隔も使うなら -KickIntervalMinutes 15 など
   pwsh -NoProfile -File <scripts>/kick.ps1 -DryRun                    # 判断だけを見る（起こさない）
   ```

   | `config.json` の `kick` | 既定 | 意味 |
   |---|---|---|
   | `enabled` | `false` | `-EnableKick` で `true` |
   | `minIntervalHours` | `0.5` | 前に起こしてから、次に起こすまでの最短の時間 |
   | `idle` / `idleMinIntervalHours` | `true` / `24` | 通常のタスクが無いとき、手が空いたときの作業のために起こすか・その間隔 |
   | `busyMinutes` | `15` | 手を動かしているセッション（最後の記録が利用者の入力・ツールの結果・ツールの呼び出しで、この分の内に書かれたもの。サブエージェントの記録を含む）があれば、起こさない（共倒れを防ぐ）。入力待ち・指示が無い・上限の解除待ち・この分より長く書かれていないセッションは数えない |
   | `idleCloseMinutes` | `60` | 起こしたセッションの記録がこの分のあいだ書かれなければ、終わらせる（`0` なら終わらせない。その間 PC は眠らず、次も起こせない）。ツールの実行中は `longToolMinutes` まで、`keepOpenSkills`・`keepOpenPhrases` に当たるセッションはいつまでも終わらせない |
   | `longToolMinutes` | `240` | ツールを呼び出し中（結果がまだ無い。試験・ビルドなどの長い実行）のセッションは、最後の記録からこの分までは動いているとみなす。まだ始まっていない呼び出し（権限の確認待ち。記録に `call-started` が無い）は、`busyMinutes` を過ぎたら数えない（見張りは、確認待ちのセッションもこの分までは終わらせない）。`busyMinutes`（ほかのセッションを起こさない）と `idleCloseMinutes`・`settledCloseMinutes`（見張りが終わらせる）の両方に効く（`0` なら `busyMinutes` だけで見る） |
   | `keepOpenSkills` | `['long-run']` | このスキルを使ったセッション（`Skill` の呼び出し・`/<スキル>` と打った記録）は、見張り（`close-watch.ps1`）が終わらせない |
   | `keepOpenPhrases` | `['終了しないで', '終了させないで', '終わらせないで', '閉じないで', 'keep open', 'keep-open', 'do not close', "don't close"]` | 利用者がこう書いたセッション（利用者の入力だけを見る。大文字・小文字は区別しない）は、見張りが終わらせない。止めたいときは、ウィンドウを手で閉じる |
   | `settledCloseMinutes` | `5` | 入力待ちがこの分続き、そのセッションが `claim.ps1` で触れたタスクのどれも手に持っていない（判断待ち `waiting`・マージ待ち `review`・`blocked`・完了 `done`・`dropped`・解放 `ready`）とき、セッションを終わらせ、ウィンドウを閉じる（`0` なら終わらせない。見張りは `close-watch.ps1`）。起こしたセッションは、何も担当しなかったときも終わらせる |
   | `keepIdleMinutes` | `15` | `keep_session` のタスクを持つセッションが、入力待ちなどで手を止めたままこの分を過ぎたら、手放したとみなす。`kick.ps1` が次の起動（`intervalMinutes` ごとなど）で新しいセッションを起こし、`claim.ps1` が担当の印を移す。上限で止まったものは解除時刻から数え、ツールの実行中（結果の無い呼び出しが残っている）のものは `longToolMinutes`、Claude の応答が返らないまま固まったものは `busyMinutes` の既定の 2 倍（30 分）で数える（`0` なら、プロセスが動いている間は手放さない） |
   | `settledCloseResumed` | `true` | `auto-resume-global` が再開したセッションにも、上と同じ見張りを付ける（`kick.ps1` が動くたびに、再開中の印 `state/running/<ID>.json` を見て付ける）。`auto-loop` のタスクに触れていない再開のセッションは終わらせない |
   | `intervalMinutes` | `0` | この分ごとにも `kick.ps1` を起動する（`0` なら使わない。`install.ps1 -NoCopy -EnableKick -KickIntervalMinutes 15` で設定とタスクを一緒に変える）。起こすかの判断は同じで、`minIntervalHours` の内は続けて起こさない（間隔の起動を生かすなら、`minIntervalHours` を間隔以下にする。既定の `0.5` は 30 分の間隔に合う） |
   | `pollMinutes` | `3` | この分ごとに、ダッシュボードの即時実行の印（指令リポジトリの `state/kick/<ID>.json`）を見に行く（`kick-poll.ps1`。タスク `AutoLoopKickPoll`。`git ls-remote` だけの軽い確かめで、先頭が変わったときだけ取り込む。`0` なら見ない。`install.ps1 -NoCopy -EnableKick -KickPollMinutes 3` で設定とタスクを一緒に変える）。印があれば `kick.ps1 -Trigger now` で起こす（`minIntervalHours` は見ない。ほかのセッションが動いている・上限の解除待ちなら印を残して次の見回りでやり直す） |
   | `archiveAfterDays` | `7` | 見回り（`kick-poll.ps1`）が、完了（`archive/` の `done`）から この日数 経ったタスクを `archived` にして `archived/` に移す（完了の割合の母数から外す）。同じ見回りが、依存（`depends`）の「完了」の条件を満たしたタスクを `done` に、自分が担当のマージ待ち（`review`）で成果物の PR / MR がすべてマージ済み・閉じたものを `doing` にする（`gh`・`glab` で状態を読む。読めないものがあれば変えない）。どれも Claude を使わず、指令リポジトリの先頭が変わったときと 10 分ごとに行う（`0` ならアーカイブはしない） |
   | `holdAwake` | `true` | 見回り（`kick-poll.ps1`）のたびに、作業中のセッション（`busyMinutes` の内に作業の記録がある。ツールの実行中は `longToolMinutes` まで）があれば、`hold-awake.ps1` で次の見回りまで（`pollMinutes` × 2 + 2 分）PC のスリープを止める。Claude Code は作業中でもスリープを止めないため、スリープ解除タイマーで起こされた PC は、ほかの抑止（自動再開・自動起動したセッション）が解けた直後に、作業中のセッションがあっても眠る（無人のスリープ）。作業中のセッションが無くなれば延ばさないので、上限の解除待ちのスリープは妨げない |
   | `collectPrs` | `true` | 見回りのとき（10 分ごと）、案件の「リポジトリ」の表にある GitHub・GitLab のリポジトリと、`gh` のアカウントが作った、開いている PR / MR を `gh`・`glab` で集め、変わっていれば指令リポジトリの `state/prs/<ID>.json` に書いて push する。ダッシュボードの「未マージの PR / MR」が、自分のトークンで読めないもの（GitLab の MR・対象外の非公開リポジトリ）を補うのに使う。題名・作成者・ブランチ名を書くので、指令リポジトリは非公開にしておく |
   | `recordSleep` | `true` | 見回りのたびに、直近のスリープ（入った時刻・理由・復帰した時刻と、戻したもの）を Windows のイベント ログ（System の Kernel-Power 42・Power-Troubleshooter 1）から読み、新しければ PC の状況（`state/pcs/<ID>.json`）の `lastSleep` と、ログ（`[sleep]` の行）に書く。理由は `system-idle`（Windows のアイドル）・`application-api`（上限のスリープなどスクリプト）・`button-or-lid`。`lastSleep.usageBefore` は、スリープ前の見回りが載せた利用率 |
   | `weeklyAtReset` | `true` | 週の上限の解除時刻の 6 分後に、毎週 PC を起こして `kick.ps1` を起動する（タスク `AutoLoopKickWeekly`。このときは `minIntervalHours` を見ない）。解除時刻が変わったら `kick.ps1` が登録し直す |
   | `weeklyResetAt` | `''` | 週の解除の曜日・時刻を手で決める（例 `Thu 08:00`、`木 8:00`）。空なら、セッションの記録の週の上限（`rateLimitType` が `seven_day` 系）の `resetsAt` から取る（結果は `state/kick-weekly.json`） |
   | `checkWakeTimes` | `'03:00,09:00,15:00,21:00'` | 確認の復帰。この時刻（1 日に数回）に PC を起こして `kick.ps1 -Trigger check` を動かす（タスク `AutoLoopKickCheck`。1 回だけのトリガーを、`kick.ps1`・`kick-poll.ps1` が次の時刻に登録し直す。`minIntervalHours` を見ない）。Windows のアイドルのスリープなど、復帰のタスクが無いまま眠ったときの取りこぼしを拾う。やることが無ければ何もしないので、PC は Windows の無人のスリープ（復帰の約 2 分後）でまた眠る。上限を使い切っている間（利用率が 100% の窓・セッションの記録の上限）は、その解除より後の時刻にする。空なら使わない（タスクを消す） |
   | `statusEveryMinutes` | `60` | PC の状況（指令リポジトリの `state/pcs/<ID>.json`。判断・理由・セッションの数・次の復帰・週次の起動の時刻・直近 7 日の上限の窓）を、中身が変わらなくてもこの分ごとに書き直す（`0` なら書かない）。このファイルだけをコミットし、作業ツリーにほかの変更が無いときだけ push する。パスは書かない |
   | `permissionMode` / `remoteControl` | `auto` / `true` | 起こすセッションの権限モード・Remote Control |
   | `chrome` | `task` | Claude in Chrome。`task` = 即時実行の指定のタスク、または起こすきっかけのタスク（自分の `doing`・回答の届いたもの・着手できる `ready`）に `chrome: true` があれば `--chrome`、無ければ `--no-chrome` で起こす（手が空いたときの作業も `--no-chrome`）。`inherit` = どちらも付けない（Claude Code の既定 `claudeInChromeDefaultEnabled` に従う）。上限・再起動のあとの再開（`auto-resume-global`）は、元のセッションが `chrome: true` のタスクを担当していたときだけ `--chrome` を付ける（ほかは Claude Code の既定に従う） |
   | `startChrome` | `true` | `--chrome` で起こす・再開する前に、Chrome が動いていなければ起動する（Windows だけ。`chrome-check.ps1`）。PC の再起動のあとに拡張機能につながらず止まるのを防ぐ |
   | `chromePath` | 空 | `chrome.exe` の場所。空なら自動で探す |
   | `chromeArgs` | 空 | Chrome に渡す引数の配列。拡張機能を入れたプロファイルが既定でないとき（例 `["--profile-directory=Profile 1"]`） |
   | `prompt` | 空 | 最初に送る指示（空なら既定の「`/auto-loop next` を実行」） |
   | `desktopHandover` / `desktopHandoverHours` | `true` / `12` | Computer use が要るタスク（`computer_use`）で、自分の担当の `doing`、または `waiting` かつ `wait: command` のものがあれば、Claude Desktop の Code の下書き（指令リポジトリのフォルダー・`/auto-loop resume <ID>`）を開く（Windows だけ。`desktop-handover.ps1`）。同じタスクは指定の時間に 1 回、一度に 1 件 |

   起こさなかった理由は `~/.claude/auto-loop/logs/auto-loop.log` の `[kick]` の行に残る

   **利用率（5 時間・週）もダッシュボードに出すなら（任意。利用者の承認のうえで）:** `pwsh -NoProfile -File <scripts>/install.ps1 -NoCopy -CaptureUsage`。`~/.claude/settings.json` の `statusLine.command` を `statusline-usage.ps1` に置き換え、元のコマンドを `config.json` の `usage.statusLineCommand` に控える（表示は元のまま。グローバルの設定の書き換えなので、了承を得てから行う。戻すときは `-NoCaptureUsage`）。ステータスラインに渡る JSON の `rate_limits`（Pro・Max の契約で、セッションの最初の応答のあとだけ出る）を `state/usage.json` に書き、`kick.ps1`（判断のたび）と `kick-poll.ps1`（見回りのたび。`kick.pollMinutes` 分ごと。% か解除時刻が変わったときだけ）が PC の状況の `usage` に載せて push する。値は最後にステータスラインが動いた時点のもの（`capturedAt`）。5 時間の窓が切れたあと、次の窓が始まるまでは JSON に `five_hour` が出ないので、その間は前の窓の値を残す（ダッシュボードは、解除時刻を過ぎた窓を読み込み時点の推定の 0% と前の窓の値で出す）
8. **ダッシュボードも用意する（併せて行う）。** 指令リポジトリをブラウザから見て操作するページ（[aiyzkn/loop-control-dashboard](https://github.com/aiyzkn/loop-control-dashboard)。表示・書き換え・並べ替え・依頼の登録・PR のマージ）。データは置かず、利用者のトークンで指令リポジトリを読み書きする。利用者に、どちらかを確かめる
   - 指令リポジトリが `aiyzkn/loop-control` → 公開済みのページ <https://aiyzkn.github.io/loop-control-dashboard/> をそのまま使う。トークンの作り方（ページの右上の「トークン」の中、またはダッシュボードの README の「使い方」）を示す
   - 別の指令リポジトリ → 利用者がダッシュボードをフォークし、`app.js` の `CONFIG`（`org`・`owner`・`repo`）を自分の指令リポジトリに合わせ、GitHub Pages を有効にする（リポジトリの作成・公開の設定は利用者が行う）
   - **トークンは利用者が作り、ページにだけ入れる。** エージェントは作らない・受け取らない・指令リポジトリに書かない
   - 2 台目以降の PC では不要（ページは PC に依らない）。PC の状況（`state/pcs/`）をページに出すには、7 の自動起動を有効にする
9. **確かめる。** `pwsh -NoProfile -File <scripts>/preflight.ps1` を実行し、NG があれば直し方を示す

## Computer use のタスクを送信まで自動で進めるとき（任意）

`kick.desktopHandover` が開くのは Claude Desktop の**下書きまで**で、送信（Enter）は利用者が押す（2026-12-19 に実機で確かめた。Desktop 19.39161.4.0 の `claude://code/new` が受け取る引数は `q`・`folder`・`file`・`ssh_*`・`environment`・`runner_pool` だけで、自動で送る引数は無い）。送信まで自動にしたいときは、**Claude Desktop のスケジュール済みタスク**を利用者が一度だけ作る。実行のたびに、指示を送った状態の新しい Code のセッションが始まる。

1. Claude Desktop を開き、Code のスケジュール済みタスクを新しく作る。フォルダーは指令リポジトリ、間隔は 1 時間ごと（例）、権限のモードは利用者が選ぶ
2. 指示（プロンプト）は次のとおり

   ```text
   auto-loop の Desktop の定期実行です。Computer use のツールがあるかを確かめ、無ければ何もせずに終えてください。あれば、pwsh -NoProfile -File ~/.claude/skills/auto-loop/scripts/status.ps1 -Json で、自分の担当で computer_use: true のタスク（doing、または waiting かつ wait: command。paused を除く）を探し、あれば 1 件だけ /auto-loop resume <タスク ID> を、人が見ていない前提（next.md の「人が見ていないとき」）で行ってください。無ければ何もせずに終えてください。
   ```

3. 下書きとの二重を避けるため、`config.json` の `kick.desktopHandover` を `false` にする

- エージェントは、スケジュール済みタスクを作らない・`scheduled-tasks.json` などのファイルを書かない。Desktop は作成に承認のカードを求め、これらのファイルはセッションからの書き込みを守る一覧に入っている（app.asar で確かめた）。`claude://scheduled-task/...` の URL は画面を開くだけで、実行はしない
- 未確認: スケジュール済みタスクのセッションで Computer use のツールが使えるか（アプリの許可のクリックは、初回は利用者に残る〈推測〉）。Desktop が閉じている・PC がスリープのときに実行されるか。この PC で新しいローカルのタスクを作れるか（Desktop の版によっては、新しいタスクはクラウドで動く〈app.asar の文言から推測〉）
- 採らない案: `SendKeys` などで Enter を送る（前面の別のウィンドウに入力される恐れがある）

## 案件を足すとき

1. 指令リポジトリの `templates/project.md` を `projects/<案件>/project.md` に写し、利用者に聞きながら埋める。「リポジトリ」の表（ホスト・リポジトリ・アカウント・本流のリモート・基準ブランチ）は、手元の clone があれば `git remote -v` で**実物を確かめて**書く。リモートが複数あるときは、どれが本流かを利用者に確かめる
2. この PC での clone の場所を `~/.claude/auto-loop/config.json` の `repoPaths` に足す（キーは `"<案件>/<表のキー>"`）
3. `preflight.ps1 -Project <案件>` で確かめ、`sync.ps1` で送る
4. クラウドの `cloud-claude` に任せる案件で、リポジトリが非公開なら、利用者に次を案内する（エージェントは行わない）: 持ち主のアカウントの Claude GitHub App の対象に入れること、個人のアカウントのリポジトリなら、接続している GitHub のアカウントを共同編集者に招待すること（画面の場所は指令リポジトリの `templates/cloud-work.md`）。任せられない案件は、`project.md` の備考に「クラウド: 不可（理由）」と書く

## 同じ PC で別のエージェント（Copilot など）も使うとき

- 名簿に別の ID を足し、その道具の起動時に環境変数 `AUTO_LOOP_AGENT_ID` で渡す（スクリプトは設定より環境変数を優先する）
- スクリプトを使えない道具は、指令リポジトリの `AGENTS.md` の手順を git で行う

## してはいけないこと

- リモートのリポジトリの作成・公開範囲の変更を、利用者の指示なしに行わない
- ダッシュボードのトークン（GitHub の個人用トークン）を、利用者から受け取らない・どこにも書かない
- 利用者のグローバルの設定（`~/.claude/CLAUDE.md`・`settings.json`・`auto-resume-global` の設定）を、了承なしに書き換えない。タスクスケジューラへの登録（`-EnableKick`）も同じ
