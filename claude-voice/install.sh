#!/usr/bin/env bash
# Installs the Claude Code voice setup (Kokoro read-aloud, dictation-aware replies). See README.md.
# Idempotent; safe to re-run. Assets and state live in ~/.claude-pro (the hooks derive that dir from their own location).
# Opt-outs (set to 1): CLAUDE_VOICE_SKIP_NET (no downloads, clone or cargo build), CLAUDE_VOICE_SKIP_LAUNCHD,
# CLAUDE_VOICE_SKIP_SERVICES. CLAUDE_VOICE_FORCE=1 rebuilds koko and re-downloads the models.
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CFG="$HOME/.claude-pro"
TTS="$CFG/tts"
BIN="$TTS/bin"
MIC_LABEL="com.mxthz.claude-mic-log"
BAR_LABEL="com.mxthz.claude-kokoro-bar"

KOKOROS_REPO="https://github.com/lucasjinreal/Kokoros"
KOKOROS_COMMIT="dda39518d210ba48a63782e524eaee435eab17a7"
MODEL_BASE="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0"
MODEL_SHA256="6e742170d309016e5891a994e1ce1559c702a2ccd0075e67ef7157974f6406cb"
VOICES_SHA256="bca610b8308e8d99f32e6fe4197e7ec01679264efed0cac9140fe9c29f1fbf7d"

SKIP_NET="${CLAUDE_VOICE_SKIP_NET:-0}"
FORCE="${CLAUDE_VOICE_FORCE:-0}"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "claude-voice: macOS only, skipping."
  exit 0
fi

say() { echo "claude-voice: $*"; }

# link_file SRC DEST: DEST becomes a symlink to the repo file (the repo is the source of truth).
# A real file is replaced only when byte-identical to SRC, and a symlink only when it already points into this repo,
# so local edits and links maintained by something else are never clobbered. The swap is atomic (temp link, then mv).
link_file() {
  local src="$1" dest="$2" tmp
  if [ -L "$dest" ]; then
    [ "$(readlink "$dest")" = "$src" ] && return
    case "$(readlink "$dest")" in "$SRC_DIR"/*) ;; *) say "skipping $dest (symlink to $(readlink "$dest"))"; return ;; esac
  elif [ -e "$dest" ]; then
    cmp -s "$src" "$dest" || { say "skipping $dest (exists and differs from the repo copy; remove it to link)"; return; }
  fi
  mkdir -p "$(dirname "$dest")"
  tmp="$dest.link.$$"
  ln -s "$src" "$tmp"
  mv -f "$tmp" "$dest"
  say "linked $dest -> $src"
}

# ---- 1. hooks (symlinks; scripts keep $0 as the link path, so CFG stays ~/.claude-pro) ----
mkdir -p "$CFG/hooks" "$BIN"
for f in "$SRC_DIR"/hooks/*; do
  link_file "$f" "$CFG/hooks/$(basename "$f")"
done

# ---- 2. C binaries (local build products; sources are symlinked next to them) ----
build_c() {
  local name="$1"; shift
  link_file "$SRC_DIR/src/$name.c" "$BIN/$name.c"
  if [ -x "$BIN/$name" ] && [ ! "$SRC_DIR/src/$name.c" -nt "$BIN/$name" ]; then
    return 1
  fi
  if ! command -v clang >/dev/null 2>&1; then
    say "clang not found (run 'xcode-select --install'); cannot build $name" >&2
    return 2
  fi
  # Built beside the target and moved over it, so a running copy (and its page cache) is never rewritten in place.
  clang -O2 -o "$BIN/$name.new.$$" "$SRC_DIR/src/$name.c" "$@" && mv -f "$BIN/$name.new.$$" "$BIN/$name" || { rm -f "$BIN/$name.new.$$"; return 2; }
  say "built $name"
}

# build_swift NAME: single-file AppKit program src/NAME.swift -> $BIN/NAME (atomic swap like build_c). Returns 0 when built, 1 when up to date, 2 on failure.
build_swift() {
  local name="$1"
  link_file "$SRC_DIR/src/$name.swift" "$BIN/$name.swift"
  if [ -x "$BIN/$name" ] && [ ! "$SRC_DIR/src/$name.swift" -nt "$BIN/$name" ]; then
    return 1
  fi
  if ! command -v swiftc >/dev/null 2>&1; then
    say "swiftc not found (run 'xcode-select --install'); cannot build $name" >&2
    return 2
  fi
  # Ad-hoc signature with a fixed identifier. The designated requirement stays the default (cdhash): an identifier-only requirement would let any binary with that identifier inherit the Accessibility grant, so the grant is deliberately dropped on every rebuild.
  swiftc -O -o "$BIN/$name.new.$$" "$SRC_DIR/src/$name.swift" \
    && { codesign -f -s - -i "com.mxthz.$name" "$BIN/$name.new.$$" || { say "codesign failed" >&2; false; }; } \
    && mv -f "$BIN/$name.new.$$" "$BIN/$name" || { rm -f "$BIN/$name.new.$$"; return 2; }
  say "built $name"
}
set +e
build_c tts-log
build_c tts-player -framework AudioToolbox -framework CoreFoundation
build_c mic-log -framework CoreAudio -framework CoreFoundation; MIC_REBUILT=$?
build_c mic-watch -framework CoreAudio -framework CoreFoundation
build_swift KokoroBar; BAR_REBUILT=$?
set -e
[ "$MIC_REBUILT" -eq 0 ] || MIC_REBUILT=
[ "$BAR_REBUILT" -eq 0 ] || BAR_REBUILT=

# ---- 2b. chime (played before each Claude reply; delete the file to regenerate, replace it to customize) ----
if [ ! -s "$TTS/chime.wav" ]; then
  mkdir -p "$TTS"
  if /usr/bin/python3 -I "$SRC_DIR/hooks/tts-chime.py" "$TTS/chime.wav"; then say "generated $TTS/chime.wav"; else say "could not generate the chime (python3 failed); replies play without it" >&2; fi
fi

# ---- 3. models ------------------------------------------------------------
fetch_model() {
  local name="$1" sha="$2" dest="$TTS/$1"
  if [ -f "$dest" ] && [ "$FORCE" != 1 ]; then return; fi
  if [ "$SKIP_NET" = 1 ]; then say "skipping download of $name (CLAUDE_VOICE_SKIP_NET=1)"; return; fi
  mkdir -p "$TTS"
  say "downloading $name..."
  curl -fL --retry 3 -o "$dest.part" "$MODEL_BASE/$name"
  mv "$dest.part" "$dest"
  local got
  got="$(shasum -a 256 "$dest" | cut -d' ' -f1)"
  [ "$got" = "$sha" ] || say "WARNING: $name sha256 is $got, expected $sha (the release may have changed)"
}
# TODO(verify): the int8 model is assumed to be published in the same release as the other kokoro-onnx model files.
fetch_model kokoro-v1.0.int8.onnx "$MODEL_SHA256"
fetch_model voices-v1.0.bin "$VOICES_SHA256"

# ---- 4. koko (Kokoros at the pinned commit) + espeak-ng-data -----------------
if { [ ! -x "$BIN/koko" ] || [ ! -d "$TTS/espeak-ng-data" ] || [ "$FORCE" = 1 ]; }; then
  if [ "$SKIP_NET" = 1 ]; then
    say "skipping koko build (CLAUDE_VOICE_SKIP_NET=1)"
  else
    export PATH="/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"
    for tool in cargo cmake git; do
      command -v "$tool" >/dev/null 2>&1 || { say "missing $tool (brew bundle installs cmake, opus, pkgconf, rustup)" >&2; exit 1; }
    done
    if ! rustup toolchain list 2>/dev/null | grep -q .; then rustup default stable; fi
    BUILD="$(mktemp -d "${TMPDIR:-/tmp}/kokoros-build.XXXXXX")"
    trap 'rm -rf "$BUILD"' EXIT
    git clone "$KOKOROS_REPO" "$BUILD/kokoros"
    git -C "$BUILD/kokoros" checkout --quiet "$KOKOROS_COMMIT"
    (cd "$BUILD/kokoros" && cargo build --release)
    install -m 755 "$BUILD/kokoros/target/release/koko" "$BIN/koko"
    say "installed koko"
    if [ ! -d "$TTS/espeak-ng-data" ] || [ "$FORCE" = 1 ]; then
      # koko bakes in the espeak-ng data path of its build dir, so the data is copied out before the build dir is deleted.
      # tts-play.sh points PIPER_ESPEAKNG_DATA_DIRECTORY at $TTS.
      DATA="$(find "$BUILD/kokoros/target/release/build" -type d -name espeak-ng-data -path '*espeak-rs-sys-*' 2>/dev/null | head -n 1)"
      [ -n "$DATA" ] || DATA="/Applications/calibre.app/Contents/Resources/espeak-ng-data"
      if [ -d "$DATA" ]; then
        rm -rf "$TTS/espeak-ng-data"
        cp -R "$DATA" "$TTS/espeak-ng-data"
        say "copied espeak-ng-data from $DATA"
      else
        say "ERROR: no espeak-ng-data found in the build output; copy one to $TTS/espeak-ng-data" >&2
        exit 1
      fi
    fi
  fi
fi

# ---- 5. output style + settings hooks --------------------------------------
# ~/.claude-pro always hosts the assets; the other profile dirs are only touched when they exist.
CLAUDE_DIRS=("$CFG")
[ -d "$HOME/.claude" ] && CLAUDE_DIRS+=("$HOME/.claude")

merge_hooks() {
  local settings="$1" tmp
  [ -f "$settings" ] || echo '{}' > "$settings"
  tmp="$(mktemp "$settings.XXXXXX")"
  jq --slurpfile snip "$SRC_DIR/settings-hooks.json" '
    reduce ($snip[0].hooks | to_entries[]) as $e (.;
      reduce $e.value[] as $g (.;
        if ([.hooks[$e.key][]?.hooks[]?.command] | index($g.hooks[0].command))
        then . else .hooks[$e.key] += [$g] end))' "$settings" > "$tmp"
  if cmp -s "$settings" "$tmp"; then
    rm -f "$tmp"
  else
    [ -e "$settings.bak-claude-voice" ] || cp "$settings" "$settings.bak-claude-voice"
    cat "$tmp" > "$settings"   # keeps the file's mode and any symlink
    rm -f "$tmp"
    say "merged voice hooks into $settings"
  fi
}

if ! command -v jq >/dev/null 2>&1; then
  say "jq not found; skipping the settings merge (merge settings-hooks.json by hand)" >&2
else
  for d in "${CLAUDE_DIRS[@]}"; do
    link_file "$SRC_DIR/output-styles/Voice.md" "$d/output-styles/Voice.md"
    merge_hooks "$d/settings.json"
  done
fi

# ---- 6. Services (Speak with Kokoro / Stop Kokoro) --------------------------
if [ "${CLAUDE_VOICE_SKIP_SERVICES:-0}" != 1 ]; then
  CHANGED=
  mkdir -p "$HOME/Library/Services"
  for w in "$SRC_DIR"/services/*.workflow; do
    dest="$HOME/Library/Services/$(basename "$w")"
    if [ -d "$dest" ] && diff -r "$w" "$dest" >/dev/null 2>&1; then continue; fi
    rm -rf "$dest"
    cp -R "$w" "$dest"
    CHANGED=1
    say "installed $dest"
  done
  if [ -n "$CHANGED" ]; then /System/Library/CoreServices/pbs -update 2>/dev/null || true; fi
fi

# ---- 7. LaunchAgents (mic-log, KokoroBar menu bar app) ------------------------
# launch_agent LABEL REBUILT BINARY: generates the plist from the template, (re)bootstraps it when it changed or is not loaded,
# kickstarts it when the binary was rebuilt. A missing binary (failed build) is skipped.
launch_agent() {
  local label="$1" rebuilt="$2" bin="$3" plist="$HOME/Library/LaunchAgents/$1.plist" newplist domain="gui/$(id -u)"
  [ -x "$bin" ] || { say "skipping $label ($bin not built)"; return; }
  newplist="$(mktemp)"
  sed "s#@HOME@#$HOME#g" "$SRC_DIR/launchagent/$label.plist.template" > "$newplist"
  plutil -lint "$newplist" >/dev/null
  if [ -f "$plist" ] && cmp -s "$newplist" "$plist" && launchctl print "$domain/$label" >/dev/null 2>&1; then
    [ -z "$rebuilt" ] || launchctl kickstart -k "$domain/$label" >/dev/null 2>&1 || true
  else
    launchctl bootout "$domain/$label" >/dev/null 2>&1 || true
    install -m 644 "$newplist" "$plist"
    if launchctl bootstrap "$domain" "$plist"; then say "bootstrapped $label"; else say "bootstrap $label failed"; fi
  fi
  rm -f "$newplist"
}
if [ "${CLAUDE_VOICE_SKIP_LAUNCHD:-0}" != 1 ]; then
  mkdir -p "$HOME/Library/LaunchAgents"
  launch_agent "$MIC_LABEL" "$MIC_REBUILT" "$BIN/mic-log"
  launch_agent "$BAR_LABEL" "$BAR_REBUILT" "$BIN/KokoroBar"
fi

say "done. Manual steps (shortcuts, microphone permission) are listed in $SRC_DIR/README.md"
