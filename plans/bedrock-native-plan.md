# Native Bedrock Onboarding Plan

## Problem

Replace the current Node-backed Bedrock onboarding flow with a non-JavaScript version split by OS, while keeping the behavior that matters: argument parsing, conflict checks, backup creation, safe JSON updates, interactive overwrite confirmation, and the Claude smoke test. Atomic replacement is out of scope.

## Approach

1. Keep the split by platform instead of forcing one cross-platform script.
2. macOS: implement `onboard-bedrock-full.sh` with bash plus native `plutil` for JSON parsing and writing.
3. Windows 11: implement `onboard-bedrock-full.ps1` for the real logic, with no `.cmd` launcher.
4. Keep the native scripts alongside the current Node-backed flow temporarily instead of replacing it in the same change.
5. Update docs to describe the native scripts and their built-in requirements.
6. Validate the happy path and key failure paths with the smallest existing command-line checks available in this repo.

## Work Items

- Keep the new native scripts alongside the current implementation temporarily.
- Rewrite the macOS script using bash + `plutil`, preserving all required checks and prompts.
- Rewrite the Windows implementation in PowerShell as a `.ps1` entrypoint only.
- Update README usage and dependency notes to remove the Node.js story from the native path.
- Re-run the script-level checks with a fake `claude` binary for success and representative conflicts.

## Notes

- `plutil` is macOS-native and avoids `jq`, Python, and Node for JSON edits.
- PowerShell is the natural Windows-native JSON tool; it should own the Windows implementation instead of pushing JSON through batch.
- Since the old Node version stays for now, the README needs a short migration note so users know which entrypoint is the native one.
- Dropping atomic writes simplifies the plan, but the scripts still need staged validation and explicit failure messages before any destructive write.
