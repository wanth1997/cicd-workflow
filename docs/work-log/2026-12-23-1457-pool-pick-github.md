## 2026-12-23 14:50 — pool-pick 遇到短時間的 GitHub 額度限制會等，不再直接失敗

**變更：** `pool-pick` 的請求被 GitHub 額度限制擋下時，依回應標頭等到恢復再重送，整次 pick 最多等 300 秒；超過就失敗，並寫明何時恢復。等待後會從第 1 頁重讀 runner 清單和主機狀態，不用等待前的舊資料判斷。其他 403（例如權限不足）照舊立刻失敗。

**為什麼：** 共用的個人 token 額度用完時，pick 會讓整個 CI 失敗，訊息也看不出原因。

**使用前要知道：** pick job 若設了 `timeout-minutes`，要 10 分鐘以上。沒有等待時請求數不變（一般 4 次）。

**驗證：** `pool-pick/test.sh` 720 例、`release-store/test.sh` 185 例、shellcheck、public safety scan、連結檢查。review 兩輪的發現都已修正。測試用模擬的回應，還沒在真的額度限制下跑過。
