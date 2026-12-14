#!/bin/bash
# Connects Codex and Claude Code to a running Mac Assistant, so they can hand it tasks over MCP (no GUI).
# Undo with:  claude mcp remove mac-assistant --scope user ; codex mcp remove mac-assistant
set -euo pipefail

LINK="$HOME/Library/Application Support/MacAssistant/bin/assistant-mcp"
HELPER="$HOME/.local/bin/macassistant-mcp"
HERE="$(cd "$(dirname "$0")/.." && pwd)"

[ -e "$LINK" ] || { echo "Open Mac Assistant once first, so it can publish its tool server."; exit 1; }
mkdir -p "$HOME/.local/bin"
ln -sf "$LINK" "$HELPER"

if command -v claude >/dev/null; then
  claude mcp remove mac-assistant --scope user >/dev/null 2>&1 || true
  claude mcp add --scope user mac-assistant -- "$HELPER" --bridge
  mkdir -p "$HOME/.claude/skills/mac-assistant"
  cp "$HERE/integrations/mac-assistant/SKILL.md" "$HOME/.claude/skills/mac-assistant/SKILL.md"
fi
if command -v codex >/dev/null; then
  codex mcp remove mac-assistant >/dev/null 2>&1 || true
  codex mcp add mac-assistant -- "$HELPER" --bridge
  mkdir -p "$HOME/.codex/skills/mac-assistant"
  cp "$HERE/integrations/mac-assistant/SKILL.md" "$HOME/.codex/skills/mac-assistant/SKILL.md"
fi
echo "Connected."
