# claude-code-onboarding
Scripts for onboarding Claude Code, to ease the Claude Code onboarding and setup for customers

## Amazon Bedrock onboarding

Use the native script for your OS to add the required Claude Code on Amazon Bedrock settings to `~/.claude/settings.json` without silently overwriting existing values.

```bash
./scripts/onboard-bedrock-full.sh \
  --aws-profile my-sso-profile \
  --aws-region eu-central-1
```

```powershell
.\scripts\onboard-bedrock-full.ps1 `
  --aws-profile my-sso-profile `
  --aws-region eu-central-1
```

The native path does not require Node.js. On macOS, `onboard-bedrock-full.sh` uses the built-in `plutil`; on Windows 11, `onboard-bedrock-full.ps1` uses PowerShell's built-in JSON support. Windows users may also need a local execution policy that permits running `.ps1` files, such as `Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser`. Run `./scripts/onboard-bedrock-full.sh --help` or `.\scripts\onboard-bedrock-full.ps1 --help` for the full manual and official documentation link.
