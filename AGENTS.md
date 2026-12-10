# AGENTS.md

Personal macOS dotfiles. The GitHub remote (`github`) is a public mirror, so everything committed is public.

## Public-repo rules
- Never add secrets, tokens, API keys, emails, internal hostnames or URLs, or work-specific paths or project names.
- Use `$HOME`, never `/Users/<name>`.
- `.gitconfig.local` (identities, per-project includes) is gitignored and not tracked; `install.sh` symlinks it into `$HOME` if it exists. Keep personal data there, not in `.gitconfig`. Same for `nvim/lua/secrets.lua` (ignored).
- Before adding a file, grep it for the items above.

## Layout (as `install.sh` installs it)
- `install.sh`: bootstrap script, see below.
- `.Brewfile`: symlinked to `~/.Brewfile`, applied with `brew bundle`.
- `.gitconfig`, `.tmux.conf`, `.zshrc`: symlinked to `$HOME`.
- `.gitconfig.local`: symlinked to `~/.gitconfig.local` (ignored by git).
- `nvim/`: symlinked to `~/.config/nvim`.
- `ghostty/config`: symlinked to `~/.config/ghostty/config`.
- `pretty.zsh-theme`: symlinked into `~/.oh-my-zsh/custom/themes/`.
- `shell_scripts/`: not linked; `.zshrc` adds the directory to `PATH`.
- `claude-voice/`: Claude Code voice setup, installed by its own `install.sh` (called from the top-level one).
- `.luarc.json`, `homebrew.mxcl.ollama.plist`: not installed by `install.sh`.

## install.sh
- `link SRC DEST` creates parent dirs, skips a DEST that exists and is not a symlink, otherwise `ln -sfn`.
- Then: oh-my-zsh (curl installer), tmux TPM clone, `brew bundle`, `claude-voice/install.sh`, TPM plugin install (this step kills the tmux server).
- Keep it idempotent and safe to re-run: guard every step with an existence check, never overwrite real files.
- Opt-out: `SKIP_CLAUDE_VOICE=1`. A failure of the voice step only prints a message.

## claude-voice/
Kokoro text-to-speech for Claude Code: a Stop hook reads replies aloud (Voice output style, dictated prompt, or a reply the model marked as spoken on request), a UserPromptSubmit hook detects dictation and injects the reply-mode context, two macOS Services read a selection or stop speech. `README.md` has the details and manual steps.
- Repo is the source of truth. `install.sh` there symlinks per file: `hooks/*` into `~/.claude-pro/hooks/`, `src/*.c` (and `src/KokoroBar.swift`) next to the binaries in `~/.claude-pro/tts/bin/`, `output-styles/Voice.md` into `~/.claude-pro` and `~/.claude` output-styles.
- It replaces a real file with a link only if byte-identical to the repo copy, and never re-points a symlink that does not already point into the repo.
- Copied or generated instead of linked: the two `.workflow` Services and the LaunchAgent plists (generated from `launchagent/*.template`, `@HOME@` filled in).
- `settings.json` files stay real files; `settings-hooks.json` is merged in with jq (idempotent, backup `settings.json.bak-claude-voice`).
- Playback control: `hooks/tts-control.sh` (status/pause/resume/toggle/stop/replay; pause = SIGUSR1/2 to `tts-player`, flag file `tts-queue/paused` keeps the whole queue paused; the mic hold uses its own flag `tts-queue/mic-held`) and the `src/KokoroBar.swift` menu bar app (LaunchAgent `com.mxthz.claude-kokoro-bar`) drive it; see README.
- Local only, never in git: built binaries, model files, `espeak-ng-data`, the Kokoros clone, logs, `tts-history`, `tts-queue`, `tts-voice-turn`.
- Hooks derive their state dir from `$0` (`~/.claude-pro`); they do not resolve symlinks. Keep it that way.
- Edit hook scripts atomically: write a temp copy, then `mv` it over. Never edit in place: `sh` reads running scripts incrementally, and editing through a symlink in place has the same effect on a reply that is playing. In the repo, write to a temp file in the same directory and `mv`.
- Tests must be silent and must not touch live speech: `TTS_PLAYER_VOL=0.0001`, scratch `TTS_DIR`, `TTS_PLAYBACK_LOG`, `TTS_HISTORY_DIR`, `TTS_FLAG_DIR`, `TTS_USER_SETTINGS`, `TTS_MIC_EVENTS`. The queue (`~/.claude-pro/tts-queue`) is not overridable and is shared with live playback, and `stop-speech.sh` stops all of it, so do not run it while a real reply may be speaking. `tts-control.sh` pause/resume/stop and the pause flag (`tts-queue/paused`) are live state too: tests must not touch them. A ticketed `tts-play.sh` test starts paused while the user has paused live playback.
- Mic hold (README "Mic hold"): `tts-play.sh` runs `src/mic-watch` per reply and keeps the flag `tts-queue/mic-held` (and `mic-override` after a manual resume) under the queue lock, separate from `tts-queue/paused`. A reply that is audible when the mic becomes busy (`tts-player -s` created `tts-work.*/started`) is cut: its own process group gets TERM (`end reason=mic-cut`); one that has not played yet is held. Those flags are live state too: tests use a fake `TTS_MIC_WATCH_BIN` and must not create them in the live queue. The old `mic-running` helper (source lost) is no longer used.

## Verifying changes
- `sh -n` on POSIX scripts, `bash -n install.sh claude-voice/install.sh`.
- `swiftc -typecheck claude-voice/src/KokoroBar.swift`. KokoroBar is built to a `.new` file, signed with `codesign -f -s - -i com.mxthz.KokoroBar` (default cdhash requirement, do not add `-r=`) and then moved over the binary; `claude-voice/install.sh` does this. Every rebuild drops the Accessibility grant: remove and re-add `~/.claude-pro/tts/bin/KokoroBar` in System Settings. Build C sources with `clang -Wall -Wextra -O2` (no warnings).
- `plutil -lint` on plists and workflow files; `jq . claude-voice/settings-hooks.json`.
- `sh claude-voice/tests/lexicon.sh` after changing `tts-lexicon.pl` or the sentence-splitting input in `tts-play.sh`.
- `sh claude-voice/tests/reply-mode.sh` (and with `HOOK_SH=dash`) after changing the trailing /text and /voice markers, the injected context in `dictation-turn.sh` or the mode and text handling in `speak-reply.sh` (silent, scratch state only; `speak-reply.sh` runs from a scratch copy with recording `tts-start.sh` and `tts-log` stubs).
- Dry-run the installer in a scratch HOME, never against the live one:
  `HOME=$(mktemp -d) CLAUDE_VOICE_SKIP_NET=1 CLAUDE_VOICE_SKIP_LAUNCHD=1 CLAUDE_VOICE_SKIP_SERVICES=1 bash claude-voice/install.sh`, run it twice and check the second run changes nothing.
- Other claude-voice opt-outs: `CLAUDE_VOICE_FORCE=1` rebuilds koko and re-downloads models.

## Git
- Do not commit or push unless the user asks.
- Remotes in `.git/config`: `origin` is a self-hosted remote and the tracking remote of `main`; `github` is the public mirror and its `pushurl` is set to a `DISABLED-...` placeholder, so pushes to it fail. Push to `origin` only.
- The working tree may hold unrelated uncommitted changes of the user; leave them alone.
