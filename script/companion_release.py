#!/usr/bin/env python3
"""Select the source and build identity for a standalone TestFlight upload."""

import os
import re

from beta_release import (
    beta_version,
    find_release,
    git,
    github,
    metadata,
    reserved_beta_version,
    verify_asset,
    verify_tag,
)


def prepare():
    head = git("rev-parse", "HEAD")
    requested = os.environ.get("REQUESTED_SOURCE_SHA", "")
    sha = requested or head
    if requested:
        if os.environ["GITHUB_EVENT_NAME"] != "workflow_dispatch" or not re.fullmatch(r"[0-9a-f]{40}", sha):
            raise RuntimeError("Companion resubmission requires a manual dispatch with a full commit SHA")
        git("merge-base", "--is-ancestor", sha, head)
    elif github("git/ref/heads/main")["object"]["sha"] != sha:
        github("actions/workflows/companion.yml/dispatches", {"ref": "main"})
        print("A newer main commit supersedes this TestFlight source. Queued a build from main.")
        return
    if not github(f"commits/{sha}")["commit"]["verification"]["verified"]:
        raise RuntimeError("Companion source must have a verified signature")

    if requested:
        version = reserved_beta_version(sha)
        if version is None:
            raise RuntimeError("Companion resubmission requires a published beta release")
        tag = f"v{version}-beta"
        release = find_release(tag)
        if release is None or release["draft"]:
            raise RuntimeError("Companion resubmission requires a published beta release")
        verify_tag(tag, sha, required=True)
        original = metadata(release, sha, version, tag)
        verify_asset(release, f"myterm-{version}-aarch64.dmg", original["sha256"])
    else:
        version = beta_version(sha)

    # The shared uploader used whole numbers up to 9999. Use the two remaining
    # CFBundleVersion components to keep this workflow's build IDs above that range.
    run = int(os.environ["GITHUB_RUN_NUMBER"])
    if not 0 < run < 10000:
        raise RuntimeError("Companion build sequence requires a new versioning range")
    build_number = f"9999.{run // 100}.{run % 100}"
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        output.write(f"sha={sha}\nversion={version}\nbuild_number={build_number}\n")


if __name__ == "__main__":
    prepare()
