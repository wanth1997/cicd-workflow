# 工作記錄

> 這個檔只留舊記錄，不再插入。新記錄一筆一檔，放在 [docs/work-log/](work-log/)，檔名 `YYYY-MM-DD-<slug>.md`。

<!--
新記錄追加在本註解下方（最新的在最前面）。每筆格式：

## YYYY-MM-DD HH:MM — 簡短標題

**改動摘要：** 一句話描述做了什麼

**修改的檔案：**
- `path/to/file` — 改了什麼

**原因/備註：** （選填，補充說明）

---
-->

## 2026-12-13 08:30 — pool-pick 依預估完成時間溢出到較慢主機（v0.14.0）

**改動摘要：** `pool-pick` 新增 `slowdown`（`vars.POOL_SLOWDOWN`，`host=factor`）與 `heavy-jobs`；設了 slowdown 時以 `ceil((busy+queued+heavy-jobs)/slots) × factor` 取最小者，平手給 prefer，全滿時 max-backlog 照舊。沒設時行為與 v0.13.0 相同。

**修改的檔案：**
- `.github/actions/pool-pick/{pick.py,action.yml,test.sh}` — 新規則、輸入驗證、+68 cases（共 259）。
- `README.md`、`docs/project-brief.md` — 規則說明、caller 範例（依 runner 放寬 timeout）、版本改為 v0.14.0。

**原因/備註：** WAN-1791（Wan D362）：Windows PC 排滿時，linkcourt CI 溢出到 Ubuntu PC。slowdown 列出不在 hosts 的主機會失敗，切換的 repo 要一起拿掉 `POOL_HOSTS`。

## 2026-12-10 07:10 — 文件對照 workflow 校正

**改動摘要：** 以 `.github/workflows/` 與 actions 的現行內容為準，校正 README、AGENTS、公開 repo 政策與各 workflow 使用說明（輸入、觸發條件、證據收集、部署 dry-run／staging／preflight 流程），補上合併批次分支前保護未追蹤私人草稿的步驟，本機文件檢查改用 `python3 -I -`；新增 `docs/README.md` 索引。workflow 與 action 檔本身未改。

**修改的檔案：**
- `README.md`、`AGENTS.md`、`docs/*.md` — 對齊現行 workflow 與 action。
- `docs/public-repo-policy.md` — 本機檢查改以 `python3 -I -` 執行固定版本的掃描。
- `docs/README.md` — 新增文件索引，含合併前保護未追蹤原稿的說明。
- `docs/work-log.md` — 本次紀錄。

**原因/備註：** 只動文件。Code review R1 NOT_READY（5 MAJOR）→ R2 NOT_READY（1 BLOCKER、1 MAJOR）→ R3 READY。範圍外（未修）：`.github/workflows/ci.yml:54,110` 以 `python3 -` 在待審目錄執行，可能載入目錄內模組，建議另案改為 `python3 -I -`。

## 2026-11-27 16:30 — pool-pick 只檢查主機 id 格式，預設主機改 win,ubuntu（v0.13.0）

**改動摘要：** `pool-pick` 的主機 id 改成只檢查格式（小寫字母開頭的小寫字母與數字，不能是 `auto`、`pool`、`github`），不再寫死 `pc`／`srv`；`hosts` 預設改 `win,ubuntu`、`prefer` 預設 `ubuntu`（沒有時取第一個）；fixture、測試與 README 跟著改名。

**修改的檔案：**
- `.github/actions/pool-pick/pick.py`、`action.yml` — `HOST_RE` 改格式檢查、保留字、預設值
- `.github/actions/pool-pick/fixtures/`、`test.sh` — 新 id 的 fixture；切換中途 `pc,ubuntu`、格式與保留字被拒的案例
- `.github/actions/pool-evidence/test.sh` — 範例 runner 名稱
- `README.md` — hosts／prefer 說明

**原因/備註：** runner 池主機改名 `pc`／`srv` → `win`／`ubuntu`（WAN-1034）。沒明寫 `hosts` 的呼叫端換到這版會讀 `win,ubuntu`；現有呼叫端都明寫，會在改名的呼叫端步驟一起改。

---

## 2026-11-22 18:55 — 建立 agent 文件並同步 reusable workflow 契約與範例

**改動摘要：** 新增公開安全邊界內的 `AGENTS.md`、`CLAUDE.md`、`docs/project-brief.md` 與 `docs/work-log.md`，`.gitignore` 補列 `.DS_Store`，同步所有 reusable workflow 文件狀態為 `active`、補齊缺少的 Inputs/Artifacts 表、統一範例 tag 至 `@v0.11.1`，並精簡 `docs/service-onboarding-cookbook.md` 的重複 YAML 與補齊 Go 規格。

**修改的檔案：**
- `.gitignore` — 加入 `.DS_Store`
- `AGENTS.md`、`CLAUDE.md` — 新增專案入口文件與單行 `@AGENTS.md` 匯入
- `docs/project-brief.md`、`docs/work-log.md` — 新增專案簡報與工作記錄
- `README.md`、`examples/pr-ci-wrapper.yml` — 統一範例 tag 為 `@v0.11.1`
- `docs/service-contract.md` — 狀態改為 `active contract`，依 workflow family 拆分 common inputs 並補齊 `pool-pick`/`pool-evidence` 索引
- `docs/reusable-workflows/*.md` — 狀態統一為 `active reusable workflow`，補齊 `release-candidate-{go-node,node-python}.md` 與 `deploy-dry-run-artifact.md` 的 Inputs／Secrets／Output Artifacts 表，統一範例 tag 至 `@v0.11.1`
- `docs/service-onboarding-cookbook.md` — 補齊 Go 服務欄位（`GO_TEST_JSON`、`go_version_file`、`go_dependency_file`），將重複的 5 段完整 caller YAML 改為索引表

**原因/備註：** 嚴格遵守 `docs/public-repo-policy.md`，所有新增與修改內容均不含 secret、內網主機／IP 或本機路徑。
