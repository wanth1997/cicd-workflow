## 新 action：release-store，用 prerelease 存放跨 run 的檔案

**變更：** `release-store` 有三個動作。`put` 先傳進草稿，每個檔的大小和 sha256 核對後才發布；`get` 全部檔案符合 sha256 才搬進目的地；`prune` 只刪指定前綴、prerelease、超過保留天數的 Release 和它的 tag。public repo 預設拒絕上傳。CI 加跑它的測試，shellcheck 改成檢查每個 action 的所有 `.sh`。

**為什麼：** 取代會計費的 Actions artifact 儲存。

**使用前要知道：** 同一前綴的 put 和 prune 要共用 concurrency group 並設 `queue: max`。已發布的 tag 不能再加檔。`target` 建議設成預設 branch，否則 workflow 檔不同的 commit 會被 GitHub 拒絕建 tag。

**驗證：** `release-store/test.sh` 185 例、`pool-pick/test.sh` 656 例、shellcheck、public safety scan、連結檢查。review 兩輪的發現都已修正。測試用模擬的 GitHub API，還沒對真的 GitHub 跑過，也還沒有 caller。
