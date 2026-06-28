import json
import os
import select
import shutil
import stat
import subprocess
import tempfile
import textwrap
import time
import unittest
from dataclasses import dataclass
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent
ONBOARDING_DIR = REPO_ROOT / "scripts"
WORKSPACE_ROOT = REPO_ROOT / ".test-tmp"
WORKSPACE_ROOT.mkdir(exist_ok=True)

DEFAULT_PROFILE = "test-profile"
DEFAULT_REGION = "eu-central-1"
SUCCESS_LINE = "Claude Code is working"
MANUAL_VALIDATION_LINE = (
    "Please manually validate that Claude Code is using Amazon Bedrock and is working properly."
)


@dataclass(frozen=True)
class ScriptVariant:
    name: str
    script_path: Path

    def availability(self) -> tuple[bool, str]:
        raise NotImplementedError

    def command(self, script_args: list[str]) -> list[str]:
        raise NotImplementedError


@dataclass(frozen=True)
class BashVariant(ScriptVariant):
    def availability(self) -> tuple[bool, str]:
        if shutil.which("bash") is None:
            return False, "bash is required to run onboard-bedrock-full.sh"
        if shutil.which("plutil") is None:
            return False, "plutil is required to run onboard-bedrock-full.sh"
        return True, ""

    def command(self, script_args: list[str]) -> list[str]:
        return [
            "bash",
            str(self.script_path),
            *script_args,
        ]


@dataclass(frozen=True)
class PowerShellVariant(ScriptVariant):
    def availability(self) -> tuple[bool, str]:
        runner = self._runner()
        if runner is None:
            return False, "pwsh or powershell is required to run onboard-bedrock-full.ps1"
        return True, ""

    def command(self, script_args: list[str]) -> list[str]:
        runner = self._runner()
        if runner is None:
            raise RuntimeError("PowerShell runner is not available")

        executable, prefix = runner
        return [
            executable,
            *prefix,
            str(self.script_path),
            *script_args,
        ]

    @staticmethod
    def _runner() -> tuple[str, list[str]] | None:
        if shutil.which("pwsh") is not None:
            return "pwsh", ["-NoLogo", "-NoProfile", "-File"]
        if shutil.which("powershell") is not None:
            return "powershell", ["-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]
        return None


class NativeOnboardingScriptTestMixin:
    variant: ScriptVariant

    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        available, reason = cls.variant.availability()
        if not available:
            raise unittest.SkipTest(reason)

    def make_workspace(self, claude_mode: str = "success") -> Path:
        workspace = Path(
            tempfile.mkdtemp(prefix=f"{self.variant.name}-", dir=WORKSPACE_ROOT)
        )
        self.addCleanup(lambda: shutil.rmtree(workspace, ignore_errors=True))
        self.create_fake_claude_bin(workspace / "bin", claude_mode)
        return workspace

    def create_fake_claude_bin(self, bin_dir: Path, mode: str) -> None:
        bin_dir.mkdir(parents=True, exist_ok=True)

        if mode == "success":
            shell_script = textwrap.dedent(
                """\
                #!/usr/bin/env bash
                if [[ "$#" -eq 2 && "$1" == "-p" && "$2" == "Reply with exactly: OK" ]]; then
                  printf 'OK\\n'
                  exit 0
                fi
                printf 'unexpected args\\n' >&2
                exit 1
                """
            )
            cmd_script = textwrap.dedent(
                """\
                @echo off
                if "%~1"=="-p" if "%~2"=="Reply with exactly: OK" (
                  echo OK
                  exit /b 0
                )
                echo unexpected args 1>&2
                exit /b 1
                """
            )
            ps1_script = textwrap.dedent(
                """\
                if ($args.Count -eq 2 -and $args[0] -ceq '-p' -and $args[1] -ceq 'Reply with exactly: OK') {
                  Write-Output 'OK'
                  exit 0
                }
                [Console]::Error.WriteLine('unexpected args')
                exit 1
                """
            )
        elif mode == "failure":
            shell_script = textwrap.dedent(
                """\
                #!/usr/bin/env bash
                printf 'simulated claude failure\\n' >&2
                exit 1
                """
            )
            cmd_script = textwrap.dedent(
                """\
                @echo off
                echo simulated claude failure 1>&2
                exit /b 1
                """
            )
            ps1_script = textwrap.dedent(
                """\
                [Console]::Error.WriteLine('simulated claude failure')
                exit 1
                """
            )
        else:
            raise ValueError(f"Unsupported claude mode: {mode}")

        shell_path = bin_dir / "claude"
        shell_path.write_text(shell_script, encoding="utf-8")
        shell_path.chmod(shell_path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

        cmd_path = bin_dir / "claude.cmd"
        cmd_path.write_text(cmd_script, encoding="utf-8")

        ps1_path = bin_dir / "claude.ps1"
        ps1_path.write_text(ps1_script, encoding="utf-8")

    def default_args(self, root_user_folder: Path, include_root_user_folder: bool = True) -> list[str]:
        args = [
            "--aws-profile",
            DEFAULT_PROFILE,
            "--aws-region",
            DEFAULT_REGION,
        ]
        if include_root_user_folder:
            args.extend(["--root_user-folder", str(root_user_folder)])
        return args

    def build_env(self, workspace: Path, env_overrides: dict[str, str | None] | None = None) -> dict[str, str]:
        env = os.environ.copy()
        env["PATH"] = str(workspace / "bin") + os.pathsep + env.get("PATH", "")

        for key, value in (env_overrides or {}).items():
            if value is None:
                env.pop(key, None)
            else:
                env[key] = value

        return env

    def run_script(
        self,
        workspace: Path,
        script_args: list[str] | None = None,
        env_overrides: dict[str, str | None] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        root_user_folder = workspace / "home"
        root_user_folder.mkdir(parents=True, exist_ok=True)
        args = script_args or self.default_args(root_user_folder)

        return subprocess.run(
            self.variant.command(args),
            cwd=REPO_ROOT,
            env=self.build_env(workspace, env_overrides),
            text=True,
            capture_output=True,
            check=False,
        )

    def run_script_in_tty(self, workspace: Path, script_args: list[str], reply: str) -> tuple[int, str]:
        if os.name != "posix":
            self.skipTest("Pseudo-terminal prompt coverage requires POSIX pty support")

        import pty

        master_fd, slave_fd = pty.openpty()
        process = subprocess.Popen(
            self.variant.command(script_args),
            cwd=REPO_ROOT,
            env=self.build_env(workspace),
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            text=False,
            close_fds=True,
        )
        os.close(slave_fd)

        output = ""
        prompt = "Apply this change? [Y/n]: "
        deadline = time.time() + 10

        try:
            while prompt not in output and process.poll() is None:
                if time.time() > deadline:
                    self.fail(f"Timed out waiting for confirmation prompt. Output so far:\n{output}")

                ready, _, _ = select.select([master_fd], [], [], 0.1)
                if not ready:
                    continue

                chunk = os.read(master_fd, 4096).decode("utf-8", errors="replace")
                if chunk:
                    output += chunk

            os.write(master_fd, reply.encode("utf-8"))

            while process.poll() is None:
                ready, _, _ = select.select([master_fd], [], [], 0.1)
                if not ready:
                    continue

                chunk = os.read(master_fd, 4096).decode("utf-8", errors="replace")
                if chunk:
                    output += chunk

            while True:
                ready, _, _ = select.select([master_fd], [], [], 0)
                if not ready:
                    break
                chunk = os.read(master_fd, 4096).decode("utf-8", errors="replace")
                if chunk:
                    output += chunk
                else:
                    break
        finally:
            os.close(master_fd)

        return process.returncode or 0, output

    def write_settings(self, workspace: Path, settings: dict) -> Path:
        settings_path = workspace / "home" / ".claude" / "settings.json"
        settings_path.parent.mkdir(parents=True, exist_ok=True)
        settings_path.write_text(json.dumps(settings, indent=2) + "\n", encoding="utf-8")
        return settings_path

    def read_json(self, path: Path) -> dict:
        return json.loads(path.read_text(encoding="utf-8"))

    def settings_paths(self, workspace: Path) -> tuple[Path, Path]:
        settings_dir = workspace / "home" / ".claude"
        return settings_dir / "settings.json", settings_dir / "old_settings.json"

    def assert_common_success_lines(self, stdout: str) -> None:
        self.assertIn(SUCCESS_LINE, stdout)
        self.assertIn(MANUAL_VALIDATION_LINE, stdout)

    def assert_desired_values(self, settings: dict) -> None:
        self.assertEqual(settings["awsAuthRefresh"], f"aws sso login --profile={DEFAULT_PROFILE}")
        self.assertEqual(settings["env"]["CLAUDE_CODE_USE_BEDROCK"], "1")
        self.assertEqual(settings["env"]["AWS_PROFILE"], DEFAULT_PROFILE)
        self.assertEqual(settings["env"]["AWS_REGION"], DEFAULT_REGION)
        self.assertEqual(
            settings["env"]["ANTHROPIC_DEFAULT_OPUS_MODEL"],
            "global.anthropic.claude-opus-4-8",
        )
        self.assertEqual(
            settings["env"]["ANTHROPIC_DEFAULT_SONNET_MODEL"],
            "global.anthropic.claude-sonnet-4-6",
        )
        self.assertEqual(
            settings["env"]["ANTHROPIC_DEFAULT_HAIKU_MODEL"],
            "global.anthropic.claude-haiku-4-5-20251001-v1:0",
        )
        self.assertNotIn("ANTHROPIC_BEDROCK_BASE_URL", settings["env"])

    def test_help_mentions_official_documentation(self) -> None:
        workspace = self.make_workspace()

        result = self.run_script(workspace, script_args=["--help"])

        self.assertEqual(result.returncode, 0, msg=result.stderr)
        self.assertIn("https://code.claude.com/docs/en/amazon-bedrock", result.stdout)

    def test_missing_mandatory_arguments_fail_immediately(self) -> None:
        workspace = self.make_workspace()
        root_user_folder = workspace / "home"
        root_user_folder.mkdir(parents=True, exist_ok=True)

        cases = [
            (
                "missing profile",
                ["--aws-region", DEFAULT_REGION, "--root_user-folder", str(root_user_folder)],
                "--aws-profile requires a non-empty value.",
            ),
            (
                "missing region",
                ["--aws-profile", DEFAULT_PROFILE, "--root_user-folder", str(root_user_folder)],
                "--aws-region requires a non-empty value.",
            ),
        ]

        for label, args, expected_error in cases:
            with self.subTest(label=label):
                result = self.run_script(workspace, script_args=args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected_error, result.stderr)

    def test_invalid_root_user_folder_fails_immediately(self) -> None:
        workspace = self.make_workspace()
        invalid_root = workspace / "missing-home"

        result = self.run_script(
            workspace,
            script_args=[
                "--aws-profile",
                DEFAULT_PROFILE,
                "--aws-region",
                DEFAULT_REGION,
                "--root_user-folder",
                str(invalid_root),
            ],
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("The root user folder does not exist or is not a directory:", result.stderr)

    def test_creates_settings_when_missing(self) -> None:
        workspace = self.make_workspace()

        result = self.run_script(workspace)

        self.assertEqual(result.returncode, 0, msg=result.stderr)
        self.assert_common_success_lines(result.stdout)

        settings_path, backup_path = self.settings_paths(workspace)
        self.assertTrue(settings_path.exists())
        self.assertTrue(backup_path.exists())
        self.assertEqual(self.read_json(backup_path), {})
        self.assert_desired_values(self.read_json(settings_path))

    def test_writes_optional_bedrock_base_url_when_requested(self) -> None:
        workspace = self.make_workspace()
        root_user_folder = workspace / "home"
        root_user_folder.mkdir(parents=True, exist_ok=True)
        requested_base_url = "https://bedrock.example.invalid"

        result = self.run_script(
            workspace,
            script_args=self.default_args(root_user_folder)
            + ["--bedrock-base_url", requested_base_url],
        )

        self.assertEqual(result.returncode, 0, msg=result.stderr)
        settings_path, _ = self.settings_paths(workspace)
        self.assertEqual(
            self.read_json(settings_path)["env"]["ANTHROPIC_BEDROCK_BASE_URL"],
            requested_base_url,
        )

    def test_preserves_unrelated_settings_and_creates_backup(self) -> None:
        workspace = self.make_workspace()
        original_settings = {
            "theme": "dark",
            "env": {
                "KEEP": "1",
            },
        }
        self.write_settings(workspace, original_settings)

        result = self.run_script(workspace)

        self.assertEqual(result.returncode, 0, msg=result.stderr)
        self.assert_common_success_lines(result.stdout)

        settings_path, backup_path = self.settings_paths(workspace)
        final_settings = self.read_json(settings_path)
        self.assertEqual(final_settings["theme"], "dark")
        self.assertEqual(final_settings["env"]["KEEP"], "1")
        self.assert_desired_values(final_settings)
        self.assertEqual(self.read_json(backup_path), original_settings)

    def test_rejects_hard_settings_conflict_before_writing(self) -> None:
        workspace = self.make_workspace()
        original_settings = {
            "env": {
                "CLAUDE_CODE_USE_FOUNDRY": "1",
            },
        }
        settings_path = self.write_settings(workspace, original_settings)

        result = self.run_script(workspace)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Settings conflict: ', result.stderr)
        self.assertIn('env.CLAUDE_CODE_USE_FOUNDRY="1"', result.stderr)

        _, backup_path = self.settings_paths(workspace)
        self.assertFalse(backup_path.exists())
        self.assertEqual(self.read_json(settings_path), original_settings)

    def test_rejects_session_env_conflicts_before_writing(self) -> None:
        workspace = self.make_workspace()
        root_user_folder = workspace / "home"
        root_user_folder.mkdir(parents=True, exist_ok=True)

        cases = [
            (
                "anthropic aws flag",
                {},
                {"CLAUDE_CODE_USE_ANTHROPIC_AWS": "1"},
                "Session environment conflict: CLAUDE_CODE_USE_ANTHROPIC_AWS=1",
            ),
            (
                "bedrock use flag wrong value",
                {},
                {"CLAUDE_CODE_USE_BEDROCK": "0"},
                'Session environment conflict: CLAUDE_CODE_USE_BEDROCK="0"',
            ),
            (
                "foundry flag",
                {},
                {"CLAUDE_CODE_USE_FOUNDRY": "1"},
                "Session environment conflict: CLAUDE_CODE_USE_FOUNDRY=1",
            ),
            (
                "skip auth flag",
                {},
                {"CLAUDE_CODE_SKIP_BEDROCK_AUTH": "1"},
                "Session environment conflict: CLAUDE_CODE_SKIP_BEDROCK_AUTH=1",
            ),
            (
                "anthropic base url present when desired is empty",
                {},
                {"ANTHROPIC_BASE_URL": "https://session.example.invalid"},
                "Session environment conflict: ANTHROPIC_BASE_URL=",
            ),
            (
                "anthropic base url mismatch",
                {"--bedrock-base_url": "https://desired.example.invalid"},
                {"ANTHROPIC_BASE_URL": "https://different.example.invalid"},
                "Session environment conflict: ANTHROPIC_BASE_URL=",
            ),
            (
                "bedrock base url present when desired is empty",
                {},
                {"ANTHROPIC_BEDROCK_BASE_URL": "https://session.example.invalid"},
                "Session environment conflict: ANTHROPIC_BEDROCK_BASE_URL=",
            ),
            (
                "bedrock base url mismatch",
                {"--bedrock-base_url": "https://desired.example.invalid"},
                {"ANTHROPIC_BEDROCK_BASE_URL": "https://different.example.invalid"},
                "Session environment conflict: ANTHROPIC_BEDROCK_BASE_URL=",
            ),
        ]

        for label, optional_args, env_overrides, expected_error in cases:
            with self.subTest(label=label):
                args = self.default_args(root_user_folder)
                for key, value in optional_args.items():
                    args.extend([key, value])

                result = self.run_script(workspace, script_args=args, env_overrides=env_overrides)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected_error, result.stderr)

                settings_path, backup_path = self.settings_paths(workspace)
                self.assertFalse(settings_path.exists())
                self.assertFalse(backup_path.exists())

    def test_rejects_file_env_conflicts_before_writing(self) -> None:
        workspace = self.make_workspace()
        root_user_folder = workspace / "home"
        root_user_folder.mkdir(parents=True, exist_ok=True)

        cases = [
            (
                "anthropic aws flag",
                {"env": {"CLAUDE_CODE_USE_ANTHROPIC_AWS": "1"}},
                [],
                'Settings conflict: ',
                'env.CLAUDE_CODE_USE_ANTHROPIC_AWS="1"',
            ),
            (
                "foundry flag",
                {"env": {"CLAUDE_CODE_USE_FOUNDRY": "1"}},
                [],
                'Settings conflict: ',
                'env.CLAUDE_CODE_USE_FOUNDRY="1"',
            ),
            (
                "skip auth flag",
                {"env": {"CLAUDE_CODE_SKIP_BEDROCK_AUTH": "1"}},
                [],
                'Settings conflict: ',
                'env.CLAUDE_CODE_SKIP_BEDROCK_AUTH="1"',
            ),
            (
                "anthropic base url present when desired is empty",
                {"env": {"ANTHROPIC_BASE_URL": "https://settings.example.invalid"}},
                [],
                'Settings conflict: env.ANTHROPIC_BASE_URL=',
                "does not match the requested Amazon Bedrock base URL",
            ),
            (
                "anthropic base url mismatch",
                {"env": {"ANTHROPIC_BASE_URL": "https://settings.example.invalid"}},
                ["--bedrock-base_url", "https://desired.example.invalid"],
                'Settings conflict: env.ANTHROPIC_BASE_URL=',
                "does not match the requested Amazon Bedrock base URL",
            ),
            (
                "bedrock base url present when desired is empty",
                {"env": {"ANTHROPIC_BEDROCK_BASE_URL": "https://settings.example.invalid"}},
                [],
                'Settings conflict: env.ANTHROPIC_BEDROCK_BASE_URL=',
                "does not match the requested Amazon Bedrock base URL",
            ),
            (
                "bedrock base url mismatch",
                {"env": {"ANTHROPIC_BEDROCK_BASE_URL": "https://settings.example.invalid"}},
                ["--bedrock-base_url", "https://desired.example.invalid"],
                'Settings conflict: env.ANTHROPIC_BEDROCK_BASE_URL=',
                "does not match the requested Amazon Bedrock base URL",
            ),
        ]

        for label, original_settings, extra_args, expected_error, extra_message in cases:
            with self.subTest(label=label):
                workspace_case = self.make_workspace()
                settings_path = self.write_settings(workspace_case, original_settings)
                args = self.default_args(workspace_case / "home") + extra_args

                result = self.run_script(workspace_case, script_args=args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected_error, result.stderr)
                self.assertIn(extra_message, result.stderr)

                _, backup_path = self.settings_paths(workspace_case)
                self.assertFalse(backup_path.exists())
                self.assertEqual(self.read_json(settings_path), original_settings)

    def test_non_interactive_conflict_keeps_settings_and_writes_backup(self) -> None:
        workspace = self.make_workspace()
        original_settings = {
            "env": {
                "AWS_PROFILE": "old-profile",
            },
        }
        settings_path = self.write_settings(workspace, original_settings)

        result = self.run_script(workspace)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            "Changing an existing target value requires interactive confirmation, but no TTY is available.",
            result.stderr,
        )

        _, backup_path = self.settings_paths(workspace)
        self.assertTrue(backup_path.exists())
        self.assertEqual(self.read_json(backup_path), original_settings)
        self.assertEqual(self.read_json(settings_path), original_settings)

    def test_confirmation_prompt_shows_key_old_and_new_values(self) -> None:
        workspace = self.make_workspace()
        settings_path = self.write_settings(
            workspace,
            {
                "env": {
                    "AWS_PROFILE": "old-profile",
                },
            },
        )

        exit_code, output = self.run_script_in_tty(
            workspace,
            self.default_args(workspace / "home"),
            "n\n",
        )

        self.assertNotEqual(exit_code, 0)
        self.assertIn('The setting "env.AWS_PROFILE" already has a different value.', output)
        self.assertIn('Old: "old-profile"', output)
        self.assertIn(f'New: "{DEFAULT_PROFILE}"', output)
        self.assertIn(
            'User declined the requested change for "env.AWS_PROFILE". No updates were written.',
            output,
        )

        _, backup_path = self.settings_paths(workspace)
        self.assertTrue(backup_path.exists())
        self.assertEqual(self.read_json(backup_path), {"env": {"AWS_PROFILE": "old-profile"}})
        self.assertEqual(self.read_json(settings_path), {"env": {"AWS_PROFILE": "old-profile"}})

    def test_claude_validation_failure_is_reported(self) -> None:
        workspace = self.make_workspace(claude_mode="failure")

        result = self.run_script(workspace)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Claude Code failed", result.stdout)
        self.assertIn("simulated claude failure", result.stdout)


class TestOnboardBedrockBash(NativeOnboardingScriptTestMixin, unittest.TestCase):
    variant = BashVariant(
        name="bash",
        script_path=ONBOARDING_DIR / "onboard-bedrock-full.sh",
    )


class TestOnboardBedrockPowerShell(NativeOnboardingScriptTestMixin, unittest.TestCase):
    variant = PowerShellVariant(
        name="powershell",
        script_path=ONBOARDING_DIR / "onboard-bedrock-full.ps1",
    )


if __name__ == "__main__":
    unittest.main()
