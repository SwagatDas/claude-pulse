#!/bin/bash
# Helper script to launch the app and optionally set up login item
APP_PATH="$HOME/ClaudeUsageBar/ClaudeUsageBar.app"

# Kill any existing instance
pkill -x ClaudeUsageBar 2>/dev/null

# Launch
open "$APP_PATH"
