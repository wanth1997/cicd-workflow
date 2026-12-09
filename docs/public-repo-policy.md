# Public Repository Policy

> Status: active policy
>
> Last updated: 2026-12-10

This repository is public. Assume every committed file can be read by anyone.

## Allowed

- reusable GitHub Actions workflow YAML
- generic helper scripts
- placeholder service manifests
- documentation for workflow inputs and outputs
- fake examples that use non-real domains, fake service names, and fake secret
  names
- secret names, when needed to document a contract

## Not Allowed

- GitHub secret values
- `.env` files or copied server environment files
- SSH private keys
- deploy user credentials
- real database URLs
- API keys, payment keys, LINE tokens, Telegram bot tokens, or webhook URLs
- staging or production logs
- customer data
- real private server inventory, including private hostnames and IP addresses
- copied runtime configuration from a service host

## Review Checklist

Before pushing:

1. Run `git status --short` and check every staged file.
2. Search for obvious secret patterns.
3. Confirm examples use fake values.
4. Confirm service-specific runtime values are placeholders or intentionally
   public.
5. Keep service secrets in the caller's GitHub secrets or on its target server.

## Local Documentation Checks

Use this command from a trusted copy of the policy. Run it at the root of
the checkout under review after staging new files. Git reads the two check
definitions from the reviewed `v0.13.0` commit. Both scans run with
`python3 -I -` to keep the candidate checkout off Python's import path.
Their working directory stays at the candidate root so they can read its
tracked files, including `.github/`. To use a newer baseline, review both
steps at that commit before changing the pinned SHA.

```bash
set -o pipefail
checks_commit=476af6b645a35bd8f636d81073943cbe23fb5fd1
git show "${checks_commit}:.github/workflows/ci.yml" | ruby -ryaml -e '
  steps = YAML.safe_load(STDIN.read).fetch("jobs").fetch("validate").fetch("steps")
  ["Check public safety boundary", "Check Markdown relative links"].each do |name|
    script = steps.find { |step| step["name"] == name }.fetch("run")
    isolated = script.sub(/^python3 - <</, "python3 -I - <<")
    abort("Unexpected Python launcher in #{name}") if isolated == script
    abort(name) unless system("bash", "-c", isolated)
  end'
```

The secret scan reports the file and line of a suspected value. The Markdown
scan resolves file paths. Review service-specific values against the policy
above and check section anchors separately.
