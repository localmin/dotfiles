#!/usr/bin/env bash
# install.sh — coding-agent setup (information pipeline)
# Creates symlinks to activate CLAUDE.md, MCP configs, and Skills.

set -euo pipefail

AGENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── helpers ───────────────────────────────────────────────────────────────────

# Register an MCP server in the Claude Code CLI user scope (idempotent)
mcp_add() {
  local name="$1" cmd="$2"; shift 2
  claude mcp remove "$name" -s user 2>/dev/null || true
  claude mcp add -s user -- "$name" "$cmd" "$@"
  echo "  mcp    : $name → $cmd $*"
}

# Validate that SKILL.md has YAML frontmatter (name + description)
validate_skill() {
  local skill_md="$1"
  [[ -f "$skill_md" ]] || { echo "  ERROR  : $skill_md not found" >&2; return 1; }
  # Ensure line 1 begins with `---` and that name and description fields exist
  if ! head -n 1 "$skill_md" | grep -q '^---$'; then
    echo "  ERROR  : $skill_md missing YAML frontmatter (---)" >&2
    return 1
  fi
  if ! awk '/^---$/{c++; if(c==2) exit} c==1 && /^name:/{n=1} c==1 && /^description:/{d=1} END{exit !(n && d)}' "$skill_md"; then
    echo "  ERROR  : $skill_md frontmatter missing name or description" >&2
    return 1
  fi
}

link() {
  local src="$1" dst="$2"
  mkdir -p "$(dirname "$dst")"

  if [[ -e "$dst" && ! -L "$dst" ]]; then
    # Timestamped so repeated installs never clobber an earlier backup
    local bak="$dst.bak.$(date +%Y%m%d%H%M%S)"
    echo "  backup : $dst → $bak"
    mv "$dst" "$bak"
  fi

  if [[ -L "$dst" ]]; then
    if [[ "$(readlink "$dst")" == "$src" ]]; then
      echo "  skip   : $dst (already linked)"
      return
    fi
    echo "  relink : $dst"
    rm "$dst"
  fi

  ln -s "$src" "$dst"
  echo "  linked : $dst"
  echo "        -> $src"
}

# Link only when the file has content (do not link empty placeholders)
link_if_nonempty() {
  local src="$1" dst="$2"
  if [[ ! -s "$src" ]]; then
    echo "  skip   : $(basename "$src") (empty, not yet configured)"
    return
  fi
  link "$src" "$dst"
}

# ── main ──────────────────────────────────────────────────────────────────────

echo "=== coding-agents/install.sh ==="

# 1. Global CLAUDE.md (read by Claude Code, Antigravity CLI, Codex CLI)
link "$AGENT_DIR/CLAUDE.md" "$HOME/CLAUDE.md"

# 2. Claude Desktop app — merge MCP config with jq
# This is an "app-owned" file: the Claude Desktop app writes its own preferences etc. into it.
# Symlinking would let the app replace it with a real file / leak app state into the repo, so rather
# than symlinking, merge only the mcpServers we manage into the existing file (other keys kept, idempotent).
desktop_cfg="$HOME/Library/Application Support/Claude/claude_desktop_config.json"
mcp_fragment="$AGENT_DIR/claude/claude_desktop_mcp.json"
if command -v jq >/dev/null 2>&1; then
  mkdir -p "$(dirname "$desktop_cfg")"
  [[ -f "$desktop_cfg" ]] || echo '{}' > "$desktop_cfg"
  merged="$(mktemp)"
  if jq -s '.[0] * .[1]' "$desktop_cfg" "$mcp_fragment" > "$merged" 2>/dev/null; then
    if cmp -s "$merged" "$desktop_cfg"; then
      rm -f "$merged"; echo "  skip   : claude_desktop_config.json (mcpServers already current)"
    else
      cp "$desktop_cfg" "$desktop_cfg.bak.$(date +%Y%m%d%H%M%S)"
      mv "$merged" "$desktop_cfg"
      echo "  merged : claude_desktop_config.json (mcpServers) — previous file saved to .bak.<timestamp>"
    fi
  else
    rm -f "$merged"; echo "  warn   : claude_desktop_config.json merge failed (left unchanged)"
  fi
else
  echo "  warn   : jq not found; skipping Claude Desktop MCP merge"
fi

# 3. Antigravity CLI — context + MCP config (active once settings are written)
link_if_nonempty "$AGENT_DIR/antigravity/settings.json" "$HOME/.gemini/antigravity-cli/settings.json"

# 4. Codex CLI — fallback filenames + MCP config (active once settings are written)
link_if_nonempty "$AGENT_DIR/codex/config.toml" "$HOME/.codex/config.toml"

# 5. Skills → ~/.claude/skills/ + ~/.gemini/skills/ + ~/.codex/skills/ (auto-discovery across all CLIs)
# Fetch external vendored skills (coding-agents/vendor/manifest.tsv) at their pinned commit if missing
if [[ -x "$AGENT_DIR/vendor/fetch.sh" ]]; then
  "$AGENT_DIR/vendor/fetch.sh" --if-missing || echo "  warn   : vendor fetch failed; vendored skills skipped"
fi

# hunk ships its own agent skill inside the Homebrew keg. Point at the version-independent
# `opt` path so `brew upgrade hunk` keeps the link valid. The payload stays untracked
# (see skills/.gitignore) because Homebrew owns it; Brewfile is what reproduces it.
hunk_skill_src="$(brew --prefix 2>/dev/null)/opt/hunk/libexec/skills/hunk-review"
if [[ -d "$hunk_skill_src" ]]; then
  link "$hunk_skill_src" "$AGENT_DIR/skills/hunk-review"
else
  echo "  skip   : hunk-review (hunk not installed; run 'brew bundle --file=~/dotfiles/Brewfile')"
fi

mkdir -p "$HOME/.claude/skills" "$HOME/.gemini/skills" "$HOME/.codex/skills"
for skill_dir in "$AGENT_DIR/skills"/*/; do
  [[ -d "$skill_dir" ]] || continue
  skill_name="$(basename "$skill_dir")"
  validate_skill "$skill_dir/SKILL.md" || { echo "  abort  : $skill_name (frontmatter invalid)"; exit 1; }
  link "$skill_dir" "$HOME/.claude/skills/$skill_name"
  link "$skill_dir" "$HOME/.gemini/skills/$skill_name"
  link "$skill_dir" "$HOME/.codex/skills/$skill_name"
done

# 6. Claude Code CLI — do not register the Inkdrop MCP at any scope
# A registered server runs `op run` (a 1Password prompt) on every launch, and
# the prompt plus `npx` resolution overruns the 30s connect timeout anyway.
# Skills reach Inkdrop by piping JSON-RPC to the server's stdio on demand.
# Remove any existing user-scope registration (idempotent)
claude mcp remove inkdrop -s user 2>/dev/null || true

# 7. Language servers for enabled LSP plugins (typescript-lsp / pyright-lsp / ruby-lsp / clangd-lsp)
#    Plugins only enable Claude Code's built-in LSP; the server binaries are needed per machine.
# Idempotent: skip the network install when the binaries are already present.
# To upgrade, run the `npm install -g` / `gem install` lines manually.
if command -v typescript-language-server >/dev/null 2>&1 && command -v pyright >/dev/null 2>&1; then
  echo "  skip   : npm LSP servers (already installed)"
elif command -v npm >/dev/null 2>&1; then
  npm install -g typescript-language-server typescript pyright >/dev/null 2>&1 \
    && echo "  ok     : npm LSP servers (typescript-language-server, typescript, pyright)" \
    || echo "  warn   : npm LSP install failed"
else
  echo "  warn   : npm not found; skip typescript/pyright LSP servers"
fi
# ruby-lsp requires ruby >= 3.0 (macOS's bundled 2.6 cannot build prism)
if command -v ruby-lsp >/dev/null 2>&1; then
  echo "  skip   : ruby-lsp (already installed)"
elif command -v gem >/dev/null 2>&1 && ruby -e 'exit(RUBY_VERSION.to_f >= 3.0 ? 0 : 1)' 2>/dev/null; then
  gem install ruby-lsp >/dev/null 2>&1 && echo "  ok     : ruby-lsp gem" || echo "  warn   : ruby-lsp gem install failed"
else
  echo "  skip   : ruby-lsp (needs ruby >= 3.0; current $(ruby -v 2>/dev/null | awk '{print $2}'))"
fi
# clangd: bundled with Xcode CLT on macOS (/usr/bin/clangd); 'apt install clangd' on Linux
command -v clangd >/dev/null 2>&1 \
  && echo "  ok     : clangd present ($(command -v clangd))" \
  || echo "  warn   : clangd missing (mac: xcode-select --install / linux: apt install clangd)"

echo ""
echo "=== done ==="
