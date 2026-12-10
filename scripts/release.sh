#!/usr/bin/env bash
set -euo pipefail
gh workflow run release.yml --repo kneoio/plastiq_cli --ref master
echo "Release started: https://github.com/kneoio/plastiq_cli/actions/workflows/release.yml"
