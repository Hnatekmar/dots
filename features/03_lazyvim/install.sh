#!/bin/bash
set -euo pipefail

source "$(dirname "$0")/../utils.sh"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Delegate to the features lazyvim depends on (00_go first: lazygit and gopls are
# built with go, so --only 03_lazyvim must still work standalone)
for dep in 00_go 00_neovim 02_ripgrep 02_fd 03_lazygit; do
    echo "==> Ensuring dependency: $dep"
    bash "$SCRIPT_DIR/../$dep/install.sh"
done

# Install gopls for Go LSP (pinned for reproducible installs). The compiled
# binary (~40 MB, a minute of Go build on a fresh env) is state-cached.
GOPSL_VERSION=0.23.0
GOPSL_STATE_KEY="go-bin-gopls-${GOPSL_VERSION}"
state_cache_restore "$GOPSL_STATE_KEY" go/bin >/dev/null 2>&1 || true
if ! command -v gopls &>/dev/null; then
    echo "==> Installing gopls..."
    go install "golang.org/x/tools/gopls@v${GOPSL_VERSION}"
    state_cache_save "$GOPSL_STATE_KEY" go/bin
fi

# Initialize lazyvim submodule
LAZYVIM_DIR="$SCRIPT_DIR/lazyvim"

if [ ! -d "$LAZYVIM_DIR" ] || ! find "$LAZYVIM_DIR" -mindepth 1 -maxdepth 1 ! -name '.git' -print -quit | grep -q .; then
    echo "==> Initializing lazyvim submodule..."
    DOTS_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

    if (cd "$DOTS_ROOT" && git submodule update --init --recursive 2>/dev/null); then
        :
    else
        echo "==> git submodule update failed, cloning directly..."
        SUBMODULE_URL=$(git config -f "$DOTS_ROOT/.gitmodules" submodule.features/03_lazyvim/lazyvim.url)
        if [ -n "$SUBMODULE_URL" ]; then
            rm -rf "$LAZYVIM_DIR"
            git clone --depth 1 "$SUBMODULE_URL" "$LAZYVIM_DIR"
        else
            echo "ERROR: could not determine lazyvim submodule URL from .gitmodules" >&2
            exit 1
        fi
    fi
fi

# Symlink to ~/.config/nvim
NVIM_DIR="$HOME/.config/nvim"

if [ -d "$NVIM_DIR" ] && [ ! -L "$NVIM_DIR" ]; then
    echo "==> Backing up existing nvim config..."
    mv "$NVIM_DIR" "${NVIM_DIR}.bak.$(date +%Y%m%d%H%M%S)"
fi

echo "==> Symlinking lazyvim to $NVIM_DIR..."
ln -sfn "$LAZYVIM_DIR" "$NVIM_DIR"

# Warm the plugin set now instead of on the first launch. Without this the
# first `nvim` in a fresh environment clones ~70 plugins, compiles lazy.nvim's
# byte code and looks hung for a minute or two. `Lazy! restore` installs the
# locked set from lazy-lock.json (fallback: `Lazy! sync`). Headless,
# time-boxed, never fails the install; DOTS_NVIM_WARMUP=0 opts out.
#
# The result (~600 MB of plugins, mason tools and treesitter parsers under
# ~/.local/share/nvim) is cached under DOTS_CACHE_DIR/state, keyed by the
# lazyvim submodule commit and the nvim version, so a fresh environment
# restores it in seconds instead of re-cloning every plugin from GitHub.
LAZYVIM_SHA="$(git -C "$LAZYVIM_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
NVIM_VER="$(nvim --version 2>/dev/null | head -n 1 | awk '{print $2}' || true)"
LAZYVIM_STATE_KEY="lazyvim-${LAZYVIM_SHA}-nvim-${NVIM_VER:-unknown}"
lazyvim_restored=0
if state_cache_restore "$LAZYVIM_STATE_KEY" .local/share/nvim; then
    lazyvim_restored=1
fi

if [ "$lazyvim_restored" -eq 0 ] && [ "${DOTS_NVIM_WARMUP:-1}" != "0" ] && command -v nvim >/dev/null 2>&1; then
    echo "==> Warming up LazyVim plugins (headless)..."
    if timeout 420 nvim --headless "+Lazy! restore" +qa >/dev/null 2>&1 ||
        timeout 420 nvim --headless "+Lazy! sync" +qa >/dev/null 2>&1; then
        state_cache_save "$LAZYVIM_STATE_KEY" .local/share/nvim
    else
        echo "==> LazyVim warm-up failed; the first nvim launch will finish installing plugins" >&2
    fi
fi

echo "==> LazyVim installed. Plugins are warmed up; run 'nvim'."
