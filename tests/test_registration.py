# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Bourne Intelligence Group LLC
"""Exercise registration locally without GitHub, root, or systemd."""

import hashlib
import os
from pathlib import Path
import pty
import select
import subprocess
import tarfile
import tempfile
import time
import unittest

SOURCE = Path(__file__).resolve().parents[1] / "scripts" / "register-workers.sh"
TOKEN = b"synthetic-registration-fixture"
OPTIONS = [
    "--url", "https://github.com/example-owner/example-repo",
    "--name-prefix", "audit-fixture", "--confirm-private-target",
]

COMMAND = r"""#!/bin/bash
set -euo pipefail
command="${0##*/}"
printf '%s %s\n' "$command" "$*" >>"$FIXTURE/calls"
case "$command" in
  flock) test ! -f "$FIXTURE/lock-busy" ;;
  id) echo 1000 ;;
  curl)
    target="${@: -1}"
    # Emulate a root-private staging directory the unprivileged tar cannot traverse.
    [[ -d "${target%/*}" ]]
    printf '%s\n' "${target%/*}" >"$FIXTURE/staging"
    cp "$FIXTURE/latest.tar.gz" "$target"
    ;;
  install) mkdir -m 700 "${@: -1}" ;;
  runuser)
    [[ "$1" == -u && "$2" == runner && "$3" == -- ]] || exit 1
    shift 3
    [[ -z "${ACTIONS_RUNNER_INPUT_TOKEN:-}" ]] || exit 1
    if [[ "$1" == tar ]]; then [[ "$2" == -xzf && "$3" == - ]] || exit 1; fi
    exec "$@"
    ;;
  systemctl)
    service="${@: -1}"
    case "$1" in
      is-active) test -f "$FIXTURE/active-$service" ;;
      is-enabled) test -f "$FIXTURE/enabled-$service" ;;
      enable)
        [[ ! -f "$FIXTURE/fail-$service" ]] || exit 1
        touch "$FIXTURE/active-$service" "$FIXTURE/enabled-$service"
        ;;
      *) exit 1 ;;
    esac
    ;;
  *) exit 1 ;;
esac
"""

CONFIG = r"""#!/bin/bash
set -euo pipefail
[[ "$ACTIONS_RUNNER_INPUT_TOKEN" == synthetic-registration-fixture ]] || exit 1
[[ "$*" != *synthetic-registration-fixture* && "$*" != *--token* ]] || exit 1
fixture=../..
printf 'config %s\n' "$*" >>"$fixture/calls"
group=Default
while (( $# )); do
  case "$1" in
    --unattended|--replace) shift ;;
    --url) url="$2"; shift 2 ;;
    --name) name="$2"; shift 2 ;;
    --runnergroup) group="$2"; shift 2 ;;
    --labels|--work) shift 2 ;;
    *) exit 1 ;;
  esac
done
printf 'fixture auth\n' >.credentials
if [[ -f "$fixture/fail-$name" ]]; then exit 1; fi
printf 'fixture key\n' >.credentials_rsaparams
printf '\xef\xbb\xbf{"gitHubUrl":"%s","agentName":"%s","poolName":"%s"}\n' "$url" "$name" "$group" >.runner
"""


class RegistrationTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / "opt").mkdir()
        commands = self.root / "commands"
        commands.mkdir()
        for name in ("flock", "id", "curl", "install", "runuser", "systemctl"):
            command = commands / name
            command.write_text(COMMAND)
            command.chmod(0o700)
        self.env = {
            "PATH": f"{commands}:{os.environ['PATH']}",
            "FIXTURE": str(self.root),
            "TMPDIR": str(self.root),
        }
        (self.root / "boot-id").write_text("boot-current\n")
        self.marker = self.root / "provisioned"
        self.marker.write_text("BOOT_ID=boot-current\nRUNNER_WORKERS=2\n")
        (self.root / "service").touch()

        bundle = self.root / "bundle"
        bundle.mkdir()
        (bundle / "config.sh").write_text(CONFIG)
        (bundle / "bin").mkdir()
        (bundle / "bin/runsvc.sh").write_text("#!/bin/bash\nexit 0\n")
        (bundle / "config.sh").chmod(0o700)
        (bundle / "bin/runsvc.sh").chmod(0o644)
        self.archive = self.root / "latest.tar.gz"
        with tarfile.open(self.archive, "w:gz") as archive:
            for file in bundle.iterdir():
                archive.add(file, arcname=file.name)
        self.digest = hashlib.sha256(self.archive.read_bytes()).hexdigest()

        # Substitute only the root check and platform paths in a scratch copy.
        # All privileged or network commands resolve to the fixtures above.
        source = SOURCE.read_text()
        for original, substitute in {
            "(( EUID == 0 ))": "true",
            "/var/lib/gha-runner-provisioned": str(self.marker),
            "/proc/sys/kernel/random/boot_id": str(self.root / "boot-id"),
            "/run/lock/gha-runner-provision.lock": str(self.root / "lock"),
            "RUNNER_ROOT=/opt": f"RUNNER_ROOT={self.root / 'opt'}",
            "/etc/systemd/system/gha-runner@.service": str(self.root / "service"),
        }.items():
            self.assertEqual(source.count(original), 1)
            source = source.replace(original, substitute)
        self.script = self.root / SOURCE.name
        self.script.write_text(source)

    def register(self, *extra, options=OPTIONS, digest=None, tracing=False):
        argv = [
            "bash", *(["-x"] if tracing else []), str(self.script), *options,
            "--runner-version", "1.2.3", "--runner-sha256", digest or self.digest, *extra,
        ]
        master, slave = pty.openpty()
        try:
            with subprocess.Popen(
                argv, env=self.env, stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            ) as process:
                os.close(slave)
                slave = None
                output = bytearray()
                deadline = time.monotonic() + 10
                sent = False
                while True:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not select.select([process.stdout], [], [], remaining)[0]:
                        process.kill()
                        self.fail(f"Registration fixture timed out: {output!r}")
                    chunk = os.read(process.stdout.fileno(), 4096)
                    if not chunk:
                        break
                    output.extend(chunk)
                    if not sent and b"Paste the short-lived registration token:" in output:
                        os.write(master, TOKEN + b"\n")
                        sent = True
                self.assertNotIn(TOKEN, output)
                return process.wait(), output.decode()
        finally:
            os.close(master)
            if slave is not None:
                os.close(slave)

    def calls(self):
        path = self.root / "calls"
        return path.read_text() if path.exists() else ""

    def test_private_archive_streams_to_unprivileged_tar_and_retry_reuses_configuration(self):
        # The old cross-user invocation gives tar a filename in private staging.
        private = self.root / "private"
        private.mkdir(mode=0o700)
        hidden_archive = private / "runner.tar.gz"
        hidden_archive.write_bytes(self.archive.read_bytes())
        old_tar = subprocess.run(
            ["runuser", "-u", "runner", "--", "tar", "-xzf", str(hidden_archive),
             "-C", str(self.root / "opt")],
            env=self.env, capture_output=True,
        )
        self.assertNotEqual(old_tar.returncode, 0)

        status, output = self.register("--worker", "1", tracing=True)
        self.assertEqual(status, 0, output)
        self.assertIn("runuser -u runner -- tar -xzf -", self.calls())
        self.assertNotIn(TOKEN.decode(), self.calls())
        self.assertFalse(Path((self.root / "staging").read_text().strip()).exists())
        self.assertTrue((self.root / "active-gha-runner@1").exists())
        self.assertTrue(os.access(self.root / "opt/actions-runner-1/runsvc.sh", os.X_OK))

        status, output = self.register("--worker", "1")
        self.assertEqual(status, 0, output)
        self.assertIn("Reusing matching local registration", output)
        self.assertEqual(self.calls().count("curl "), 1)
        self.assertEqual(self.calls().count("config --unattended"), 1)
        self.assertNotIn("--replace", self.calls())
        self.assertNotIn("systemctl stop", self.calls())

    def test_failed_registration_keeps_partial_state_and_requires_explicit_recovery(self):
        (self.root / "fail-audit-fixture-worker-2").touch()
        status, output = self.register()
        self.assertNotEqual(status, 0)
        self.assertIn("Registration failed for slot 2", output)
        self.assertTrue((self.root / "opt/actions-runner-1/.runner").exists())
        self.assertFalse((self.root / "active-gha-runner@1").exists())

        status, output = self.register()
        self.assertNotEqual(status, 0)
        self.assertIn("Slot 2 has existing or incomplete state", output)
        self.assertEqual(self.calls().count("curl "), 1)
        self.assertEqual(self.calls().count("config --unattended"), 2)
        self.assertNotIn("systemctl stop", self.calls())

    def test_verified_configuration_can_retry_failed_service_start_without_new_token(self):
        failure = self.root / "fail-gha-runner@1"
        failure.touch()
        status, output = self.register("--worker", "1")
        self.assertNotEqual(status, 0)
        self.assertIn("Could not start slot 1", output)
        failure.unlink()
        status, output = self.register("--worker", "1")
        self.assertEqual(status, 0, output)
        self.assertTrue((self.root / "active-gha-runner@1").exists())
        self.assertTrue(os.access(self.root / "opt/actions-runner-1/runsvc.sh", os.X_OK))
        self.assertEqual(self.calls().count("curl "), 1)

    def test_replace_requires_an_explicit_clean_worker_slot(self):
        status, output = self.register("--replace")
        self.assertNotEqual(status, 0)
        self.assertIn("--replace requires --worker N", output)
        status, output = self.register("--replace", "--worker", "1")
        self.assertEqual(status, 0, output)
        self.assertIn("--work _work --replace", self.calls())
        status, output = self.register("--replace", "--worker", "1")
        self.assertNotEqual(status, 0)
        self.assertIn("must be cleaned up before --replace", output)
        self.assertEqual(self.calls().count("curl "), 1)

    def test_checksum_mismatch_does_not_extract_or_configure(self):
        status, output = self.register(digest="0" * 64)
        self.assertNotEqual(status, 0)
        self.assertIn("checksum verification failed", output)
        self.assertNotIn("runuser ", self.calls())
        self.assertEqual(list((self.root / "opt").iterdir()), [])

    def test_stale_marker_does_not_download(self):
        self.marker.write_text("BOOT_ID=boot-previous\nRUNNER_WORKERS=2\n")
        status, output = self.register()
        self.assertNotEqual(status, 0)
        self.assertIn("not completed on this boot", output)
        self.assertNotIn("curl ", self.calls())

    def test_enterprise_cannot_be_treated_as_a_repository(self):
        options = OPTIONS.copy()
        options[1] = "https://github.com/Enterprises/example-enterprise"
        status, output = self.register(options=options)
        self.assertNotEqual(status, 0)
        self.assertIn("Enterprise-level registration is outside this reference", output)
        self.assertNotIn("curl ", self.calls())

    def test_organization_requires_group_and_rejects_changes_to_existing_target(self):
        options = OPTIONS.copy()
        options[1] = "https://github.com/example-owner"
        status, output = self.register("--worker", "1", options=options)
        self.assertNotEqual(status, 0)
        self.assertIn("requires an explicit --runner-group", output)
        self.assertNotIn("curl ", self.calls())

        status, output = self.register("--worker", "1", "--runner-group", "Trusted", options=options)
        self.assertEqual(status, 0, output)
        self.assertIn("--runnergroup Trusted", self.calls())
        status, output = self.register("--worker", "1", "--runner-group", "Different", options=options)
        self.assertNotEqual(status, 0)
        self.assertIn("Slot 1 has existing or incomplete state", output)
        self.assertEqual(self.calls().count("curl "), 1)


if __name__ == "__main__":
    unittest.main()
