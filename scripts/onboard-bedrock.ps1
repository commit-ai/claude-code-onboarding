$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$DefaultOpusModel = 'global.anthropic.claude-opus-4-8'
$DefaultSonnetModel = 'global.anthropic.claude-sonnet-4-6'
$DefaultHaikuModel = 'global.anthropic.claude-haiku-4-5-20251001-v1:0'
$ScriptName = Split-Path -Leaf $PSCommandPath

function Print-Help {
  @"
Usage:
  $ScriptName --aws-profile PROFILE --aws-region REGION [options]

Configure Claude Code to use Amazon Bedrock by updating:
  <root_user_folder>\.claude\settings.json

Native entrypoints in this repo:
  - macOS shell: scripts/onboard-bedrock.sh
  - Windows 11 PowerShell: scripts/onboard-bedrock.ps1

Mandatory arguments:
  --aws-profile PROFILE       AWS profile to write to env.AWS_PROFILE
  --aws-region REGION         AWS region to write to env.AWS_REGION

Optional arguments:
  --opus-model MODEL          Default: $DefaultOpusModel
  --sonnet-model MODEL        Default: $DefaultSonnetModel
  --haiku-model MODEL         Default: $DefaultHaikuModel
  --bedrock-base_url URL      Writes env.ANTHROPIC_BEDROCK_BASE_URL when provided
  --root_user-folder PATH     Home folder that contains .claude\
  -h, --help                  Show this help text

Behavior:
  - Creates settings.json when it does not exist
  - Preserves unrelated settings
  - Prompts before changing any existing target value
  - Creates .claude\old_settings.json as a pre-change snapshot
  - Validates the staged JSON before replacing settings.json
  - Runs a Claude Code smoke test afterwards

Built-in requirements:
  - Windows 11 PowerShell
  - Execution policy that allows running local scripts (for example: Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser)
  - Claude Code CLI available in PATH

Official documentation:
  https://code.claude.com/docs/en/amazon-bedrock
"@ | Write-Output
}

function Fail {
  param([string]$Message)

  [Console]::Error.WriteLine("Error: $Message")
  exit 1
}

function Parse-Args {
  param([string[]]$Argv)

  $options = [ordered]@{
    AwsProfile      = ''
    AwsRegion       = ''
    OpusModel       = $DefaultOpusModel
    SonnetModel     = $DefaultSonnetModel
    HaikuModel      = $DefaultHaikuModel
    BedrockBaseUrl  = ''
    RootUserFolder  = ''
    Help            = $false
  }

  $valueFlags = @{
    '--aws-profile'      = 'AwsProfile'
    '--aws-region'       = 'AwsRegion'
    '--opus-model'       = 'OpusModel'
    '--sonnet-model'     = 'SonnetModel'
    '--haiku-model'      = 'HaikuModel'
    '--bedrock-base_url' = 'BedrockBaseUrl'
    '--root_user-folder' = 'RootUserFolder'
  }

  $index = 0
  while ($index -lt $Argv.Count) {
    $arg = [string]$Argv[$index]
    if ($arg -eq '-h' -or $arg -eq '--help') {
      $options.Help = $true
      $index += 1
      continue
    }

    $flag = $arg
    $value = $null
    $equalsIndex = $arg.IndexOf('=')
    if ($equalsIndex -ge 0) {
      $flag = $arg.Substring(0, $equalsIndex)
      $value = $arg.Substring($equalsIndex + 1)
    }

    if (-not $valueFlags.ContainsKey($flag)) {
      Fail "Unknown argument: $arg. Use --help to see supported options."
    }

    if ($null -eq $value) {
      if ($index + 1 -ge $Argv.Count) {
        Fail "$flag requires a value."
      }
      $value = [string]$Argv[$index + 1]
      $index += 2
    }
    else {
      $index += 1
    }

    $options[$valueFlags[$flag]] = $value
  }

  [pscustomobject]$options
}

function Require-NonEmpty {
  param(
    [string]$Flag,
    [string]$Value
  )

  if ([string]::IsNullOrWhiteSpace($Value)) {
    Fail "$Flag requires a non-empty value."
  }
}

function Test-CommandExists {
  param([string]$CommandName)

  return $null -ne (Get-Command $CommandName -ErrorAction SilentlyContinue)
}

function Find-RootUserFolder {
  param([string]$ExplicitPath)

  if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
    return [System.IO.Path]::GetFullPath($ExplicitPath)
  }

  $candidates = @(
    $env:USERPROFILE,
    $HOME,
    [Environment]::GetFolderPath('UserProfile')
  )

  foreach ($candidate in $candidates) {
    if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate -PathType Container)) {
      return [System.IO.Path]::GetFullPath($candidate)
    }
  }

  Fail 'Unable to determine the root user folder automatically. Pass --root_user-folder explicitly.'
}

function ConvertTo-PlainValue {
  param($Value)

  if ($null -eq $Value) {
    return $null
  }

  if ($Value -is [System.Collections.IDictionary]) {
    $map = [ordered]@{}
    foreach ($key in $Value.Keys) {
      $map[[string]$key] = ConvertTo-PlainValue $Value[$key]
    }
    return $map
  }

  if ($Value -is [pscustomobject]) {
    $map = [ordered]@{}
    foreach ($property in $Value.PSObject.Properties) {
      $map[$property.Name] = ConvertTo-PlainValue $property.Value
    }
    return $map
  }

  if ($Value -is [System.Collections.IEnumerable] -and -not ($Value -is [string])) {
    $items = @()
    foreach ($item in $Value) {
      $items += , (ConvertTo-PlainValue $item)
    }
    return $items
  }

  return $Value
}

function Clone-Value {
  param($Value)

  if ($Value -is [System.Collections.IDictionary]) {
    $clone = [ordered]@{}
    foreach ($key in $Value.Keys) {
      $clone[[string]$key] = Clone-Value $Value[$key]
    }
    return $clone
  }

  if ($Value -is [System.Collections.IEnumerable] -and -not ($Value -is [string])) {
    $items = @()
    foreach ($item in $Value) {
      $items += , (Clone-Value $item)
    }
    return $items
  }

  return $Value
}

function Test-JsonObject {
  param($Value)

  return $Value -is [System.Collections.IDictionary]
}

function ConvertTo-CompactJson {
  param($Value)

  return ConvertTo-Json -InputObject (ConvertTo-PlainValue $Value) -Depth 100 -Compress
}

function Read-JsonFile {
  param([string]$FilePath)

  try {
    $parsed = Get-Content -LiteralPath $FilePath -Raw | ConvertFrom-Json
  }
  catch {
    Fail "Unable to parse JSON at $FilePath: $($_.Exception.Message)"
  }

  return ConvertTo-PlainValue $parsed
}

function Compare-BaseUrlConflict {
  param(
    $ActualValue,
    [AllowNull()][string]$DesiredValue
  )

  if ($null -eq $DesiredValue) {
    return -not ($ActualValue -is [string] -and $ActualValue -ceq '')
  }

  return -not ($ActualValue -is [string] -and $ActualValue -ceq $DesiredValue)
}

function Confirm-IsInteractive {
  if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) {
    Fail 'Changing an existing target value requires interactive confirmation, but no TTY is available. Re-run this script in an interactive terminal.'
  }
}

function Confirm-Change {
  param(
    [string]$Path,
    $OldValue,
    $NewValue
  )

  Confirm-IsInteractive

  $prompt =
    "The setting `"$Path`" already has a different value.`n" +
    "  Old: $(ConvertTo-CompactJson $OldValue)`n" +
    "  New: $(ConvertTo-CompactJson $NewValue)`n" +
    'Apply this change? [Y/n]: '

  [Console]::Out.Write($prompt)
  $answer = [Console]::ReadLine()
  $normalized = if ($null -eq $answer) { '' } else { $answer.Trim().ToLowerInvariant() }
  if ($normalized -in @('', 'y', 'yes')) {
    return
  }

  Fail "User declined the requested change for `"$Path`". No updates were written."
}

function Fail-OnSessionEnvConflicts {
  param([AllowNull()][string]$DesiredBedrockBaseUrl)

  if ($env:CLAUDE_CODE_USE_ANTHROPIC_AWS -ceq '1') {
    Fail 'Session environment conflict: CLAUDE_CODE_USE_ANTHROPIC_AWS=1 is incompatible with Amazon Bedrock onboarding.'
  }
  if ($null -ne (Get-Item Env:CLAUDE_CODE_USE_BEDROCK -ErrorAction SilentlyContinue) -and $env:CLAUDE_CODE_USE_BEDROCK -cne '1') {
    Fail "Session environment conflict: CLAUDE_CODE_USE_BEDROCK=$(ConvertTo-CompactJson $env:CLAUDE_CODE_USE_BEDROCK) must be `"1`" or be unset before running this script."
  }
  if ($env:CLAUDE_CODE_USE_FOUNDRY -ceq '1') {
    Fail 'Session environment conflict: CLAUDE_CODE_USE_FOUNDRY=1 is incompatible with Amazon Bedrock onboarding.'
  }
  if ($env:CLAUDE_CODE_SKIP_BEDROCK_AUTH -ceq '1') {
    Fail 'Session environment conflict: CLAUDE_CODE_SKIP_BEDROCK_AUTH=1 is incompatible with Amazon Bedrock onboarding.'
  }
  if ($null -ne (Get-Item Env:ANTHROPIC_BASE_URL -ErrorAction SilentlyContinue) -and (Compare-BaseUrlConflict $env:ANTHROPIC_BASE_URL $DesiredBedrockBaseUrl)) {
    Fail "Session environment conflict: ANTHROPIC_BASE_URL=$(ConvertTo-CompactJson $env:ANTHROPIC_BASE_URL) does not match the requested Amazon Bedrock base URL $(ConvertTo-CompactJson $DesiredBedrockBaseUrl)."
  }
  if ($null -ne (Get-Item Env:ANTHROPIC_BEDROCK_BASE_URL -ErrorAction SilentlyContinue) -and (Compare-BaseUrlConflict $env:ANTHROPIC_BEDROCK_BASE_URL $DesiredBedrockBaseUrl)) {
    Fail "Session environment conflict: ANTHROPIC_BEDROCK_BASE_URL=$(ConvertTo-CompactJson $env:ANTHROPIC_BEDROCK_BASE_URL) does not match the requested Amazon Bedrock base URL $(ConvertTo-CompactJson $DesiredBedrockBaseUrl)."
  }
}

function Fail-OnFileEnvConflicts {
  param(
    [string]$SettingsPath,
    [System.Collections.IDictionary]$CurrentSettings,
    [AllowNull()][string]$DesiredBedrockBaseUrl
  )

  if (-not $CurrentSettings.Contains('env')) {
    return
  }

  $envSettings = $CurrentSettings['env']
  if (-not (Test-JsonObject $envSettings)) {
    return
  }

  if ($envSettings.Contains('CLAUDE_CODE_USE_ANTHROPIC_AWS') -and $envSettings['CLAUDE_CODE_USE_ANTHROPIC_AWS'] -ceq '1') {
    Fail "Settings conflict: $SettingsPath contains env.CLAUDE_CODE_USE_ANTHROPIC_AWS=`"1`"."
  }
  if ($envSettings.Contains('CLAUDE_CODE_USE_FOUNDRY') -and $envSettings['CLAUDE_CODE_USE_FOUNDRY'] -ceq '1') {
    Fail "Settings conflict: $SettingsPath contains env.CLAUDE_CODE_USE_FOUNDRY=`"1`"."
  }
  if ($envSettings.Contains('CLAUDE_CODE_SKIP_BEDROCK_AUTH') -and $envSettings['CLAUDE_CODE_SKIP_BEDROCK_AUTH'] -ceq '1') {
    Fail "Settings conflict: $SettingsPath contains env.CLAUDE_CODE_SKIP_BEDROCK_AUTH=`"1`"."
  }
  if ($envSettings.Contains('ANTHROPIC_BASE_URL') -and (Compare-BaseUrlConflict $envSettings['ANTHROPIC_BASE_URL'] $DesiredBedrockBaseUrl)) {
    Fail "Settings conflict: env.ANTHROPIC_BASE_URL=$(ConvertTo-CompactJson $envSettings['ANTHROPIC_BASE_URL']) does not match the requested Amazon Bedrock base URL $(ConvertTo-CompactJson $DesiredBedrockBaseUrl)."
  }
  if ($envSettings.Contains('ANTHROPIC_BEDROCK_BASE_URL') -and (Compare-BaseUrlConflict $envSettings['ANTHROPIC_BEDROCK_BASE_URL'] $DesiredBedrockBaseUrl)) {
    Fail "Settings conflict: env.ANTHROPIC_BEDROCK_BASE_URL=$(ConvertTo-CompactJson $envSettings['ANTHROPIC_BEDROCK_BASE_URL']) does not match the requested Amazon Bedrock base URL $(ConvertTo-CompactJson $DesiredBedrockBaseUrl)."
  }
}

function Write-Snapshot {
  param(
    [bool]$SettingsExists,
    [string]$SettingsPath,
    [string]$BackupPath
  )

  if (Test-Path -LiteralPath $BackupPath) {
    Fail "Refusing to overwrite the existing snapshot at $BackupPath. Move or remove that file before running this script again."
  }

  if ($SettingsExists) {
    Copy-Item -LiteralPath $SettingsPath -Destination $BackupPath -ErrorAction Stop
  }
  else {
    [System.IO.File]::WriteAllText($BackupPath, "{}$([Environment]::NewLine)", [System.Text.UTF8Encoding]::new($false))
  }
}

function Get-Conflicts {
  param(
    [System.Collections.IDictionary]$CurrentSettings,
    [string]$DesiredAwsAuthRefresh,
    [System.Collections.IDictionary]$DesiredEnv
  )

  $conflicts = @()

  if ($CurrentSettings.Contains('awsAuthRefresh') -and $CurrentSettings['awsAuthRefresh'] -cne $DesiredAwsAuthRefresh) {
    $conflicts += [pscustomobject]@{
      Path     = 'awsAuthRefresh'
      OldValue = $CurrentSettings['awsAuthRefresh']
      NewValue = $DesiredAwsAuthRefresh
    }
  }

  if ($CurrentSettings.Contains('env') -and -not (Test-JsonObject $CurrentSettings['env'])) {
    $conflicts += [pscustomobject]@{
      Path     = 'env'
      OldValue = $CurrentSettings['env']
      NewValue = $DesiredEnv
    }
    return , $conflicts
  }

  if (-not $CurrentSettings.Contains('env')) {
    return , $conflicts
  }

  $currentEnv = $CurrentSettings['env']
  foreach ($entry in $DesiredEnv.GetEnumerator()) {
    if ($currentEnv.Contains($entry.Key) -and $currentEnv[$entry.Key] -cne $entry.Value) {
      $conflicts += [pscustomobject]@{
        Path     = "env.$($entry.Key)"
        OldValue = $currentEnv[$entry.Key]
        NewValue = $entry.Value
      }
    }
  }

  return , $conflicts
}

function Build-NextSettings {
  param(
    [System.Collections.IDictionary]$CurrentSettings,
    [string]$DesiredAwsAuthRefresh,
    [System.Collections.IDictionary]$DesiredEnv
  )

  $nextSettings = Clone-Value $CurrentSettings
  $nextSettings['awsAuthRefresh'] = $DesiredAwsAuthRefresh

  $nextEnv = if ($nextSettings.Contains('env') -and (Test-JsonObject $nextSettings['env'])) {
    Clone-Value $nextSettings['env']
  }
  else {
    [ordered]@{}
  }

  foreach ($entry in $DesiredEnv.GetEnumerator()) {
    $nextEnv[$entry.Key] = $entry.Value
  }

  $nextSettings['env'] = $nextEnv
  return $nextSettings
}

function Validate-Settings {
  param(
    [string]$SettingsPath,
    [string]$DesiredAwsAuthRefresh,
    [System.Collections.IDictionary]$DesiredEnv
  )

  $finalSettings = Read-JsonFile $SettingsPath
  if (-not (Test-JsonObject $finalSettings)) {
    Fail "Validation failed: $SettingsPath does not contain a JSON object after writing."
  }
  if (-not $finalSettings.Contains('awsAuthRefresh') -or $finalSettings['awsAuthRefresh'] -cne $DesiredAwsAuthRefresh) {
    Fail 'Validation failed: awsAuthRefresh was not written as expected.'
  }
  if (-not $finalSettings.Contains('env') -or -not (Test-JsonObject $finalSettings['env'])) {
    Fail 'Validation failed: env is missing or is not a JSON object after writing.'
  }

  $finalEnv = $finalSettings['env']
  foreach ($entry in $DesiredEnv.GetEnumerator()) {
    if (-not $finalEnv.Contains($entry.Key) -or $finalEnv[$entry.Key] -cne $entry.Value) {
      Fail "Validation failed: env.$($entry.Key) was not written as expected."
    }
  }
}

function Run-ClaudeValidation {
  $claudeCommand = Get-Command claude -ErrorAction SilentlyContinue
  if ($null -eq $claudeCommand) {
    Fail "The 'claude' CLI is not available in PATH, so the required post-change validation cannot run."
  }

  $output = & $claudeCommand.Source -p 'Reply with exactly: OK' 2>&1
  $exitCode = $LASTEXITCODE
  $text = if ($output -is [System.Array]) {
    ($output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
  }
  else {
    [string]$output
  }

  if ($exitCode -eq 0 -and $text.TrimEnd("`r", "`n") -ceq 'OK') {
    Write-Output 'Claude Code is working'
    return
  }

  Write-Output 'Claude Code failed'
  if (-not [string]::IsNullOrWhiteSpace($text)) {
    [Console]::Out.Write($text)
    if (-not $text.EndsWith("`n")) {
      [Console]::Out.WriteLine()
    }
  }
  exit 1
}

function Main {
  $options = Parse-Args $args
  if ($options.Help) {
    Print-Help
    return
  }

  Require-NonEmpty '--aws-profile' $options.AwsProfile
  Require-NonEmpty '--aws-region' $options.AwsRegion
  Require-NonEmpty '--opus-model' $options.OpusModel
  Require-NonEmpty '--sonnet-model' $options.SonnetModel
  Require-NonEmpty '--haiku-model' $options.HaikuModel

  $desiredBedrockBaseUrl = if ([string]::IsNullOrWhiteSpace($options.BedrockBaseUrl)) { $null } else { $options.BedrockBaseUrl }
  $rootUserFolder = Find-RootUserFolder $options.RootUserFolder
  if (-not (Test-Path -LiteralPath $rootUserFolder -PathType Container)) {
    Fail "The root user folder does not exist or is not a directory: $rootUserFolder"
  }

  if (-not (Test-CommandExists 'claude')) {
    Fail "The 'claude' CLI is not available in PATH, so the required post-change validation cannot run."
  }

  Fail-OnSessionEnvConflicts $desiredBedrockBaseUrl

  $settingsDir = Join-Path $rootUserFolder '.claude'
  $settingsPath = Join-Path $settingsDir 'settings.json'
  $backupPath = Join-Path $settingsDir 'old_settings.json'
  $settingsExists = Test-Path -LiteralPath $settingsPath -PathType Leaf
  $currentSettings = [ordered]@{}

  if ($settingsExists) {
    $currentSettings = Read-JsonFile $settingsPath
    if (-not (Test-JsonObject $currentSettings)) {
      Fail "Expected $settingsPath to contain a JSON object at the top level."
    }
  }

  Fail-OnFileEnvConflicts $settingsPath $currentSettings $desiredBedrockBaseUrl

  New-Item -ItemType Directory -Path $settingsDir -Force | Out-Null
  Write-Snapshot $settingsExists $settingsPath $backupPath

  $desiredAwsAuthRefresh = "aws sso login --profile=$($options.AwsProfile)"
  $desiredEnv = [ordered]@{
    CLAUDE_CODE_USE_BEDROCK        = '1'
    AWS_PROFILE                    = $options.AwsProfile
    AWS_REGION                     = $options.AwsRegion
    ANTHROPIC_DEFAULT_OPUS_MODEL   = $options.OpusModel
    ANTHROPIC_DEFAULT_SONNET_MODEL = $options.SonnetModel
    ANTHROPIC_DEFAULT_HAIKU_MODEL  = $options.HaikuModel
  }

  if ($null -ne $desiredBedrockBaseUrl) {
    $desiredEnv['ANTHROPIC_BEDROCK_BASE_URL'] = $desiredBedrockBaseUrl
  }

  foreach ($conflict in (Get-Conflicts $currentSettings $desiredAwsAuthRefresh $desiredEnv)) {
    Confirm-Change $conflict.Path $conflict.OldValue $conflict.NewValue
  }

  $nextSettings = Build-NextSettings $currentSettings $desiredAwsAuthRefresh $desiredEnv
  $serialized = (ConvertTo-Json -InputObject (ConvertTo-PlainValue $nextSettings) -Depth 100) + [Environment]::NewLine
  $tempPath = Join-Path $settingsDir ("settings.json.tmp-{0}-{1}.json" -f $PID, [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())

  try {
    [System.IO.File]::WriteAllText($tempPath, $serialized, [System.Text.UTF8Encoding]::new($false))
    Validate-Settings $tempPath $desiredAwsAuthRefresh $desiredEnv
    Copy-Item -LiteralPath $tempPath -Destination $settingsPath -Force
    Validate-Settings $settingsPath $desiredAwsAuthRefresh $desiredEnv
  }
  finally {
    if (Test-Path -LiteralPath $tempPath) {
      Remove-Item -LiteralPath $tempPath -Force
    }
  }

  Run-ClaudeValidation
  Write-Output 'Please manually validate that Claude Code is using Amazon Bedrock and is working properly.'
}

Main @args
