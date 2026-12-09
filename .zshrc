# =============================================================================
#                            ZSH Configuration File
# =============================================================================

# XDG Base Directory Specification
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_CACHE_HOME="$HOME/.cache"
export XDG_DATA_HOME="$HOME/.local/share"

# ZSH Configuration
export ZSH="$HOME/.oh-my-zsh"
ZSH_THEME="pretty"
plugins=(git)

# =============================================================================
#                                Path Management
# =============================================================================

# Helper function to add to PATH only if directory exists and isn't already in PATH
pathadd() {
  if [ -d "$1" ] && [[ ":$PATH:" != *":$1:"* ]]; then
    PATH="$1:${PATH}"
  fi
}

# Homebrew setup - cross-platform detection
if [[ -f /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
elif [[ -f /usr/local/bin/brew ]]; then
  eval "$(/usr/local/bin/brew shellenv)"
elif [[ -f /home/linuxbrew/.linuxbrew/bin/brew ]]; then
  eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
fi

# Disable Homebrew auto-update
#export HOMEBREW_NO_AUTO_UPDATE=1

# Disable Copilot CLI auto-update
export COPILOT_AUTO_UPDATE=false

# Homemade scripts
pathadd "$HOME/bin"
pathadd "$HOME/dotfiles/shell_scripts"

# =============================================================================
#                           Development Environments
# =============================================================================

# Android Studio
export ANDROID_HOME="$HOME/Library/Android/sdk"
export ANDROID_USER_HOME="$HOME/.android"
pathadd "$ANDROID_HOME/emulator"
pathadd "$ANDROID_HOME/tools"
pathadd "$ANDROID_HOME/tools/bin"
pathadd "$ANDROID_HOME/platform-tools"

# Flutter (lazy loading approach)
flutter_init() {
  pathadd "$HOME/sdks/flutter/bin"  # symlink to the current Flutter (ln -sfn ~/sdks/flutter-X.Y.Z ~/sdks/flutter)
  pathadd "$HOME/dev/flutter/.pub-cache/bin"
  pathadd "$HOME/.pub-cache/bin"
}

# Auto-initialize Flutter (comment out if you want to use lazy loading)
flutter_init

# Java
pathadd "/opt/homebrew/opt/openjdk@17/bin"
export JAVA_CPPFLAGS="-I/opt/homebrew/opt/openjdk@17/include"

# Node
pathadd "/opt/homebrew/opt/node@18/bin"
export NODE_LDFLAGS="-L/opt/homebrew/opt/node@18/lib"
export NODE_CPPFLAGS="-I/opt/homebrew/opt/node@18/include"

# Combine all CPPFLAGS (avoids overwriting)
export CPPFLAGS="${JAVA_CPPFLAGS} ${NODE_CPPFLAGS}"

# Docker (OrbStack)
export DOCKER_HOST="unix://${HOME}/.orbstack/run/docker.sock"

# =============================================================================
#                                    Aliases
# =============================================================================

alias tma='tmux attach || tmux new-session'
alias sudo="sudo "
alias v='nvim'
alias vim='nvim'
alias gmj='gitmoji -c'
alias bbd='brew bundle dump -f --global'
alias t="tree"

# =============================================================================
#                            Plugins and Extensions
# =============================================================================

# Source plugins
source "/opt/homebrew/share/zsh-autosuggestions/zsh-autosuggestions.zsh"
source "/opt/homebrew/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh"
source "/opt/homebrew/opt/zsh-git-prompt/zshrc.sh"

# Load Oh My Zsh
source $ZSH/oh-my-zsh.sh

# pnpm
export PNPM_HOME="/Users/mxthz/.local/share/pnpm"
case ":$PATH:" in
  *":$PNPM_HOME/bin:"*) ;;
  *) export PATH="$PNPM_HOME/bin:$PATH" ;;
esac
# pnpm end

# NVM
export NVM_DIR="$HOME/.nvm"
[ -s "/opt/homebrew/opt/nvm/nvm.sh" ] && \. "/opt/homebrew/opt/nvm/nvm.sh"  # This loads nvm
[ -s "/opt/homebrew/opt/nvm/etc/bash_completion.d/nvm" ] && \. "/opt/homebrew/opt/nvm/etc/bash_completion.d/nvm"  # This loads nvm bash_completion

# CLAUDE CODE
# bare `claude` uses ~/.claude (formerly .claude-perso) by default

claude-pro() {
  CLAUDE_CONFIG_DIR="$HOME/.claude-pro" claude "$@"
}

# rbenv
eval "$(rbenv init - zsh)"

# Rust (homebrew rustup proxies: cargo, rustc, etc.)
export PATH="/opt/homebrew/opt/rustup/bin:$PATH"

# Inside tmux, TERM_PROGRAM is overwritten with "tmux"; restore Ghostty's so
# tools (Claude Code, etc.) still detect it and enable progress/icons.
if [[ -n "$TMUX" && -n "$GHOSTTY_RESOURCES_DIR" ]]; then
  export TERM_PROGRAM=ghostty
  export TERM_PROGRAM_VERSION="$(tmux show-environment -g TERM_PROGRAM_VERSION 2>/dev/null | cut -d= -f2)"
  # Claude Code clamps to 256 colors under tmux unless told the terminal does truecolor.
  export CLAUDE_CODE_TMUX_TRUECOLOR=1
fi

# Claude Code native install
export PATH="$HOME/.local/bin:$PATH"

# Flutter 3.50 before Homebrew's flutter
export PATH="$HOME/sdks/flutter/bin:$PATH"
