#!/bin/bash

# Environment detection utilities

codex_auto_review_filter_enabled() {
    [[ "${CODE_NOTIFY_CODEX_SUPPRESS_AUTO_REVIEW:-}" == "true" ]]
}

# Check for our dispatcher even when a running Codex session still has a
# cached hook list. A user's own notify.sh can take the same arguments.
codex_question_hook_installed() {
    local file="${CODEX_HOME:-$HOME/.codex}/hooks.json"
    grep -Eq '(code-notify/[^"]*notifier\.sh|\.claude/notifications/notify\.sh) Question codex"' "$file" 2>/dev/null
}

# Detect Claude Code installation
detect_claude_code() {
    # Check common locations for Claude hooks
    local possible_locations=(
        "$HOME/.claude"
        "$HOME/.config/claude"
        "/usr/local/claude"
        "/opt/claude"
    )
    
    for location in "${possible_locations[@]}"; do
        if [[ -d "$location" ]]; then
            echo "$location"
            return 0
        fi
    done
    
    return 1
}

# Detect if terminal-notifier is installed (macOS)
detect_terminal_notifier() {
    if command -v terminal-notifier &> /dev/null; then
        echo "$(which terminal-notifier)"
        return 0
    fi
    return 1
}

# Detect if wsl-notify-send.exe is installed (WSL)
detect_wsl_notify_send() {
    if command -v wsl-notify-send.exe &> /dev/null; then
        echo "$(which wsl-notify-send.exe)"
        return 0
    fi
    return 1
}

# Detect user's shell
detect_shell() {
    local shell_name=$(basename "$SHELL")
    echo "$shell_name"
}

# Detect OS
detect_os() {
    case "$(uname -s)" in
        Darwin*)
            echo "macos"
            ;;
        Linux*)
            if grep -qi microsoft /proc/version 2>/dev/null; then
                echo "wsl"
            else
                echo "linux"
            fi
            ;;
        CYGWIN*|MINGW*|MSYS*)
            echo "windows"
            ;;
        *)
            echo "unknown"
            ;;
    esac
}

# Check if we're in a git repository
is_git_repo() {
    git rev-parse --git-dir &> /dev/null
}

# Get a project name for a directory. Prefer the containing Git worktree so
# hooks fired from a subdirectory still identify the project consistently.
get_project_name_at() {
    local directory="${1:-$PWD}"
    local root

    root=$(git -C "$directory" rev-parse --show-toplevel 2>/dev/null) && {
        basename "$root"
        return
    }
    basename "${directory%/}"
}

# Get project name for the current working directory.
get_project_name() {
    get_project_name_at "$PWD"
}

# Get project root
get_project_root() {
    if is_git_repo; then
        git rev-parse --show-toplevel
    else
        echo "$PWD"
    fi
}

# Check if running in Claude Code environment
is_claude_code_env() {
    # Check for Claude Code specific environment variables
    [[ -n "$CLAUDE_CODE_SESSION" ]] || [[ -n "$CLAUDE_HOOK_TYPE" ]]
}

# Detect Codex CLI installation
detect_codex() {
    # Check if codex command exists
    if command -v codex &> /dev/null; then
        # Return config location
        local config_dir="$HOME/.codex"
        echo "$config_dir"
        return 0
    fi
    return 1
}

# Detect Gemini CLI installation
detect_gemini_cli() {
    # Check if gemini command exists
    if command -v gemini &> /dev/null; then
        # Return config location
        local config_dir="$HOME/.gemini"
        echo "$config_dir"
        return 0
    fi
    return 1
}

# Detect Antigravity CLI (agy) installation
detect_antigravity() {
    # Check if the agy command exists (Antigravity CLI, successor to Gemini CLI)
    if command -v agy &> /dev/null; then
        # Return config location
        local config_dir="$HOME/.gemini/antigravity-cli"
        echo "$config_dir"
        return 0
    fi
    return 1
}

# Detect pi (containerized via pi-less-yolo)
detect_pi() {
    # pi runs inside a container, so `command -v pi` says nothing on the host.
    # Its state directory is the marker: pi-less-yolo bind-mounts it, and the
    # hook this install writes goes inside it.
    local state_dir="${CODE_NOTIFY_PI_STATE_DIR:-$HOME/.pi/agent}"
    if [[ -d "$state_dir" ]]; then
        echo "$state_dir"
        return 0
    fi
    return 1
}

# Detect omp / oh-my-pi (containerized via pi-less-yolo)
detect_omp() {
    local state_dir="${CODE_NOTIFY_OMP_STATE_DIR:-$HOME/.omp/agent}"
    if [[ -d "$state_dir" ]]; then
        echo "$state_dir"
        return 0
    fi
    return 1
}

# Detect opencode installation
detect_opencode() {
    # The command is the marker: unlike the containerized agents, opencode
    # runs on the host, and its config directory may not exist yet on a fresh
    # install (the plugin install creates it).
    if command -v opencode &> /dev/null; then
        local config_dir="${CODE_NOTIFY_OPENCODE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/opencode}"
        echo "$config_dir"
        return 0
    fi
    return 1
}

# Get list of all installed AI coding tools
get_installed_tools() {
    local tools=()

    if detect_claude_code &> /dev/null; then
        tools+=("claude")
    fi

    if detect_codex &> /dev/null; then
        tools+=("codex")
    fi

    if detect_gemini_cli &> /dev/null; then
        tools+=("gemini")
    fi

    if detect_antigravity &> /dev/null; then
        tools+=("antigravity")
    fi

    if detect_pi &> /dev/null; then
        tools+=("pi")
    fi

    if detect_omp &> /dev/null; then
        tools+=("omp")
    fi

    if detect_opencode &> /dev/null; then
        tools+=("opencode")
    fi

    # Return space-separated list
    echo "${tools[*]}"
}

# Check if a specific tool is installed
is_tool_installed() {
    local tool="$1"

    case "$tool" in
        "claude")
            detect_claude_code &> /dev/null
            ;;
        "codex")
            # Explicit setup and status can use an existing Codex home even
            # when the client bundles its CLI. Bulk discovery stays PATH-based.
            [[ -d "${CODEX_HOME:-$HOME/.codex}" ]] || detect_codex &> /dev/null
            ;;
        "gemini")
            detect_gemini_cli &> /dev/null
            ;;
        "antigravity")
            detect_antigravity &> /dev/null
            ;;
        "pi")
            detect_pi &> /dev/null
            ;;
        "omp")
            detect_omp &> /dev/null
            ;;
        "opencode")
            detect_opencode &> /dev/null
            ;;
        *)
            return 1
            ;;
    esac
}
