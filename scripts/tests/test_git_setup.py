"""Git identity routing and read-only signing diagnostics. No real account writes."""
import argparse
import contextlib
import copy
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS / "dutils"))
import git_setup as setup


class GitRoutingTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="dutils-git-test-")
        self.home = Path(self.temp.name).resolve()
        self.state = self.home / ".config/dotfiles/git"
        self.state.mkdir(parents=True)
        self.env = patch.dict(os.environ, {
            "HOME": str(self.home), "XDG_CONFIG_HOME": str(self.home / ".config"),
            "USERPROFILE": str(self.home),
            "GIT_CONFIG_GLOBAL": str(self.home / ".gitconfig"), "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_COUNT": "0",
        })
        self.env.start()
        for variable in ("GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL", "GIT_SSH_COMMAND"):
            os.environ.pop(variable, None)
        self.paths = patch.multiple(setup, HOME=self.home, STATE_DIR=self.state,
                                    GIT_INCLUDE=self.state / "config")
        self.paths.start()
        self.data = {"version": 1, "default": "work", "profiles": {
            "personal": {"name": "Test", "email": "personal@example.test", "sign": True,
                         "key": "~/.ssh/personal", "dirs": ["~/dotfiles/", "~/personal/"],
                         "orgs": ["personal-owner"], "aliases": ["github-personal"],
                         "match_remotes": False, "github_user": "personal-owner"},
            "work": {"name": "Test", "email": "work@example.test", "sign": True,
                     "key": "~/.ssh/work", "dirs": ["~/ws/"], "aliases": ["github-work"],
                     "github_user": "person_work"},
        }}
        (self.home / ".ssh").mkdir()
        for key in ("personal", "work"):
            (self.home / f".ssh/{key}.pub").write_text("ssh-ed25519 dGVzdA== test-key\n")
        self.write_config()

    def tearDown(self):
        self.paths.stop()
        self.env.stop()
        self.temp.cleanup()

    def write_config(self):
        for path, text in setup.render_git(self.data).items():
            path.write_text(text)
        (self.home / ".gitconfig").write_text(f'[include]\n\tpath = {self.state / "config"}\n')

    def git(self, repo, *args):
        return subprocess.run(["git", "-C", str(repo), *args], capture_output=True,
                              text=True, check=True).stdout.strip()

    def repo(self, relative, remote="git@github.com:personal-owner/project.git"):
        repo = self.home / relative
        repo.mkdir(parents=True)
        self.git(repo, "init", "-q")
        self.git(repo, "remote", "add", "origin", remote)
        return repo

    def test_work_is_default_including_personal_remotes_outside_folders(self):
        for relative, remote in (
            ("Downloads/project", "git@github.com:personal-owner/project.git"),
            ("ws/project", "https://github.com/personal-owner/project.git"),
            ("other/project", "git@github-personal:personal-owner/project.git"),
            ("personalized/project", "git@github.com:personal-owner/project.git"),
        ):
            with self.subTest(relative=relative):
                repo = self.repo(relative, remote)
                self.assertEqual(self.git(repo, "config", "user.email"), "work@example.test")
                self.assertIn("~/.ssh/work", self.git(repo, "config", "core.sshCommand"))
                self.assertIn("IdentityAgent=none", self.git(repo, "config", "core.sshCommand"))
                self.assertEqual(setup.identity_issues(self.data, repo), [])

    def test_personal_folders_override_remote_rules(self):
        for relative in ("dotfiles", "personal/project", "personal/nested/project"):
            with self.subTest(relative=relative):
                repo = self.repo(relative, "git@github-work:company/project.git")
                self.assertEqual(self.git(repo, "config", "user.email"), "personal@example.test")
                self.assertIn("~/.ssh/personal", self.git(repo, "config", "core.sshCommand"))
                self.assertIn("IdentityAgent=none", self.git(repo, "config", "core.sshCommand"))
                self.assertEqual(setup.identity_issues(self.data, repo), [])

    def test_no_personal_remote_selection_or_owner_url_rewrite(self):
        text = setup.render_git(self.data)[setup.GIT_INCLUDE]
        self.assertNotIn("hasconfig:remote.*.url:git@github-personal", text)
        self.assertNotIn('url "git@github-personal:', text)

    def test_https_github_remotes_use_profile_selected_ssh_transport(self):
        for folder, expected in (("personal/project", "personal@example.test"),
                                 ("elsewhere/project", "work@example.test")):
            with self.subTest(folder=folder):
                repo = self.repo(folder, "https://github.com/personal-owner/project.git")
                self.assertEqual(self.git(repo, "remote", "get-url", "origin"),
                                 "git@github.com:personal-owner/project.git")
                self.assertEqual(self.git(repo, "config", "user.email"), expected)

    def test_old_profiles_keep_existing_remote_matching(self):
        data = copy.deepcopy(self.data)
        del data["profiles"]["personal"]["match_remotes"]
        text = setup.render_git(data)[setup.GIT_INCLUDE]
        self.assertIn("hasconfig:remote.*.url:git@github-personal", text)
        self.assertIn('url "git@github-personal:', text)

    def test_local_email_override_is_reported_with_origin(self):
        repo = self.repo("personal/project")
        self.git(repo, "config", "--local", "user.email", "work@example.test")
        issues = setup.identity_issues(self.data, repo)
        self.assertEqual(len(issues), 1)
        self.assertIn("Email override", issues[0])
        self.assertIn(".git/config", issues[0])

    def test_status_warns_about_local_override(self):
        repo = self.repo("personal/project")
        self.git(repo, "config", "--local", "user.email", "work@example.test")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            setup.status(self.data, repo)
        self.assertIn("Email override", out.getvalue())
        self.assertIn("folder-only", out.getvalue())

    def test_signing_overrides_are_reported(self):
        repo = self.repo("personal/project")
        for key, value in (("user.signingkey", "~/.ssh/wrong.pub"),
                           ("gpg.format", "openpgp"), ("commit.gpgsign", "false")):
            self.git(repo, "config", "--local", key, value)
        self.assertEqual(len(setup.identity_issues(self.data, repo)), 3)

    def test_environment_email_override_is_reported(self):
        repo = self.repo("personal/project")
        with patch.dict(os.environ, {"GIT_AUTHOR_EMAIL": "wrong@example.test"}):
            issues = setup.identity_issues(self.data, repo)
        self.assertTrue(any("GIT_AUTHOR_EMAIL" in issue for issue in issues))

    def test_ssh_transport_override_is_reported(self):
        repo = self.repo("personal/project")
        self.git(repo, "config", "--local", "core.sshCommand", "ssh -i wrong-key")
        self.assertIn("SSH transport override", setup.identity_issues(self.data, repo)[0])

    def test_ssh_environment_override_is_reported(self):
        repo = self.repo("personal/project")
        with patch.dict(os.environ, {"GIT_SSH_COMMAND": "ssh -i wrong-key"}):
            self.assertIn("GIT_SSH_COMMAND", setup.identity_issues(self.data, repo)[0])

    def test_missing_local_public_key_is_reported(self):
        repo = self.repo("personal/project")
        (self.home / ".ssh/personal.pub").unlink()
        self.assertIn("public signing key is missing", setup.identity_issues(self.data, repo)[0])

    def test_worktrees_follow_owning_git_directory(self):
        repo = self.repo("personal/project")
        self.git(repo, "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "seed")
        tree = self.home / "personal/project-review"
        self.git(repo, "worktree", "add", "-qb", "review", str(tree))
        self.assertEqual(self.git(tree, "config", "user.email"), "personal@example.test")
        self.assertEqual(setup.identity_issues(self.data, tree), [])

    def test_doctor_is_read_only_and_nonzero_on_conflict(self):
        repo = self.repo("personal/project")
        self.git(repo, "config", "--local", "user.email", "work@example.test")
        before = (repo / ".git/config").read_bytes()
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(setup.doctor(self.data, repo), 1)
        self.assertEqual((repo / ".git/config").read_bytes(), before)

    def test_new_personal_profile_defaults_to_folder_only(self):
        data = {"profiles": {}}
        args = argparse.Namespace(name="Test", email="personal@example.test", key="~/.ssh/test", sign=True)
        with patch.object(setup, "show_public_key"), contextlib.redirect_stdout(io.StringIO()):
            setup.edit_profile(data, "personal", args, yes=True)
        self.assertFalse(data["profiles"]["personal"]["match_remotes"])
        self.assertEqual(data["profiles"]["personal"]["dirs"], ["~/dotfiles/", "~/personal/"])


class GitHubSigningTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="dutils-key-test-")
        self.key = Path(self.temp.name) / "key"
        self.pub = self.key.with_suffix(".pub")
        self.pub.write_text("ssh-ed25519 dGVzdA== local-comment\n")
        self.profile = {"key": str(self.key), "sign": True, "github_user": "person_work"}

    def tearDown(self):
        self.temp.cleanup()

    def check(self, keys, returncode=0):
        result = subprocess.CompletedProcess([], returncode, json.dumps(keys), "API unavailable" if returncode else "")
        with patch.object(setup.shutil, "which", return_value="/bin/gh"), \
             patch.object(setup.subprocess, "run", return_value=result) as run, \
             contextlib.redirect_stdout(io.StringIO()):
            issues = setup.github_signing_issues("work", self.profile)
        return issues, run

    def test_registered_key_ignores_public_key_comment(self):
        issues, run = self.check([{"key": "ssh-ed25519 dGVzdA== github-comment"}])
        self.assertEqual(issues, [])
        self.assertEqual(run.call_args.args[0], ["gh", "api", "--hostname", "github.com", "users/person_work/ssh_signing_keys"])

    def test_authentication_only_is_not_treated_as_signing(self):
        issues, _ = self.check([])
        self.assertIn("NOT registered as a Signing key on person_work", issues[0])

    def test_api_failure_is_not_reported_as_missing_key(self):
        issues, _ = self.check([], returncode=1)
        self.assertIn("could not check", issues[0])
        self.assertNotIn("NOT registered", issues[0])

    def test_no_implicit_current_account(self):
        self.profile.pop("github_user")
        with patch.object(setup.subprocess, "run") as run:
            issues = setup.github_signing_issues("personal", self.profile)
        run.assert_not_called()
        self.assertIn("--github-user", issues[0])

    def test_login_cannot_inject_an_api_path(self):
        self.profile["github_user"] = "someone/other"
        with patch.object(setup.subprocess, "run") as run:
            self.assertTrue(setup.github_signing_issues("personal", self.profile))
        run.assert_not_called()

    def test_malformed_api_response_is_reported(self):
        issues, _ = self.check({"message": "unexpected"})
        self.assertIn("could not be checked", issues[0])


class InitTests(unittest.TestCase):
    def test_existing_profiles_also_run_doctor(self):
        spec = importlib.util.spec_from_file_location("dutils_init", SCRIPTS / "dutils/init.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with patch.object(module, "GIT_PROFILES") as profiles, \
             patch.object(module, "_sibling") as sibling, contextlib.redirect_stdout(io.StringIO()):
            profiles.exists.return_value = True
            module.step_identity(yes=True)
        self.assertEqual([call.args for call in sibling.call_args_list],
                         [("git_setup.py", "status"), ("git_setup.py", "doctor")])


if __name__ == "__main__":
    unittest.main()
