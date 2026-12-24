# エージェントの名簿

このリポジトリを読み書きするエージェントの一覧。ID は `<PC>-<道具>[-<アカウントや用途>]`。**同じ ID を 2 か所で使わない**（担当の区別がつかなくなる）。

| ID | PC | 道具 | AI のアカウント | 得意・制約 | 備考 |
|---|---|---|---|---|---|
| `<pc1-claude-main>` | `<PC の名前>` | Claude Code | `<アカウントの呼び名>` | 例: その PC でしかできないタスク（Chrome・Computer use、実機、PC の設定、PC にだけある認証、GitHub 以外の git ホスト）、設計・統合 | 例: PC が起きている間だけ動く。`cloud-claude` を使うなら、クラウドに任せられるものはそちらに割り当てる |
| `<pc1-copilot>` | `<PC の名前>` | Copilot | `<アカウントの呼び名>` | 例: `assignee` で指名された定型の実装。スクリプトを使わず `AGENTS.md` の手順を git で行う | 環境変数 `AUTO_LOOP_AGENT_ID` で ID を渡す。Claude とは利用枠が別 |
| `cloud-claude` | クラウド | Claude Code の定期のタスク | `<アカウントの呼び名>` | **クラウドのセッションに任せられるタスク全般**（調査・提案・文書、GitHub のリポジトリの実装・テスト・PR。公開・非公開とも）。あわせて、受付の起票。できないもの: Chrome・Computer use、実機、Windows と PC の設定、業務のテナント、GitLab など GitHub 以外への書き込み。基準は [AGENTS.md](AGENTS.md)「担当の割り当て」 | 使うときだけ残す。作業: 準備中（[templates/cloud-work.md](templates/cloud-work.md)。定期のタスクを作って確かめたら「稼働中」に直す）。起票: [templates/cloud-intake.md](templates/cloud-intake.md)。利用枠は PC の Claude と共有。1 回の実行で 1 件。実行環境は毎回新しいので、続きは作業ブランチとタスクファイルから。GitHub: `/web-setup`（<GitHub のアカウント>）か Claude GitHub App（非公開のリポジトリは、持ち主のアカウントに App が要る）。commit の作者は `Claude <noreply@anthropic.com>`（メッセージの `[cloud-claude]` で分ける） |

- 「得意・制約」には、割り当ての判断に使うこと（任せるもの・できないもの）を書く。「備考」には、動く条件・アカウント・利用枠を書く
- 利用者のアカウント（利用者の番になる PR の担当者にする。[AGENTS.md](AGENTS.md)「作業中」）: github.com = `<利用者の GitHub アカウント>`
- 新しい PC・道具を足したら、ここに 1 行足す（エージェントが `/auto-loop setup` で足してもよい）
- 「AI のアカウント」は利用枠の単位。同じアカウントのエージェントは枠を分け合うので、同時に大きな作業をさせない。空・例のままなら、Claude のエージェント（道具が Claude Code・ID に `claude`）は別の PC でも全部同じアカウントとみなす。別のアカウントを使い分けるときだけ、**すべての Claude の行に**呼び名を書く（書いた行と空の行は別のアカウントになる）
- git ホスト（GitHub / GitLab）のアカウントは、案件ごとに `projects/<案件>/project.md` の表に書く
