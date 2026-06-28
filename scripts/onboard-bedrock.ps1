$dest = "$HOME\.claude\settings.json"
if (Test-Path $dest) {
    Copy-Item $dest "$HOME\.claude\old_settings_$(Get-Date -AsUTC -Format 'yyyyMMdd-HHmmss').json"
}
New-Item -Force -Path "$HOME\.claude" -ItemType Directory | Out-Null
Set-Content $dest @'
{
    "awsAuthRefresh": "aws sso login --profile=<your-profile>",
    "env": {
        "ANTHROPIC_DEFAULT_HAIKU_MODEL": "global.anthropic.claude-haiku-4-5-20251001-v1:0",
        "ANTHROPIC_DEFAULT_OPUS_MODEL": "global.anthropic.claude-opus-4-5",
        "ANTHROPIC_DEFAULT_SONNET_MODEL": "global.anthropic.claude-sonnet-4-5",
        "AWS_PROFILE": "<your-profile>",
        "AWS_REGION": "eu-central-1",
        "CLAUDE_CODE_USE_BEDROCK": "1"
    }
}
'@
