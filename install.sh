#!/usr/bin/env bash
set -euo pipefail
KIT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
exec "$KIT_DIR/bin/mihomokit" menu
