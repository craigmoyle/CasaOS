#!/bin/bash
# The upstream updater (IceWhaleTech/get) is disabled: it installs old upstream versions
# and would replace this fork's build. Update with the fork's script instead:
#   curl -fsSL https://raw.githubusercontent.com/craigmoyle/CasaOS/release/craig/update.sh | sudo bash
echo "CasaOS in-app update is disabled in this build." >&2
echo "To update, run: curl -fsSL https://raw.githubusercontent.com/craigmoyle/CasaOS/release/craig/update.sh | sudo bash" >&2
exit 1
