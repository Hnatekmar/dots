#!/bin/bash
set -euo pipefail

source "$(dirname "$0")/../utils.sh"

# Track the newest release by default: a bootstrap is the one place that is
# allowed to move the binary, since opencode.json sets autoupdate=false.
# OPENCODE_VERSION=<x.y.z> pins a single install for a reproducible rebuild, and
# OPENCODE_FALLBACK_VERSION is what an unreachable registry resolves to.
OPENCODE_VERSION="${OPENCODE_VERSION:-latest}"
OPENCODE_FALLBACK_VERSION=2.4.5
# The skill installer is a tool too: pin it so a bootstrap months from now
# behaves like today's. Bump deliberately, then re-run this feature.
SKILLS_CLI_VERSION=1.7.2
FEATURE_DIR="$(cd "$(dirname "$0")" && pwd)"
SKILLS_LOCK="$FEATURE_DIR/skills-lock.json"

# Drop skill trees that an older revision of this repo stowed. They are
# installed by `npx skills` now (see below), and a stale copy in
# ~/.config/opencode/skills would shadow the fresh one. Only trees made
# entirely of symlinks are removed: a directory holding real files belongs to
# the user and stays.
prune_stowed_skill_tree() {
    local dir="$1"
    [ -d "$dir" ] || return 0
    if [ -n "$(find "$dir" -type f -print -quit)" ]; then
        echo "==> Keeping $dir (it holds real files, not stow symlinks)"
        return 0
    fi
    rm -rf "$dir"
}

for bucket in engineering in-progress misc productivity deprecated; do
    prune_stowed_skill_tree "$HOME/.config/opencode/skills/$bucket"
done

stow_pkg "$(dirname "$0")/dotfiles" opencode

# opencode.json is rendered from a template instead of stowed: the websearch
# provider below is chosen from the environment at bootstrap time.
render_opencode_config() {
    mkdir -p "$HOME/.config/opencode"
    # A previous install stowed this file; drop the symlink before writing.
    rm -f "$HOME/.config/opencode/opencode.json"
    cp "$FEATURE_DIR/templates/opencode.json" "$HOME/.config/opencode/opencode.json"
    # A provider selected in config is what exposes opencode's native websearch
    # tool; the API key alone does not (verified on 2.3.2 and 2.4.5: without this
    # key the agent reports "No web search tool exists" while
    # /api/websearch/provider still answers). Use the first vendor credential
    # the machine has, and leave the key out when there is none.
    local ws_provider="" ws_var
    for ws_var in EXA_API_KEY TAVILY_API_KEY FIRECRAWL_API_KEY PARALLEL_API_KEY TINYFISH_API_KEY; do
        if [ -n "${!ws_var:-}" ]; then
            ws_provider=$(printf '%s' "${ws_var%_API_KEY}" | tr '[:upper:]' '[:lower:]')
            break
        fi
    done
    python3 - "$HOME/.config/opencode/opencode.json" "$ws_provider" <<'PY'
import json, sys
path, provider = sys.argv[1], sys.argv[2]
with open(path) as fh:
    config = json.load(fh)
if provider:
    config["websearch"] = {"provider": provider}
else:
    config.pop("websearch", None)
with open(path, "w") as fh:
    json.dump(config, fh, indent=2)
    fh.write("\n")
PY
    chmod 0644 "$HOME/.config/opencode/opencode.json"
    if [ -n "$ws_provider" ]; then
        echo "==> opencode web search: ${ws_provider}"
    else
        echo "==> opencode web search: disabled (no vendor key in the environment)"
    fi
}

render_opencode_config

# Shared skill set from mattpocock/skills, installed into opencode's global
# agent-compatible dir (~/.agents/skills), which opencode loads alongside
# ~/.config/opencode/skills.
#
# skills-lock.json pins the SET: 38 skill names with their source paths. Restore
# from it so a skill added upstream does not appear in the agent's instruction
# space on the next bootstrap. It does not pin content (the CLI stores a hash
# but does not verify it on restore); pinning bytes would mean vendoring, which
# this repo forbids because a stowed copy shadows the npx-installed one.
# DO_NOT_TRACK=1 disables the CLI's install telemetry.
install_shared_skills() {
    if ! command -v npx >/dev/null 2>&1; then
        echo "WARN: npx not found (run 00_node first); skipping the shared skill set" >&2
        return 0
    fi

    if [ -f "$SKILLS_LOCK" ]; then
        echo "==> Restoring the pinned skill set from skills-lock.json"
        # experimental_install reads the lockfile from the working directory.
        # -g puts the result in ~/.agents/skills. Without it the CLI would fill
        # .agents/skills inside the repo instead, so a project-scope result
        # counts as a failure: check the global tree and clean up any stray.
        if ( cd "$FEATURE_DIR" && DO_NOT_TRACK=1 npx -y "skills@${SKILLS_CLI_VERSION}" experimental_install -g -y ) \
            && [ -f "$HOME/.agents/skills/code-review/SKILL.md" ]; then
            echo "==> Shared skill set restored from the lockfile"
            return 0
        fi
        if [ -d "$FEATURE_DIR/.agents" ]; then
            rm -rf "$FEATURE_DIR/.agents"
            echo "WARN: restore wrote into the repo (no -g support); removed it" >&2
        fi
        echo "WARN: lockfile restore failed; falling back to an unpinned install" >&2
    fi

    echo "==> Installing mattpocock/skills via npx skills@${SKILLS_CLI_VERSION} (unpinned set)"
    if DO_NOT_TRACK=1 npx -y "skills@${SKILLS_CLI_VERSION}" add mattpocock/skills \
        --skill '*' -a opencode -g --copy -y; then
        echo "==> Shared skill set installed in ~/.agents/skills"
    else
        echo "WARN: 'npx skills add' failed; re-run this feature to retry" >&2
    fi
}

# The shared skill set is state-cached under its lockfile digest: restoring
# ~/.agents/skills skips the npx round-trip entirely (the lockfile pins the set).
SKILLS_STATE_KEY="agents-skills-$(digest_of "$SKILLS_LOCK" sha256 2>/dev/null | cut -c1-12)"
if state_cache_restore "$SKILLS_STATE_KEY" .agents/skills; then
    echo "==> Shared skill set restored from state cache"
else
    install_shared_skills
    if [ -f "$HOME/.agents/skills/code-review/SKILL.md" ]; then
        state_cache_save "$SKILLS_STATE_KEY" .agents/skills
    fi
fi

# Install the wrapper before the idempotency check. check_command_version
# resolves whatever `opencode` PATH offers, so a binary from an older install
# (or one in /usr/local/bin) would otherwise satisfy the check while
# ~/.local/bin/opencode stays missing, and the run would exit without placing
# the wrapper. A wrapper with no binary behind it fails the check, which is
# what we want.
install_wrapper() {
    local src="$FEATURE_DIR/opencode-wrapper.sh"
    local dst="$HOME/.local/bin/opencode"
    [ -f "$src" ] || return 0
    mkdir -p "$HOME/.local/bin"
    # rm first: cat/cp onto an existing symlink would write through it into
    # ~/.opencode/bin/opencode and destroy the vendor binary.
    rm -f "$dst"
    cp "$src" "$dst"
    chmod 0755 "$dst"
}
install_wrapper

# The npm platform package the vendor installer fetches: x86_64 without AVX2
# gets -baseline, musl distros get -musl.
opencode_target() {
    local target
    target="linux-$(map_arch x64 arm64)"
    if [ "$(uname -m)" = "x86_64" ] && ! grep -qwi avx2 /proc/cpuinfo 2>/dev/null; then
        target="${target}-baseline"
    fi
    if [ -f /etc/alpine-release ] ||
        { command -v ldd >/dev/null 2>&1 && ldd --version 2>&1 | grep -qi musl; }; then
        target="${target}-musl"
    fi
    printf '%s\n' "$target"
}

# `latest` comes from the npm dist-tag of THIS platform's package, so the
# version we gate on, cache under and verify is the version the tarball
# carries. Resolving before the gate is what lets an installed older build
# upgrade itself; a registry that cannot answer falls back to the last known
# version rather than failing the bootstrap.
resolve_opencode_version() {
    [ "$OPENCODE_VERSION" = latest ] || return 0
    local target json resolved
    target=$(opencode_target)
    if json=$(curl -fsSL --connect-timeout 15 --speed-limit 1024 --speed-time 60 \
        --max-time 30 "https://registry.npmjs.org/@opencode%2fcli-${target}/latest" 2>/dev/null) &&
        resolved=$(printf '%s' "$json" | python3 -c '
import json, sys
print(json.load(sys.stdin).get("version", ""))
' 2>/dev/null) && [ -n "$resolved" ]; then
        OPENCODE_VERSION="$resolved"
        echo "==> opencode latest is $OPENCODE_VERSION (@opencode/cli-${target})"
    else
        OPENCODE_VERSION="$OPENCODE_FALLBACK_VERSION"
        echo "WARN: could not resolve the latest opencode; using $OPENCODE_VERSION" >&2
    fi
}

resolve_opencode_version
CACHE_KEY="opencode/${OPENCODE_VERSION}"

# The installed binary (~260 MB under ~/.opencode); keyed by the resolved
# version so a cached copy satisfies the version gate and skips the copy of
# the npm tarball on a fresh environment.
OPENCODE_STATE_KEY="opencode-state-${OPENCODE_VERSION}"
state_cache_restore "$OPENCODE_STATE_KEY" .opencode >/dev/null 2>&1 || true

if check_command_version opencode "$OPENCODE_VERSION"; then
    hash -r 2>/dev/null || true
    resolved="$(command -v opencode 2>/dev/null || true)"
    if [ -n "$resolved" ] && [ "$resolved" != "$HOME/.local/bin/opencode" ]; then
        echo "WARN: opencode resolves to $resolved, not $HOME/.local/bin/opencode" >&2
    fi
    # check_command_version compares with >=, not ==: a newer binary satisfies
    # it and is left in place. opencode.json sets autoupdate=false for that
    # reason, so the version moves on a bootstrap that resolves a newer latest
    # (or on a pinned OPENCODE_VERSION bump), never between bootstraps.
    echo "==> opencode $OPENCODE_VERSION already installed, skipping"
    exit 0
fi

TMP_FOLDER=$(mktemp -d)
trap 'rm -rf "$TMP_FOLDER"' EXIT

# Cache the vendor installer too, so a re-run does not depend on opencode.ai.
fetch_cached "https://opencode.ai/v2/install" "$CACHE_KEY/install.sh" "$TMP_FOLDER/install.sh"

# Mirror the vendor installer's download step, but pull the ~80 MB npm tarball
# through the cache and verify npm's own sha512 integrity hash (the vendor
# installer verifies nothing). Returns non-zero when the package cannot be
# resolved, so the caller can fall back to the vendor installer.
install_from_cache() {
    local url integrity digest_hex tgz parsed target
    target=$(opencode_target)

    fetch_cached "https://registry.npmjs.org/@opencode%2fcli-${target}/${OPENCODE_VERSION}" \
        "$CACHE_KEY/cli-${target}.json" "$TMP_FOLDER/cli-${target}.json" || return 1

    parsed=$(python3 -c '
import json, sys
with open(sys.argv[1]) as fh:
    dist = json.load(fh).get("dist", {})
url = dist.get("tarball", "")
integrity = dist.get("integrity", "")
if not url or not integrity.startswith("sha512-"):
    sys.exit(1)
print(url)
print(integrity)
' "$TMP_FOLDER/cli-${target}.json") || return 1

    { read -r url; read -r integrity; } <<< "$parsed"

    tgz="$TMP_FOLDER/$(basename "$url")"
    digest_hex=$(printf '%s' "${integrity#sha512-}" | base64 -d | od -An -v -tx1 | tr -d ' \n')
    fetch_cached "$url" "$CACHE_KEY/$(basename "$url")" "$tgz" "sha512:${digest_hex}" || return 1

    mkdir -p "$TMP_FOLDER/extract"
    tar -xzf "$tgz" -C "$TMP_FOLDER/extract" package/bin/opencode || return 1

    # --binary keeps the vendor installer's install layout and legacy shim
    # while skipping its own (uncached) download.
    bash "$TMP_FOLDER/install.sh" --no-modify-path \
        --binary "$TMP_FOLDER/extract/package/bin/opencode"
}

if ! install_from_cache; then
    echo "WARN: could not resolve the npm package, using the vendor installer" >&2
    # --no-modify-path: the installer would append a PATH export to ~/.bashrc,
    # which is not ours to edit. The symlink below exposes the binary through
    # ~/.local/bin instead, which bootstrap.sh already puts on PATH.
    bash "$TMP_FOLDER/install.sh" --version "$OPENCODE_VERSION" --no-modify-path
fi

state_cache_save "$OPENCODE_STATE_KEY" .opencode

echo "==> opencode ${OPENCODE_VERSION} installed (~/.local/bin/opencode wraps ~/.opencode/bin/opencode)"
