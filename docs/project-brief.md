# cicd-workflow

## 目標

提供公開、可重用的 GitHub Actions workflows 與 runner-pool composite actions，讓各服務倉庫只維護自己的業務腳本、環境設定與部署審核，把 checkout、runtime setup、cache、artifact、summary 與安全預設值等共用 CI/CD 機制集中在此維護。

## 架構 / 技術棧

- `.github/workflows/`: 7 支 active `workflow_call` reusable workflows（Python+Node 與 Go+Node 的 PR CI / Release Candidate，以及 runner-local Deploy Dry Run、Deploy Staging、Production Preflight）與本 repo 自身的靜態檢查 `ci.yml`。
- `.github/actions/pool-pick/` 與 `.github/actions/pool-evidence/` 使用 Bash 與 Python 標準函式庫。`pool-pick` 透過 `curl` 讀取 GitHub。兩者均有離線 fixture 測試腳本 `test.sh`，由 `shellcheck` 檢查。
- `.github/actions/release-store/` 是一支 Bash script，使用 `curl` 與 `jq`，用 caller 自己 repo 的 prerelease 在不同 run 之間交檔。離線測試 `test.sh` 以假的 `curl` 模擬 GitHub。
- `docs/` 與 `examples/`: 公開安全政策、服務契約、導入 cookbook、各 workflow 規格與 caller wrapper 範例。

## 目前狀態

本版文件對應 release tag `v0.20.0`。Python Release Candidate 自 `v0.12.0` 起支援略過已驗證的 migration 或 frontend 檢查。`v0.13.0` 的 `pool-pick` 預設讀取 `win,ubuntu`，並支援符合格式的自訂 host id；`v0.14.0` 新增 `slowdown`／`heavy-jobs` 依預估完成時間溢出；`v0.15.0` 新增 fast lane（規則 8）；`v0.16.0`–`v0.17.0` 新增獨立 light 主機選擇（規則 9）與 `light-jobs`；`v0.18.0` 新增 `split-heavy` 逐 job 預期完工拆分與 `runs_on_heavy_jobs`、`heavy_runners`、`heavy_slowdown` 輸出，並將不在 `hosts` 內的合法 `slowdown` 主機降級為 warning（未設 `split-heavy` 時與 `v0.17.0` 行為相同）；`v0.19.0` 新增 overflow 上限；`v0.20.0` 的 `pool-pick` 不再選 GitHub-hosted runner，並新增 `release-store`（[版本說明](../README.md#v0200)）。[Workflow 規格索引](README.md#reusable-workflows)與 [pool actions 說明](../README.md#pool-actions)列出各自的輸入、輸出與適用條件。

## 重要決策

- **永久 public 安全邊界**依[公開倉庫政策](public-repo-policy.md)維護。服務機密與執行環境資料由消耗端保管。
- **Caller 版本釘選**依 [README 的版本規則](../README.md#versioning)維護。Reusable workflow 使用 release tag，composite action 使用完整 commit SHA。
- **向後相容與職責切分**：新增 workflow inputs 優先提供安全預設值；遠端 SSH staging 與真實 production deploy 留在各服務倉庫，直到多服務驗證完畢。
- **Fixture 去敏化**：`.github/actions/pool-pick/fixtures/status-*.json` 一律使用假名稱（`example-app`、`pool-canary`、`example-host`）。

## 待辦 / 下一步

- 持續維護 reusable workflows 與 pool actions 的向後相容更新，變更 inputs/outputs 時同步更新 `docs/reusable-workflows/*.md` 與 `README.md`。
- 依 `docs/service-onboarding-cookbook.md` 協助新服務導入，僅在跨服務共同需求成熟時抽取新的共用 workflow。
