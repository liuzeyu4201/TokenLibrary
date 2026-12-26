#!/usr/bin/env python3
"""Exercise the private journal and ordinary sync against an owned empty PG17."""
import argparse
import os
import subprocess
import tempfile

from synthetic_service import REPO, SyntheticService


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--all-core", action="store_true", help="include the full Swift Core suite and its isolated Keychain tests")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="tl-people-") as directory:
        service = SyntheticService(directory)
        # Use the same module and build caches as the project's Go tests.
        for key in ("GOCACHE", "GOMODCACHE"):
            service.env.pop(key, None)
            if key in os.environ:
                service.env[key] = os.environ[key]
        try:
            service.start()
            env = dict(os.environ, TEST_TOKENLIBRARY_URL=service.url,
                       TEST_TOKENLIBRARY_USER="e2e", TEST_TOKENLIBRARY_PASSWORD="e2e-password")
            command = ["swift", "test", "--disable-automatic-resolution"]
            if args.all_core:
                env["TEST_TOKENLIBRARY_KEYCHAIN"] = "1"
            else:
                command.extend(["--filter", "FullSyncEndToEndTests|NotebookPeopleTests"])
            subprocess.run(command, cwd=REPO / "clients/LibraryCore", env=env, check=True)
        finally:
            service.close()


if __name__ == "__main__":
    main()
