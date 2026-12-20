## 2026-12-21 — pool-pick 有上限的 overflow

**改動摘要：** pool-pick 新增兩個選填 input：`max-overflow-per-run`（一個 run 最多幾個 heavy job 溢到非 prefer 主機）和 `max-overflow-ahead`（溢出時前面最多可以排幾個在等）。沒設時輸出和 v0.18.0 逐位元組相同。

**修改的檔案：**
- `.github/actions/pool-pick/pick.py` — 等待數只算超過空位的部分，上限包含邊界值；single、split 與 whole-run 都套用上限；whole-run 以最後一個 job 的等待數判斷；可以設成 0；被擋下時的 reason 算進整個 run 的 job
- `.github/actions/pool-pick/action.yml`、`README.md` — input 說明與規則 6
- `.github/actions/pool-pick/test.sh` — 共 621 個離線案例

**原因/備註：** pool-stage2 S6（ai-workflow 的計畫）。經三輪 review 後 READY，下一步是打 tag v0.19.0。
