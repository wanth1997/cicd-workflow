# Service CI/CD Onboarding Cookbook

> Status: onboarding guide
>
> Last updated: 2026-12-10
>
> Reference rollouts: Linkcourt, also known as PP Club; ZenIncome

這份 cookbook 說明新的 service 要如何套用本 repo 的 reusable GitHub
Actions workflow。目標是讓每個 service 只維護自己的業務腳本與環境設定，
把 checkout、runtime setup、cache、artifact、summary、安全預設值等 CI/CD
機械工作交給共用 workflow。

## 上線完成定義

一個新 service 完成 onboarding，至少要達成這些條件：

1. PR CI 在 branch 上跑綠，且 branch protection 已改成新的實際 check
   names。
2. Release Candidate workflow 可以從 default branch 產出 release artifact。
3. Deploy Dry Run 可以把 release artifact 安裝到 GitHub runner-local target。
4. Deploy Staging 可以針對指定 Release Candidate 產出 `staging-proof.json`。
5. Production Preflight 可以驗證 Release Candidate artifact 與 staging proof
   相符。
6. Production deploy 邏輯仍留在 service repo，直到該 service 已證明 staging、
   rollback、production approval 行為都可靠。

## 核心守則

- Reusable workflow 只負責共用 CI/CD mechanics；service repo 負責測試、建置、
  migration、health check、部署腳本與環境設定。
- 選擇符合 runtime family 的 reusable workflow：Python backend 用
  `*-node-python.yml`，Go backend 用 `*-go-node.yml`。不要為了套用共用流程而把
  service script 寫成偽裝成另一個 runtime。
- 依 [README 的版本規則](../README.md#versioning)釘選包含所需 inputs 的 release tag。
- PR CI 與 Release Candidate 之後，先驗證 runner-local 安裝。Telegram 通知、staging URL smoke 和 production health check 都是選用功能。
- Service runtime values 由消耗端保管。可提交的檔案與範例依[公開倉庫政策](public-repo-policy.md)檢查。
- 每次搬遷一個 workflow family，依[推進順序](#推進順序)驗證後再更新 branch protection。

## Service 適用性檢查

導入前先填完這張表。若答案不明確，先補 service repo 的腳本或文件，不要急著
接 reusable workflow。

| 項目 | 要確認的事 |
|---|---|
| Service id | 穩定、短、小寫，例如 Linkcourt/PP Club 使用 `ppclub`。測試報告與 dry-run artifact 名稱使用 `service_name`，release artifact 的前綴由 `release_artifact_prefix` 指定。 |
| Default branch | PR 與 push trigger 使用服務的實際 default branch。Staging 和 preflight 自動挑選 run 時使用 `release_branch`，其預設為 `master`。 |
| Runtime | Backend（Python `python_version` 或 Go `go_version_file`）與 Node frontend 版本（例如 Python `3.11` / Go `go.mod`、Node `24`）。 |
| Repo layout | backend/frontend 目錄、backend dependency file（Python `backend_dependency_file` 或 Go `go_dependency_file`）、NPM lockfile 都要固定。 |
| Backend suites | 至少要能分出 fast、migration regression、full shards。 |
| Migration check | 必須能使用 workflow 提供的 ephemeral `DATABASE_URL`，不能打到真實 DB。 |
| Frontend checks | 必須能用單一 script 完成 install、lint、test、build。 |
| Deploy Dry Run | 共用 dry run 會安裝 `backend_dependency_file` 的 pip 依賴並設定 Node。Go 服務先確認自己的建置方式符合這個介面。 |
| Release artifact | 必須能由 service script 建立可安裝的 release directory。 |
| Install contract | 必須支援 runner-local install，且能遵守 `--skip-migrations`、`--no-restart`。 |
| Staging/production | 初期只證明 runner-local 與 read-only health。SSH deploy 與真實 production deploy 留在 service repo。 |

## Service-Owned Script Contract

Reusable workflow 會呼叫 service repo 裡的 command。這些 command 要從 repo root
執行、可重複執行、失敗時用非 0 exit code、不要印出 secret。

| Command input | Workflow 提供 | Service script 必須做到 |
|---|---|---|
| `backend_ci_command` | `BACKEND_TEST_SUITE`；Python 提供 `PYTEST_JUNIT_XML`，Go 提供 `GO_TEST_JSON` | 依 suite 跑測試：Python 寫 JUnit XML 到 `PYTEST_JUNIT_XML`；Go 寫 `go test -json` 輸出到 `GO_TEST_JSON`。 |
| `migration_check_command` | Ephemeral `DATABASE_URL` | 對乾淨 PostgreSQL 跑 migration，並檢查 schema drift。 |
| `frontend_ci_command` | Node runtime 與 npm cache | 安裝 frontend dependencies，跑 lint/test/build。 |
| `build_release_command` | `REQUIRE_CLEAN` | 建立 release directory，並寫入 `$GITHUB_OUTPUT` 的 `release_id` 與 `release_dir`。 |
| `release_install_command` | `--release-dir`、`--target-root`、`--skip-migrations`、`--no-restart` | 安裝 artifact 到 target root，建立 `current` symlink，且在 skip/no-restart flags 存在時不得跑 migration 或重啟服務。 |
| `staging_smoke_command` | `BASE_URL`、`STAGING_TENANT_HOSTS` | `staging_base_url` 非空時必填，執行 read-only smoke check。 |
| `health_check_command` | Production base URL 作為第一個參數 | `production_base_url` 非空時必填，Production Preflight 取得明確 confirmation 後才執行 read-only health check。 |

`build_release_command` 產出的 release directory 至少要包含：

- `release-manifest.json`
- backend payload
- frontend build output

`release_install_command` 安裝完成後，三支 runner-local workflow 都會檢查以下項目。

- `<target-root>/current` 是 symlink
- `<target-root>/current/release-manifest.json` 是合法 JSON
- `<target-root>/current/deploy-audit.json` 是合法 JSON

Staging 和 preflight 還會檢查 `current/backend` 與 `current/frontend-dist` 兩個目錄。Preflight 會比對 staging manifest 和 release manifest 的完整 JSON，且至少一份 staging `deploy-audit.json` 的 `release_id` 必須與 release manifest 相同。

產生 staging proof 與執行 preflight 時，兩支 workflow 都讀取下列欄位。Go 服務接這段流程時也必須提供相同的 `database.alembic_head` 鍵。

```json
{
  "release_id": "service-20260525-abcdef0",
  "git_sha": "abcdef0123456789",
  "database": {
    "alembic_head": "0123456789ab"
  }
}
```

## 建議 Wrapper 檔案

每個 service repo 可依下表命名 caller workflow。以下用 `main` 示意事件分工。Staging 與 preflight 的範例使用 `master`，導入時請對齊實際分支。

事件分工：

- PR CI 只在 `pull_request` to `main` 執行，並作為完整 merge gate。
- 建議 Release Candidate 由 `push` to `main` 或手動觸發。兩個 runtime 的 RC 預設都會跑 backend full-test shards。若 PR CI 已負責完整測試，在 push wrapper 設 `run_backend_full_tests: false`，保留 migration、frontend 與 artifact build。
- Feature branch push 不建議呼叫 full reusable workflow；若需要，可在 service
  repo 自行加一個快速 lint/format workflow。

Telegram 的變數、secret 與傳送條件見[共用通知契約](service-contract.md#telegram-notifications)。服務若已有 `workflow_run` 監聽器統一發通知，可用 `telegram_notify_on: never` 跳過通知 job。

### Wrapper 範例索引

Python PR CI 提供含 trigger 的完整 caller YAML。Go PR CI 提供 input 表與 [pool runner 傳遞範例](reusable-workflows/pr-ci-go-node.md#runners)，其餘連結指向可放入 caller 的 `jobs` 範例。

| Caller workflow | 對應 reusable workflow 與 Wrapper Example |
|---|---|
| `.github/workflows/pr-ci.yml` | Python+Node 的[完整 caller](../examples/pr-ci-wrapper.yml)與[input 表](reusable-workflows/pr-ci-node-python.md#inputs)，以及 Go+Node 的[input 表](reusable-workflows/pr-ci-go-node.md#inputs) |
| `.github/workflows/release-candidate.yml` | Python+Node：[`release-candidate-node-python.md`](reusable-workflows/release-candidate-node-python.md#wrapper-example)；Go+Node：[`release-candidate-go-node.md`](reusable-workflows/release-candidate-go-node.md#wrapper-example) |
| `.github/workflows/deploy-dry-run.yml` | [`deploy-dry-run-artifact.md`](reusable-workflows/deploy-dry-run-artifact.md#wrapper-example) |
| `.github/workflows/deploy-staging.yml` | [`deploy-staging-artifact.md`](reusable-workflows/deploy-staging-artifact.md#wrapper-example) |
| `.github/workflows/production-preflight.yml` | [`production-preflight-artifact.md`](reusable-workflows/production-preflight-artifact.md#example-caller) |

## 推進順序

1. 先在 service repo 新增或整理 `ops/ci-cd/` scripts。所有 script 都要能在本機或
   GitHub runner 上從 repo root 執行。
2. 新增 PR CI wrapper，開一支測試 PR，確認 backend fast、migration tests、
   backend full shards、migration check、frontend checks 都跑綠。
3. 記錄 GitHub 顯示的實際 check names，再更新 branch protection。不要沿用舊
   workflow 的 required checks。
4. 新增 Release Candidate wrapper，從 default branch 跑一次。確認該分支的 push
   沒有重跑已交給 PR CI 的 backend full shards，release artifact 名稱由
   `release_artifact_prefix` 接上 `release_id`，符合下游的 `release_artifact_pattern`，且 artifact 裡有 manifest。
5. 新增 Deploy Dry Run wrapper，確認 runner-local install 會產生 `current`
   symlink、`release-manifest.json`、`deploy-audit.json`。
6. 新增 Deploy Staging wrapper。第一次建議指定 `release_run_id`，避免抓到不是
   這次測試的 latest successful run。
7. 新增 Production Preflight wrapper，指定同一個 `release_run_id` 與 staging
   proof。先不要傳 `production_base_url`；等 read-only health script 被審過後再
   加。
8. 整理 service README 或 runbook，記下 workflow tag、script contract、artifact
   naming、branch protection check names、人工 approval owner。

## Production Deploy 抽取準則

目前 reusable workflow 不包含真實 production deploy。只有在同一套模式至少被
多個 service 證明後，才考慮把 remote deploy 抽成 reusable workflow。抽取前必須
先具備：

- staging 已能證明同一個 Release Candidate artifact 被部署與 smoke tested。
- rollback script 已在 service repo 被測過，且能回到上一個 release。
- production deploy 有 GitHub Environment approval。
- migration strategy 已被文件化，包含 backward-compatible migration 與失敗處理。
- deploy script 能把 `release_id`、`git_sha`、`alembic_head` 寫進 deploy audit。
- secret、SSH key、server host、runtime env values 全部留在 consuming service
  repo 或 GitHub Environment。

## 升級與維護

- 每個 service 應以獨立 PR 升級 workflow tag，例如 `v0.6.0` 到 `v0.7.0`。
- 升級 PR 要重新跑 PR CI、Release Candidate、Deploy Dry Run。若 staging/preflight
  input contract 有變，也要重跑 Deploy Staging 與 Production Preflight。
- 若新增 input，優先提供 safe default；破壞性變更要發新 tag 並更新各 workflow
  文件。
- 若某個 service 需要特殊行為，先放在 service-owned script。只有當第二個 service
  也需要同一行為時，再評估抽到 reusable workflow。

## 常見失敗與處理

| 現象 | 優先檢查 |
|---|---|
| Deploy Staging 找不到 artifact | Release Candidate run 是否成功、`release_artifact_pattern` 是否符合 artifact name、artifact 是否過期。 |
| Release artifact upload 失敗 | `build_release_command` 是否有寫 `$GITHUB_OUTPUT` 的 `release_id` 與 `release_dir`。 |
| Staging proof 與 release 不符 | `release_run_id`、`staging_run_id` 是否選到同一次 release；manifest 是否被 install script 改寫。 |
| Production health 被拒絕 | `production_base_url` 不為空時，`confirm_production_health_check` 必須精確等於 `CALL_PRODUCTION_HEALTH`，且要提供 `health_check_command`。 |
| Migration check 打到真實 DB | `migration_check_command` 沒有使用 workflow 注入的 ephemeral `DATABASE_URL`。 |
| Branch protection 卡住 | Required check names 還是舊 workflow 名稱，或 reusable workflow 實際 check names 尚未更新。 |
| Test report 沒上傳 | Backend script 沒有把 JUnit XML 寫到 `PYTEST_JUNIT_XML`（Python）或把 `go test -json` 輸出寫到 `GO_TEST_JSON`（Go）。 |

## Onboarding Ticket Template

```markdown
## Service CI/CD onboarding

- Service id:
- Default branch:
- Backend runtime (`python_version` or `go_version_file`):
- Node version:
- Backend dir (Python PR CI):
- Frontend dir:
- Backend dependency file (`backend_dependency_file` or `go_dependency_file`):
- Frontend lockfile:
- Release artifact prefix:
- Workflow tag:
- PR CI check names:
- Release Candidate run id:
- Deploy Staging run id:
- Production approval owner:

### Required scripts

Use the [service-owned script contract](https://github.com/wanth1997/cicd-workflow/blob/main/docs/service-onboarding-cookbook.md#service-owned-script-contract) for command arguments and outputs.

- [ ] backend_ci_command:
- [ ] migration_check_command:
- [ ] frontend_ci_command:
- [ ] build_release_command:
- [ ] release_install_command:

### Conditional scripts

- [ ] staging_smoke_command (required when staging_base_url is non-empty):
- [ ] health_check_command (required when production_base_url is non-empty):

### Rollout

- [ ] PR CI green on branch
- [ ] Branch protection updated with actual check names
- [ ] Release Candidate artifact created
- [ ] Deploy Dry Run installed artifact runner-locally
- [ ] Deploy Staging produced staging proof
- [ ] Production Preflight matched release and staging proof
- [ ] Service runbook updated
```
