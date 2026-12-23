#!/bin/bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd -P)"

"${DIR}/unit_test.sh"
"${DIR}/integration_test.sh"
