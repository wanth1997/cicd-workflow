# cicd-workflow

<!--
本檔上限 12,000 bytes：每個 session 都全文載入。
新規則全文寫進 docs/ 對應文件，本檔只加一行入口並在「文件索引」加一列。
設計決策記在 docs/project-brief.md 的「## 重要決策」。
-->

## 專案是什麼

Public repository hosting reusable GitHub Actions workflows (`.github/workflows/*.yml`), composite actions (`.github/actions/pool-pick`, `.github/actions/pool-evidence`, `.github/actions/release-store`), and public-safe CI/CD onboarding documentation.

## 架構速覽

- `.github/workflows/` contains [seven reusable workflows](docs/README.md#reusable-workflows) and this repository's [static CI](.github/workflows/ci.yml).
- `.github/actions/` contains `pool-pick`, `pool-evidence` and `release-store`, each with an offline `test.sh` suite. The pool actions use Bash and Python's standard library, and `pool-pick` uses `curl` for GitHub reads. `release-store` is one Bash script with `curl` and `jq`. Callers pin the actions by full commit SHA.
- `docs/` & `examples/`: public safety policy, service contract, onboarding cookbook, per-workflow reference docs, and caller wrapper examples.

## 驗證命令

審查文件時，從已審查的政策版本取得[公開安全掃描與 Markdown 連結檢查命令](docs/public-repo-policy.md#local-documentation-checks)，在待審版本的根目錄執行，章節錨點另行核對。

Workflow 與 action 的檢查命令如下。

```bash
ruby -ryaml -e 'Dir[".github/workflows/*.yml", ".github/actions/*/action.yml"].sort.each { |f| YAML.load_file(f) }'
shellcheck .github/actions/*/*.sh
bash .github/actions/pool-pick/test.sh
bash .github/actions/pool-evidence/test.sh
bash .github/actions/release-store/test.sh
```

## 專案特有規則與禁忌

- Follow the [public repository policy](docs/public-repo-policy.md) for secrets, infrastructure details, logs, and customer data. CI scans tracked files on pushes and PRs to `main` and on manual runs. Its Markdown link step runs on PRs to `main` and on manual runs.
- Keep reusable workflow changes backward-compatible via safe input defaults; update the matching `docs/reusable-workflows/<name>.md` when inputs, outputs, or artifacts change.
- `.github/actions/pool-pick/fixtures/status-*.json` must use sanitized fake names (`example-app`, `pool-canary`, `example-host`).

## 文件索引

| 什麼時候讀 | 文件 | 涵蓋 |
|---|---|---|
| 新增或修改任何檔案前 | [public-repo-policy.md](docs/public-repo-policy.md) | Public 安全紅線與發 PR 前掃描清單 |
| 查找或新增文件時 | [docs/README.md](docs/README.md) | 全部文件與各自用途 |
| 修改 `.github/actions/pool-*` 前 | [Pool Actions](README.md#pool-actions) | `pool-pick` 決策順序、inputs/outputs、`pool-evidence` cgroup 規則與 fixture 來源 |
| 修改 `.github/actions/release-store` 前 | [Release Store](README.md#release-store) | put／get／prune 的行為、inputs/outputs、權限與限制 |
| 修改 reusable workflows 前 | [service-contract.md](docs/service-contract.md)、[service-onboarding-cookbook.md](docs/service-onboarding-cookbook.md) | Caller 與 reusable workflow 職責切分、script 與 manifest 契約 |

## 相關文件

- [docs/project-brief.md](docs/project-brief.md)（架構與重要決策）、[docs/work-log.md](docs/work-log.md)
