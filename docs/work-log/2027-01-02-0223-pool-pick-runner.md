## 2027-01-02 02:25 — pool-pick 讀不到 runner 清單時，改看主機狀態選主機

**變更：** GitHub 額度限制擋住 runner 清單、等 300 秒內也不會恢復時，`pool-pick` 不再直接失敗。只要有主機的狀態是新的、正在接工作、列有這個 repo，而且每種需要的 slot 都有，就依狀態選它，並用一行 warning 寫明原因。

**為什麼：** 額度暫時用完會讓整個 CI 失敗，但主機狀態其實已經足夠選出主機。

**使用前要知道：**
- 只有回應本身確認是額度限制（HTTP 429、數字的 `retry-after`，或訊息提到 rate limit）才適用。權限不足、狀態過期、主機沒在接工作，或已看到 production runner，都照舊失敗。
- repo 的 runner 清單被擋住時，不會再去讀 runner group 清單，warning 會寫出這件事；那一次不檢查 group 清單。
- pick 開始前額度就已用完時，主機狀態也讀不到，仍會在有限的等待後失敗。
- 清單讀得到時，輸出和選擇都不變；不會改用 GitHub-hosted runner。

**驗證：** `pool-pick/test.sh` 783 例、shellcheck、YAML、public safety scan、連結檢查。review 一輪的發現都已修正。測試用模擬的回應，還沒在真的額度限制下跑過。
