## pool-pick 不再選 GitHub-hosted runner

**變更：** `pool-pick` 只會選池子的主機、在主機上排隊，或讓 step 失敗。`mode: github` 移除；`github-heavy`、`github-light`、`max-backlog` 只印 warning。沒有主機 accepting 時，只要 `prefer` 能服務這個 repo 就排在它那裡。`workflow_run` 只在 private repo、而且觸發它的 run 來自同一個 repo 時受信任。

**為什麼：** 自己的 runner 掛掉時，寧可排隊或失敗，也不要改用付費的 GitHub-hosted runner。

**換 pin 前：** caller 要有 `if: always()` 的 required job 檢查 pick 成功，因為 skipped 的 required check 算通過。

**驗證：** `pool-pick/test.sh` 656 例、`pool-evidence/test.sh` 53 例、shellcheck、public safety scan、連結檢查。review R1 的六項都已修正。還沒打 tag，也還沒有 caller 換 pin。
