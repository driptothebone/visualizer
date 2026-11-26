#!/usr/bin/env bash
set -euo pipefail

swift run RegressionTests
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest scripts.tests.test_hermes_sqlite_reader scripts.tests.test_release_housekeeping scripts.tests.test_isolated_defaults -v
node --test Tests/BlobWorldWeb/*.test.js
scripts/test_blob_world_server.sh
