#!/usr/bin/env bash
set -euo pipefail

DEFAULT_OPUS_MODEL='global.anthropic.claude-opus-4-8'
DEFAULT_SONNET_MODEL='global.anthropic.claude-sonnet-4-6'
DEFAULT_HAIKU_MODEL='global.anthropic.claude-haiku-4-5-20251001-v1:0'
SCRIPT_NAME="${0##*/}"

SHOW_HELP=0
AWS_PROFILE=''
AWS_REGION=''
OPUS_MODEL="$DEFAULT_OPUS_MODEL"
SONNET_MODEL="$DEFAULT_SONNET_MODEL"
HAIKU_MODEL="$DEFAULT_HAIKU_MODEL"
BEDROCK_BASE_URL=''
ROOT_USER_FOLDER=''
HAS_BEDROCK_BASE_URL=0

WORKING_SETTINGS=''
DESIRED_SETTINGS=''

cleanup() {
  if [[ -n "$WORKING_SETTINGS" && -f "$WORKING_SETTINGS" ]]; then
    rm -f "$WORKING_SETTINGS"
  fi
  if [[ -n "$DESIRED_SETTINGS" && -f "$DESIRED_SETTINGS" ]]; then
    rm -f "$DESIRED_SETTINGS"
  fi
}

trap cleanup EXIT

print_help() {
  cat <<EOF
Usage:
  ${SCRIPT_NAME} --aws-profile PROFILE --aws-region REGION [options]

Configure Claude Code to use Amazon Bedrock by updating:
  <root_user_folder>/.claude/settings.json

Native entrypoints in this repo:
  - macOS shell: scripts/onboard-bedrock.sh
  - Windows 11 PowerShell: scripts/onboard-bedrock.ps1

Mandatory arguments:
  --aws-profile PROFILE       AWS profile to write to env.AWS_PROFILE
  --aws-region REGION         AWS region to write to env.AWS_REGION

Optional arguments:
  --opus-model MODEL          Default: ${DEFAULT_OPUS_MODEL}
  --sonnet-model MODEL        Default: ${DEFAULT_SONNET_MODEL}
  --haiku-model MODEL         Default: ${DEFAULT_HAIKU_MODEL}
  --bedrock-base_url URL      Writes env.ANTHROPIC_BEDROCK_BASE_URL when provided
  --root_user-folder PATH     Home folder that contains .claude/
  -h, --help                  Show this help text

Behavior:
  - Creates settings.json when it does not exist
  - Preserves unrelated settings
  - Prompts before changing any existing target value
  - Creates .claude/old_settings.json as a pre-change snapshot
  - Validates the staged JSON before replacing settings.json
  - Runs a Claude Code smoke test afterwards

Built-in requirements:
  - macOS-provided bash and plutil
  - Claude Code CLI available in PATH

Official documentation:
  https://code.claude.com/docs/en/amazon-bedrock
EOF
}

fail() {
  printf 'Error: %s\n' "$1" >&2
  exit 1
}

json_quote_string() {
  local value="$1"
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//$'\n'/\\n}
  value=${value//$'\r'/\\r}
  value=${value//$'\t'/\\t}
  printf '"%s"' "$value"
}

desired_base_url_json() {
  if [[ "$HAS_BEDROCK_BASE_URL" -eq 1 ]]; then
    json_quote_string "$BEDROCK_BASE_URL"
  else
    printf 'null'
  fi
}

is_non_empty_value() {
  [[ "$1" =~ [^[:space:]] ]]
}

require_non_empty() {
  local flag="$1"
  local value="$2"
  if ! is_non_empty_value "$value"; then
    fail "${flag} requires a non-empty value."
  fi
}

resolve_path() {
  local input_path="$1"
  if [[ "$input_path" == /* ]]; then
    printf '%s\n' "$input_path"
  else
    printf '%s/%s\n' "$PWD" "$input_path"
  fi
}

parse_args() {
  while (($# > 0)); do
    case "$1" in
      -h|--help)
        SHOW_HELP=1
        shift
        ;;
      --aws-profile)
        (($# >= 2)) || fail '--aws-profile requires a value.'
        AWS_PROFILE="$2"
        shift 2
        ;;
      --aws-profile=*)
        AWS_PROFILE="${1#*=}"
        shift
        ;;
      --aws-region)
        (($# >= 2)) || fail '--aws-region requires a value.'
        AWS_REGION="$2"
        shift 2
        ;;
      --aws-region=*)
        AWS_REGION="${1#*=}"
        shift
        ;;
      --opus-model)
        (($# >= 2)) || fail '--opus-model requires a value.'
        OPUS_MODEL="$2"
        shift 2
        ;;
      --opus-model=*)
        OPUS_MODEL="${1#*=}"
        shift
        ;;
      --sonnet-model)
        (($# >= 2)) || fail '--sonnet-model requires a value.'
        SONNET_MODEL="$2"
        shift 2
        ;;
      --sonnet-model=*)
        SONNET_MODEL="${1#*=}"
        shift
        ;;
      --haiku-model)
        (($# >= 2)) || fail '--haiku-model requires a value.'
        HAIKU_MODEL="$2"
        shift 2
        ;;
      --haiku-model=*)
        HAIKU_MODEL="${1#*=}"
        shift
        ;;
      --bedrock-base_url)
        (($# >= 2)) || fail '--bedrock-base_url requires a value.'
        BEDROCK_BASE_URL="$2"
        shift 2
        ;;
      --bedrock-base_url=*)
        BEDROCK_BASE_URL="${1#*=}"
        shift
        ;;
      --root_user-folder)
        (($# >= 2)) || fail '--root_user-folder requires a value.'
        ROOT_USER_FOLDER="$2"
        shift 2
        ;;
      --root_user-folder=*)
        ROOT_USER_FOLDER="${1#*=}"
        shift
        ;;
      *)
        fail "Unknown argument: $1. Use --help to see supported options."
        ;;
    esac
  done
}

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

find_root_user_folder() {
  local explicit_path="$1"
  if is_non_empty_value "$explicit_path"; then
    resolve_path "$explicit_path"
    return
  fi

  if [[ -n "${HOME:-}" && -d "${HOME:-}" ]]; then
    printf '%s\n' "$HOME"
    return
  fi

  if [[ -n "${USERPROFILE:-}" && -d "${USERPROFILE:-}" ]]; then
    printf '%s\n' "$USERPROFILE"
    return
  fi

  fail 'Unable to determine the root user folder automatically. Pass --root_user-folder explicitly.'
}

compare_base_url_conflict() {
  local actual_value="$1"
  local desired_value="$2"
  local has_desired="$3"

  if [[ "$has_desired" -eq 0 ]]; then
    [[ "$actual_value" != '' ]]
    return
  fi

  [[ "$actual_value" != "$desired_value" ]]
}

json_path_exists() {
  local file_path="$1"
  local key_path="$2"
  plutil -extract "$key_path" raw -o - "$file_path" >/dev/null 2>&1
}

json_type() {
  local file_path="$1"
  local key_path="$2"
  plutil -type "$key_path" "$file_path" 2>/dev/null
}

json_get_raw() {
  local file_path="$1"
  local key_path="$2"
  plutil -extract "$key_path" raw -o - "$file_path"
}

json_get_json() {
  local file_path="$1"
  local key_path="$2"
  plutil -extract "$key_path" json -o - "$file_path"
}

json_render_value() {
  local file_path="$1"
  local key_path="$2"
  local value_type

  value_type="$(json_type "$file_path" "$key_path")"

  case "$value_type" in
    string)
      json_quote_string "$(json_get_raw "$file_path" "$key_path")"
      ;;
    bool|integer|float)
      json_get_raw "$file_path" "$key_path"
      ;;
    dictionary|array)
      json_get_json "$file_path" "$key_path"
      ;;
    *)
      fail "Unable to render JSON value at ${key_path}."
      ;;
  esac
}

json_upsert_string() {
  local file_path="$1"
  local key_path="$2"
  local value="$3"

  if json_path_exists "$file_path" "$key_path"; then
    plutil -replace "$key_path" -string "$value" "$file_path" >/dev/null
  else
    plutil -insert "$key_path" -string "$value" "$file_path" >/dev/null
  fi
}

json_upsert_json() {
  local file_path="$1"
  local key_path="$2"
  local json_value="$3"

  if json_path_exists "$file_path" "$key_path"; then
    plutil -replace "$key_path" -json "$json_value" "$file_path" >/dev/null
  else
    plutil -insert "$key_path" -json "$json_value" "$file_path" >/dev/null
  fi
}

ensure_json_object() {
  local file_path="$1"
  local display_path="$2"
  local first_char

  first_char="$(plutil -convert json -o - "$file_path" | tr -d '[:space:]' | cut -c1)"
  if [[ "$first_char" != '{' ]]; then
    fail "Expected ${display_path} to contain a JSON object at the top level."
  fi
}

confirm_is_interactive() {
  if [[ ! -t 0 || ! -t 1 ]]; then
    fail 'Changing an existing target value requires interactive confirmation, but no TTY is available. Re-run this script in an interactive terminal.'
  fi
}

confirm_change() {
  local path="$1"
  local old_value="$2"
  local new_value="$3"
  local answer
  local normalized_answer

  confirm_is_interactive

  printf 'The setting "%s" already has a different value.\n' "$path"
  printf '  Old: %s\n' "$old_value"
  printf '  New: %s\n' "$new_value"
  printf 'Apply this change? [Y/n]: '
  IFS= read -r answer
  normalized_answer="$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')"

  case "$normalized_answer" in
    ''|y|yes)
      ;;
    *)
      fail "User declined the requested change for \"${path}\". No updates were written."
      ;;
  esac
}

fail_on_session_env_conflicts() {
  if [[ "${CLAUDE_CODE_USE_ANTHROPIC_AWS:-}" == '1' ]]; then
    fail 'Session environment conflict: CLAUDE_CODE_USE_ANTHROPIC_AWS=1 is incompatible with Amazon Bedrock onboarding.'
  fi
  if [[ "${CLAUDE_CODE_USE_BEDROCK+x}" == 'x' && "${CLAUDE_CODE_USE_BEDROCK:-}" != '1' ]]; then
    fail "Session environment conflict: CLAUDE_CODE_USE_BEDROCK=$(json_quote_string "${CLAUDE_CODE_USE_BEDROCK}") must be \"1\" or be unset before running this script."
  fi
  if [[ "${CLAUDE_CODE_USE_FOUNDRY:-}" == '1' ]]; then
    fail 'Session environment conflict: CLAUDE_CODE_USE_FOUNDRY=1 is incompatible with Amazon Bedrock onboarding.'
  fi
  if [[ "${CLAUDE_CODE_SKIP_BEDROCK_AUTH:-}" == '1' ]]; then
    fail 'Session environment conflict: CLAUDE_CODE_SKIP_BEDROCK_AUTH=1 is incompatible with Amazon Bedrock onboarding.'
  fi
  if [[ "${ANTHROPIC_BASE_URL+x}" == 'x' ]] && compare_base_url_conflict "${ANTHROPIC_BASE_URL:-}" "$BEDROCK_BASE_URL" "$HAS_BEDROCK_BASE_URL"; then
    fail "Session environment conflict: ANTHROPIC_BASE_URL=$(json_quote_string "${ANTHROPIC_BASE_URL}") does not match the requested Amazon Bedrock base URL $(desired_base_url_json)."
  fi
  if [[ "${ANTHROPIC_BEDROCK_BASE_URL+x}" == 'x' ]] && compare_base_url_conflict "${ANTHROPIC_BEDROCK_BASE_URL:-}" "$BEDROCK_BASE_URL" "$HAS_BEDROCK_BASE_URL"; then
    fail "Session environment conflict: ANTHROPIC_BEDROCK_BASE_URL=$(json_quote_string "${ANTHROPIC_BEDROCK_BASE_URL}") does not match the requested Amazon Bedrock base URL $(desired_base_url_json)."
  fi
}

fail_on_file_env_conflicts() {
  local settings_path="$1"
  local file_path="$2"

  if ! json_path_exists "$file_path" 'env'; then
    return
  fi

  if [[ "$(json_type "$file_path" 'env')" != 'dictionary' ]]; then
    return
  fi

  if json_path_exists "$file_path" 'env.CLAUDE_CODE_USE_ANTHROPIC_AWS' && [[ "$(json_get_raw "$file_path" 'env.CLAUDE_CODE_USE_ANTHROPIC_AWS')" == '1' ]]; then
    fail "Settings conflict: ${settings_path} contains env.CLAUDE_CODE_USE_ANTHROPIC_AWS=\"1\"."
  fi
  if json_path_exists "$file_path" 'env.CLAUDE_CODE_USE_FOUNDRY' && [[ "$(json_get_raw "$file_path" 'env.CLAUDE_CODE_USE_FOUNDRY')" == '1' ]]; then
    fail "Settings conflict: ${settings_path} contains env.CLAUDE_CODE_USE_FOUNDRY=\"1\"."
  fi
  if json_path_exists "$file_path" 'env.CLAUDE_CODE_SKIP_BEDROCK_AUTH' && [[ "$(json_get_raw "$file_path" 'env.CLAUDE_CODE_SKIP_BEDROCK_AUTH')" == '1' ]]; then
    fail "Settings conflict: ${settings_path} contains env.CLAUDE_CODE_SKIP_BEDROCK_AUTH=\"1\"."
  fi
  if json_path_exists "$file_path" 'env.ANTHROPIC_BASE_URL' && compare_base_url_conflict "$(json_get_raw "$file_path" 'env.ANTHROPIC_BASE_URL')" "$BEDROCK_BASE_URL" "$HAS_BEDROCK_BASE_URL"; then
    fail "Settings conflict: env.ANTHROPIC_BASE_URL=$(json_render_value "$file_path" 'env.ANTHROPIC_BASE_URL') does not match the requested Amazon Bedrock base URL $(desired_base_url_json)."
  fi
  if json_path_exists "$file_path" 'env.ANTHROPIC_BEDROCK_BASE_URL' && compare_base_url_conflict "$(json_get_raw "$file_path" 'env.ANTHROPIC_BEDROCK_BASE_URL')" "$BEDROCK_BASE_URL" "$HAS_BEDROCK_BASE_URL"; then
    fail "Settings conflict: env.ANTHROPIC_BEDROCK_BASE_URL=$(json_render_value "$file_path" 'env.ANTHROPIC_BEDROCK_BASE_URL') does not match the requested Amazon Bedrock base URL $(desired_base_url_json)."
  fi
}

write_snapshot() {
  local settings_exists="$1"
  local settings_path="$2"
  local backup_path="$3"

  if [[ -e "$backup_path" ]]; then
    fail "Refusing to overwrite the existing snapshot at ${backup_path}. Move or remove that file before running this script again."
  fi

  if [[ "$settings_exists" -eq 1 ]]; then
    cp -p "$settings_path" "$backup_path"
  else
    local previous_umask
    previous_umask="$(umask)"
    umask 077
    printf '{}\n' >"$backup_path"
    umask "$previous_umask"
  fi
}

validate_settings() {
  local file_path="$1"
  local display_path="$2"
  local expected_aws_auth_refresh="$3"
  shift 3
  local desired_keys=("$@")

  ensure_json_object "$file_path" "$display_path"

  if ! json_path_exists "$file_path" 'awsAuthRefresh'; then
    fail 'Validation failed: awsAuthRefresh is missing after writing.'
  fi
  if [[ "$(json_get_raw "$file_path" 'awsAuthRefresh')" != "$expected_aws_auth_refresh" ]]; then
    fail 'Validation failed: awsAuthRefresh was not written as expected.'
  fi
  if ! json_path_exists "$file_path" 'env'; then
    fail 'Validation failed: env is missing after writing.'
  fi
  if [[ "$(json_type "$file_path" 'env')" != 'dictionary' ]]; then
    fail 'Validation failed: env is not a JSON object after writing.'
  fi

  local key
  for key in "${desired_keys[@]}"; do
    if ! json_path_exists "$file_path" "env.${key}"; then
      fail "Validation failed: env.${key} is missing after writing."
    fi
    if [[ "$(json_get_raw "$file_path" "env.${key}")" != "$(desired_env_value "$key")" ]]; then
      fail "Validation failed: env.${key} was not written as expected."
    fi
  done
}

run_claude_validation() {
  local output

  if ! command_exists 'claude'; then
    fail "The 'claude' CLI is not available in PATH, so the required post-change validation cannot run."
  fi

  if output="$(claude -p 'Reply with exactly: OK' 2>&1)"; then
    output="${output%"${output##*[!$'\r\n']}"}"
    if [[ "$output" == 'OK' ]]; then
      printf 'Claude Code is working\n'
      return
    fi
  fi

  printf 'Claude Code failed\n'
  if [[ -n "${output:-}" ]]; then
    printf '%s' "$output"
    [[ "$output" == *$'\n' ]] || printf '\n'
  fi
  exit 1
}

desired_env_value() {
  local key="$1"

  case "$key" in
    CLAUDE_CODE_USE_BEDROCK)
      printf '1'
      ;;
    AWS_PROFILE)
      printf '%s' "$AWS_PROFILE"
      ;;
    AWS_REGION)
      printf '%s' "$AWS_REGION"
      ;;
    ANTHROPIC_DEFAULT_OPUS_MODEL)
      printf '%s' "$OPUS_MODEL"
      ;;
    ANTHROPIC_DEFAULT_SONNET_MODEL)
      printf '%s' "$SONNET_MODEL"
      ;;
    ANTHROPIC_DEFAULT_HAIKU_MODEL)
      printf '%s' "$HAIKU_MODEL"
      ;;
    ANTHROPIC_BEDROCK_BASE_URL)
      printf '%s' "$BEDROCK_BASE_URL"
      ;;
    *)
      fail "Internal error: unexpected env key ${key}."
      ;;
  esac
}

main() {
  parse_args "$@"

  if [[ "$SHOW_HELP" -eq 1 ]]; then
    print_help
    return
  fi

  require_non_empty '--aws-profile' "$AWS_PROFILE"
  require_non_empty '--aws-region' "$AWS_REGION"
  require_non_empty '--opus-model' "$OPUS_MODEL"
  require_non_empty '--sonnet-model' "$SONNET_MODEL"
  require_non_empty '--haiku-model' "$HAIKU_MODEL"

  if is_non_empty_value "$BEDROCK_BASE_URL"; then
    HAS_BEDROCK_BASE_URL=1
  else
    BEDROCK_BASE_URL=''
  fi

  if ! command_exists 'plutil'; then
    fail "The 'plutil' CLI is required for native JSON updates on macOS."
  fi
  if ! command_exists 'claude'; then
    fail "The 'claude' CLI is not available in PATH, so the required post-change validation cannot run."
  fi

  local root_user_folder
  root_user_folder="$(find_root_user_folder "$ROOT_USER_FOLDER")"
  [[ -d "$root_user_folder" ]] || fail "The root user folder does not exist or is not a directory: ${root_user_folder}"

  fail_on_session_env_conflicts

  local settings_dir="${root_user_folder}/.claude"
  local settings_path="${settings_dir}/settings.json"
  local backup_path="${settings_dir}/old_settings.json"
  local settings_exists=0

  if [[ -e "$settings_path" ]]; then
    settings_exists=1
    WORKING_SETTINGS="$(mktemp "${TMPDIR:-/tmp}/onboard-bedrock-settings.XXXXXX.json")"
    if ! plutil -convert xml1 -o "$WORKING_SETTINGS" "$settings_path" >/dev/null 2>&1; then
      fail "Unable to parse JSON at ${settings_path}."
    fi
    ensure_json_object "$WORKING_SETTINGS" "$settings_path"
  else
    WORKING_SETTINGS="$(mktemp "${TMPDIR:-/tmp}/onboard-bedrock-settings.XXXXXX.json")"
    plutil -create xml1 "$WORKING_SETTINGS" >/dev/null
  fi

  fail_on_file_env_conflicts "$settings_path" "$WORKING_SETTINGS"

  mkdir -p "$settings_dir"
  write_snapshot "$settings_exists" "$settings_path" "$backup_path"

  local desired_aws_auth_refresh="aws sso login --profile=${AWS_PROFILE}"

  DESIRED_SETTINGS="$(mktemp "${TMPDIR:-/tmp}/onboard-bedrock-desired.XXXXXX.json")"
  plutil -create xml1 "$DESIRED_SETTINGS" >/dev/null
  plutil -insert env -json '{}' "$DESIRED_SETTINGS" >/dev/null
  json_upsert_string "$DESIRED_SETTINGS" 'awsAuthRefresh' "$desired_aws_auth_refresh"

  local env_key
  local desired_keys=(
    CLAUDE_CODE_USE_BEDROCK
    AWS_PROFILE
    AWS_REGION
    ANTHROPIC_DEFAULT_OPUS_MODEL
    ANTHROPIC_DEFAULT_SONNET_MODEL
    ANTHROPIC_DEFAULT_HAIKU_MODEL
  )
  if [[ "$HAS_BEDROCK_BASE_URL" -eq 1 ]]; then
    desired_keys+=(ANTHROPIC_BEDROCK_BASE_URL)
  fi

  for env_key in "${desired_keys[@]}"; do
    json_upsert_string "$DESIRED_SETTINGS" "env.${env_key}" "$(desired_env_value "$env_key")"
  done

  local desired_env_json
  desired_env_json="$(json_get_json "$DESIRED_SETTINGS" 'env')"
  local replace_env_entirely=0

  if json_path_exists "$WORKING_SETTINGS" 'awsAuthRefresh'; then
    local current_aws_auth_refresh
    current_aws_auth_refresh="$(json_get_raw "$WORKING_SETTINGS" 'awsAuthRefresh')"
    if [[ "$current_aws_auth_refresh" != "$desired_aws_auth_refresh" ]]; then
      confirm_change 'awsAuthRefresh' "$(json_render_value "$WORKING_SETTINGS" 'awsAuthRefresh')" "$(json_render_value "$DESIRED_SETTINGS" 'awsAuthRefresh')"
    fi
  fi

  if json_path_exists "$WORKING_SETTINGS" 'env'; then
    if [[ "$(json_type "$WORKING_SETTINGS" 'env')" != 'dictionary' ]]; then
      confirm_change 'env' "$(json_render_value "$WORKING_SETTINGS" 'env')" "$desired_env_json"
      replace_env_entirely=1
    else
      for env_key in "${desired_keys[@]}"; do
        if json_path_exists "$WORKING_SETTINGS" "env.${env_key}" && [[ "$(json_get_raw "$WORKING_SETTINGS" "env.${env_key}")" != "$(desired_env_value "$env_key")" ]]; then
          confirm_change "env.${env_key}" "$(json_render_value "$WORKING_SETTINGS" "env.${env_key}")" "$(json_render_value "$DESIRED_SETTINGS" "env.${env_key}")"
        fi
      done
    fi
  fi

  json_upsert_string "$WORKING_SETTINGS" 'awsAuthRefresh' "$desired_aws_auth_refresh"

  if [[ "$replace_env_entirely" -eq 1 ]] || ! json_path_exists "$WORKING_SETTINGS" 'env'; then
    json_upsert_json "$WORKING_SETTINGS" 'env' "$desired_env_json"
  else
    for env_key in "${desired_keys[@]}"; do
      json_upsert_string "$WORKING_SETTINGS" "env.${env_key}" "$(desired_env_value "$env_key")"
    done
  fi

  plutil -convert json -r "$WORKING_SETTINGS" >/dev/null
  validate_settings "$WORKING_SETTINGS" "$settings_path (staged copy)" "$desired_aws_auth_refresh" "${desired_keys[@]}"

  cp "$WORKING_SETTINGS" "$settings_path"
  if [[ "$settings_exists" -eq 1 ]]; then
    chmod "$(stat -f '%Lp' "$backup_path")" "$settings_path"
  else
    chmod 600 "$settings_path"
  fi

  validate_settings "$settings_path" "$settings_path" "$desired_aws_auth_refresh" "${desired_keys[@]}"
  run_claude_validation
  printf 'Please manually validate that Claude Code is using Amazon Bedrock and is working properly.\n'
}

main "$@"
