# Copyright 2026 Bourne Intelligence Group LLC
# SPDX-License-Identifier: Apache-2.0

"""Run startup against private fixture paths with package and service stubs."""

import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import unittest

STARTUP = Path(__file__).resolve().parents[1] / "startup.sh"
BOOT = "91556eb6-da53-4ea9-8909-66a5acb9f184"

STUB = r"""#!/bin/bash
set -eu
case "${0##*/}" in
  apt-get) exit "${FAIL_APT:-0}" ;;
  systemctl)
    if [[ "$*" == *google-cloud-ops-agent* && "${FAIL_OPS:-0}" != 0 ]]; then
      exit 1
    fi
    ;;
  dpkg-query) exit 1 ;;
  install)
    args=()
    while (($#)); do
      case "$1" in
        -o|-g) shift 2 ;;
        *) args+=("$1"); shift ;;
      esac
    done
    exec /usr/bin/install "${args[@]}"
    ;;
  dpkg)
    [[ "${1:-}" == --print-architecture ]] && printf 'amd64\n'
    ;;
  curl)
    if [[ "$*" == *packages.cloud.google.com* && "${FAIL_OPS:-0}" != 0 ]]; then
      exit 1
    fi
    while (($#)); do
      if [[ "$1" == --output || "$1" == -o ]]; then
        printf 'fixture download\n' >"$2"
        exit 0
      fi
      shift
    done
    ;;
  gpg)
    if [[ "$*" == *--show-keys* ]]; then
      printf 'pub:::::::::\nfpr:::::::::35BAA0B33E9EB396F59CA838C0BA5CE6DC6315A3:\n'
    else
      while (($#)); do
        if [[ "$1" == --output || "$1" == -o ]]; then
          printf 'fixture keyring\n' >"$2"
          exit 0
        fi
        shift
      done
    fi
    ;;
  sha256sum) exit "${FAIL_DIGEST:-0}" ;;
  tar)
    # Model the files that verified archives would contribute to staging.
    while (($#)); do
      if [[ "$1" == -C ]]; then
        directory="$2"
        mkdir -p "$directory"/{go/bin,bin,uv-x86_64-unknown-linux-gnu}
        for tool in go/bin/go go/bin/gofmt bin/node bin/npm bin/npx uv-x86_64-unknown-linux-gnu/uv uv-x86_64-unknown-linux-gnu/uvx; do
          printf '#!/bin/bash\nexit 0\n' >"$directory/$tool"
          chmod +x "$directory/$tool"
        done
        exit 0
      fi
      shift
    done
    ;;
  flock|id|usermod|useradd|logger|sudo|sleep) ;;
  *) exit 97 ;;
esac
exit 0
"""


class StartupTest(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.tools = self.root / "fixture-bin"
        self.tools.mkdir()
        for name in ("awk", "cat", "chmod", "cmp", "date", "ln",
                     "mkdir", "mktemp", "mv", "rm"):
            executable = shutil.which(name)
            self.assertIsNotNone(executable, name)
            (self.tools / name).symlink_to(executable)
        for name in ("apt-get", "curl", "dpkg", "dpkg-query", "flock", "gpg", "id",
                     "install", "logger", "sha256sum", "sleep", "sudo", "systemctl",
                     "tar", "useradd", "usermod"):
            self.write(f"fixture-bin/{name}", STUB, executable=True)
        for directory in ("etc/systemd/system", "opt", "run/lock", "tmp",
                          "usr/local/bin", "var/lib"):
            (self.root / directory).mkdir(parents=True, exist_ok=True)
        self.write("proc/sys/kernel/random/boot_id", f"{BOOT}\n")

    def write(self, name, content, executable=False):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        if executable:
            path.chmod(0o755)
        return path

    def startup(self, **options):
        # Ubuntu commands have only fixture tools on PATH. All writable
        # absolute paths in the script are mapped to the temporary tree.
        source = STARTUP.read_text().replace("${runner_workers}", "2")
        source = source.replace("${go_private_module_prefix}", "github.com/example-org").replace("$${", "${")
        source = re.sub(r"(?<![\w/:])/(etc|home|opt|proc|run|tmp|usr|var)/",
                        lambda match: str(self.root) + match.group(0), source)
        source = source.replace("\ncd /\n", f'\ncd "{self.root}"\n')
        script = self.write("startup-rendered.sh", source)
        return subprocess.run(
            ["/bin/bash", str(script)],
            env={"PATH": str(self.tools), "TMPDIR": str(self.root / "tmp"),
                 **options},
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=10,
            umask=0o077,
        )

    @property
    def marker(self):
        return self.root / "var/lib/gha-runner-provisioned"

    def test_failed_repeat_clears_previous_readiness(self):
        self.write("var/lib/gha-runner-provisioned", "PROVISIONED_AT=old\nRUNNER_WORKERS=2\n")
        result = self.startup(FAIL_APT="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(self.marker.exists())

    def test_bootstrap_does_not_rewrite_registered_worker_environment(self):
        environment = self.write("opt/actions-runner-1/.env", "GOPRIVATE=github.com/configured/*\n")
        result = self.startup()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(environment.read_text(), "GOPRIVATE=github.com/configured/*\n")
        self.assertFalse((self.root / "opt/actions-runner-2").exists())
        self.assertIn(f"BOOT_ID={BOOT}\n", self.marker.read_text())
        self.assertIn("RUNNER_WORKERS=2\n", self.marker.read_text())
        toolchains = self.root / "usr/local/lib/gha-toolchains"
        self.assertEqual([stat.S_IMODE(p.stat().st_mode) for p in toolchains.iterdir()],
                         [0o755, 0o755, 0o755])
        unit = (self.root / "etc/systemd/system/gha-runner@.service").read_text()
        self.assertIn("ExecStart=", unit)
        self.assertIn("/actions-runner-%i/runsvc.sh\n", unit)
        self.assertIn("UMask=0022\n", unit)
        second = self.startup()
        self.assertEqual(second.returncode, 0, second.stdout)
        self.assertEqual(environment.read_text(), "GOPRIVATE=github.com/configured/*\n")

    def test_failed_core_does_not_create_readiness(self):
        result = self.startup(FAIL_APT="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(self.marker.exists())

    def test_optional_ops_failure_preserves_current_core_readiness(self):
        result = self.startup(FAIL_OPS="1")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("WARNING", result.stdout)
        self.assertIn(f"BOOT_ID={BOOT}\n", self.marker.read_text())

    def test_bad_archive_digest_does_not_create_readiness(self):
        result = self.startup(FAIL_DIGEST="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(self.marker.exists())
        installs = self.root / "usr/local/lib/gha-toolchains"
        self.assertEqual(list(installs.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
