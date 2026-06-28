#!/usr/bin/env bash
set -e
DEST=~/.claude/settings.json
[ -f "$DEST" ] && cp "$DEST" ~/.claude/old_settings_$(date -u +%Y%m%d-%H%M%S).json
mkdir -p ~/.claude
cat > "$DEST" << 'EOF'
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
EOF
