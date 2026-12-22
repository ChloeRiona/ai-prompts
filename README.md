# Azure DevOps PR review toolkit

A local, evidence-based review workflow for Azure DevOps pull requests. The toolkit defines review and setup instructions, report templates, and an optional PowerShell coverage helper. It does not configure a repository automatically or post reviews.

## Prerequisites

- An AI assistant that can read local files and run authorized commands. Skill support is optional.
- Git, PowerShell 7.2 or later, Azure CLI and its `azure-devops` extension.
- Authorized read access to the Azure DevOps organization, repository, work items and, if used, build artifacts.
- A local clone of the repository to review.

Before using any AI service or sharing a report, check that your organization permits sending the relevant code, work items and artifacts to that service. Never put credentials in this toolkit.

## Setup

1. Place the toolkit in a local directory and set `PR_REVIEW_TOOLKIT_ROOT` to its absolute path. On Windows, for the current PowerShell session:

   ```powershell
   $env:PR_REVIEW_TOOLKIT_ROOT = 'C:\path\to\PRReviewToolkit'
   ```

   Set the variable in your user environment and restart your IDE to make it available to new sessions.
2. Ask your assistant to read `setup.md` from the toolkit directory and follow its `repository` mode. Review and approve the proposed configuration before it writes anything. The setup workflow stores local context under `repositories\`; add feature context only when useful.
3. In a fresh review chat, ask the assistant to read `review.md` from the toolkit directory and review an Azure DevOps PR by ID or URL. Select the configured repository if it is ambiguous.

Optional skill launchers are provided in `skills\review-azdo` and `skills\setup-pr-review`. For hosts that discover personal skills from `%USERPROFILE%\.copilot\skills` or `%USERPROFILE%\.kiro\skills`, copy each launcher directory into the appropriate host's skills directory, set the environment variable above, and restart the host. Discovery and slash-command support depend on the host. If available, use `/setup-pr-review repository` and `/review-azdo <PR ID>`; otherwise use the direct instructions above.

The review is advisory: it must not vote, post comments, update work items or modify the application. New local reports go under `reports\`.

## Optional coverage helper

The helper supports a specific Azure Container artifact containing a Cobertura report; it is not compatible with every pipeline. Create a local profile from `templates\coverage.example.json`, replacing every placeholder with verified values. Configure it only after confirming the pipeline, task names, report paths and repository identity:

```powershell
& "$env:PR_REVIEW_TOOLKIT_ROOT\scripts\Get-PrCoverage.ps1" `
  -PrId 123 -Profile 'C:\path\to\coverage.json'
```

Replace `123` with the PR ID. An optional `-BuildId` selects a run but does not bypass snapshot checks. The helper reads existing builds and artifacts, does not queue a build, and emits JSON. Operational errors terminate. A measured pass covers matched report entries only; reconcile them against the source inventory and the repository's actual coverage policy. Missing or unmatched evidence is not a pass.

## Keeping local data private

Repository profiles and reports can contain organization names, internal URLs, code or other sensitive information. The included `.gitignore` excludes `repositories\` and `reports\`, but it does not protect data placed elsewhere or files already tracked. Before publishing, inspect all files, ignored files and Git history for sensitive content and check your organization's sharing policy. Do not publish reports or profiles without authorization.
