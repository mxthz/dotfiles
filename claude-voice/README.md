# claude-voice

Claude Code voice setup: replies are read aloud by Kokoro TTS when the `Voice` output style is active or the prompt was dictated, and selected text can be read from any app.

## Pieces
- `hooks/`: Stop hook `speak-reply.sh`, UserPromptSubmit hook `dictation-turn.sh`, and the player/queue scripts. Symlinked into `~/.claude-pro/hooks/`.
- `src/`: C sources for `tts-player` (gapless player, pausable), `tts-log` and `mic-log` (CoreAudio mic-event logger), plus `KokoroBar.swift` (menu bar app). Symlinked next to the binaries in `~/.claude-pro/tts/bin/` and built there with clang / swiftc (build to a temp file, then `mv`).
- `output-styles/Voice.md`: the `Voice` output style, symlinked into `~/.claude-pro/output-styles/` and, if present, `~/.claude/output-styles/`.
- `settings-hooks.json`: only the two hook entries, merged with `jq` (idempotent) into `settings.json` of `~/.claude-pro` and, if it exists, `~/.claude`. A `settings.json.bak-claude-voice` is kept the first time a file changes.
- `services/`: Automator Services (copied, not linked: Services discovery through symlinked bundles is not something to rely on, and the workflows use `$HOME`) "Speak with Kokoro" and "Stop Kokoro" (copied to `~/Library/Services`, then `pbs -update`).
- `launchagent/`: templates of the `com.mxthz.claude-mic-log` LaunchAgent (runs `mic-log`) and the `com.mxthz.claude-kokoro-bar` LaunchAgent (runs `KokoroBar`); `@HOME@` is filled in at install time, so they are generated, not linked.

The repo is the source of truth for the symlinked files: edit them here. The install only replaces an existing real file with a link when it is byte-identical to the repo copy (otherwise it skips and says so), and never re-points a symlink that does not already point into this repo. The scripts do not resolve symlinks (`$0` stays the link path), so assets and state always live in `~/.claude-pro` (derived from their own location; both profiles' hook entries point at `~/.claude-pro/hooks/`).

## Install
```sh
brew bundle --file=~/.Brewfile   # cmake, opus, pkgconf, rustup, jq needed
./claude-voice/install.sh        # also run by the top-level install.sh (skip with SKIP_CLAUDE_VOICE=1)
```
Steps: copy hooks, build the C binaries and the KokoroBar app (needs clang and swiftc), download the two Kokoro model files from the kokoro-onnx `model-files-v1.0` release, clone Kokoros at the pinned commit, `cargo build --release`, install `koko` and copy `espeak-ng-data` out of the build output before the build dir is deleted (falls back to the calibre copy), install the output style, merge the hook entries, install the Services, bootstrap the LaunchAgents (mic-log, KokoroBar). Re-running only does what is missing or changed. `CLAUDE_VOICE_FORCE=1` rebuilds koko and re-downloads the models; `CLAUDE_VOICE_SKIP_NET=1`, `CLAUDE_VOICE_SKIP_LAUNCHD=1` and `CLAUDE_VOICE_SKIP_SERVICES=1` skip those steps.

Not stored in the repo: model files, `espeak-ng-data`, the Kokoros clone, binaries, logs, `tts-history`, `tts-queue`, `tts-voice-turn`. Voice selection: see Voices and French auto-switch below.

## Voices and French auto-switch
- Default voice `am_eric` (set in `hooks/tts-start.sh`). Optional `~/.claude-pro/tts-voice` (one line, e.g. `bm_george`) pins another Kokoro voice. `bf_*` / `bm_*` voices use koko lang `en-gb`, `ff_*` use `fr`, everything else `en-us`.
- `hooks/tts-play.sh`, which every path goes through (Stop hook, Speak with Kokoro, replay, Recent), scores the whole reply once, so the voice never changes mid-reply: common French function words (le, la, les, des, une, est, et, je, vous, nous, pour, avec, dans, pas, que, qui, sur, ce, cette, c'est, ...) plus accented words (é è ê à ç ù ...) against common English function words. French wins when the score is at least 4 and at least 3 times the English count, or when the English count is 0 and the score is at least 2 (short replies like "C'est fait."); otherwise (English, mixed) the configured voice is used. Accents are counted per accented word, at most 2 in total, and both `'` and `’` apostrophes are handled (un, il, elle, en, a, plus, fait, tout, j'ai, c'est, ...).
- French replies use `ff_siwis` with koko lang `fr` (never `fr-fr`: it produces silence). Optional `~/.claude-pro/tts-voice-fr` (one line) or `TTS_FR_VOICE` picks another French voice.
- Each reply logs `voice=... lang=... detect=fr|other fr=<score> en=<score>` in `tts/playback.log`.
- Sentence splitting runs under `LC_ALL=C`, so awk splits on bytes regardless of the user's locale.

## Manual steps
1. System Settings > Keyboard > Keyboard Shortcuts > Services > Text: set a shortcut for "Speak with Kokoro" (currently Ctrl+Opt+Cmd+R; it is stored in the `pbs` defaults, `NSServicesStatus`, key `@~^r`). "Stop Kokoro" has no shortcut on the original machine; Ctrl+Opt+Cmd+S is a free choice. Log out and in if the Services do not appear.
2. Give your terminal microphone access (System Settings > Privacy & Security > Microphone) so voice dictation works. `mic-log` itself needs no permission.
3. Select the output style with `/output-style Voice` (or `"outputStyle": "Voice"` in settings) for always-spoken replies; dictated prompts are spoken without it.

## Playback control and menu bar app
`hooks/tts-control.sh status|pause|resume|toggle|stop|replay [id|n]|list` (also usable by hand, e.g. from a shortcut):
- `status` prints `idle`, `playing` or `paused`; idle means no live ticket in `~/.claude-pro/tts-queue/`.
- `pause` / `resume` send SIGUSR1 / SIGUSR2 to the `tts-player` of the reply at the head of the queue (its pid is in `tts-work.*/player.pid`). The player pauses its AudioQueue (audio already buffered goes silent at once) and logs `paused` / `resumed`; feeding continues while paused and nothing is dropped. Pause needs `tts-player`: with the afplay fallback it fails (exit 1).
- Paused state is the file `tts-queue/paused`, and it covers the whole queue: a reply queued behind the paused one starts paused (`tts-player -p <flag file>`: the player checks the file once it has blocked SIGUSR1/2, so a signal sent before that point is covered) when its turn comes, and stays so until `resume`. `stop` (stop-speech.sh, so also the mic watcher and the Stop Kokoro service) deletes the file; `tts-start.sh` also deletes a leftover one when the queue is empty.
- `pause` runs under the queue lock (the same one `tts-start.sh` takes) so it cannot interleave with the flag cleanup there; `resume` removes the flag and signals whenever a reply is queued (the player ignores a resume when not paused).
- Mic watcher: when the dictation guard (`mic-running`) fires while the pause flag exists, it does NOT run `stop-speech.sh`, so dictating while paused keeps the paused replies. While not paused it still stops everything.
- `toggle`: paused to resume, playing to pause, idle to replay. `stop` stops everything. `replay` stops current speech, then speaks the newest `tts-history` entry again, or the one given as a 10-digit id or an index (1 = newest).
- `list` prints the history newest first, tab separated: id, `HH:MM`, label (`project — prompt`, `project — agent report: description`, or the first words for an entry without sidecar), first 200 chars of the reply.
- Recent-list context: the Claude Code hook input has `session_id`, `transcript_path`, `cwd`, `prompt` but no session title. `dictation-turn.sh` writes `tts-voice-turn/<sid>.ctx` (project = basename of `cwd`, prompt without markers, 120 chars, last known title) for real user prompts, and `<sid>.agent` (time, task summary) for agent/task hand-backs. `speak-reply.sh` writes `tts-history/NNNNNNNNNN.json` (time, project, title read from the transcript's `ai-title` line, prompt, `kind` reply|agent, agent) next to each `.txt`; `kind` is `agent` when `<sid>.agent` is newer than `<sid>.last`. Sidecars are pruned with their `.txt`.

`KokoroBar` (`src/KokoroBar.swift`, run by the `com.mxthz.claude-kokoro-bar` LaunchAgent) is a status item: speaker (idle), speaker.wave.2 (playing), pause.circle (paused), template images. Menu: a state line, Pause / Resume (Replay last when idle), Recent (submenu filled from a cache that a background queue refreshes at startup and whenever `~/.claude-pro/tts-history` changes; up to 10 entries `HH:MM · project — prompt`, tooltip = start of the reply, click replays it), Stop (enabled when not idle), Quit. Option-click on the icon stops. It runs `tts-control.sh` for everything, watches `tts-queue/` and `tts-history/` with DispatchSources (re-armed after a delete or rename, retrying while the directory is missing), and polls every 3 s only while a reply is queued, so idle costs no CPU.
- Quit: the menu item. The agent restarts only after a crash (`KeepAlive` on unsuccessful exit), so a Quit stays quit until the next login or `launchctl kickstart gui/$(id -u)/com.mxthz.claude-kokoro-bar`.
- Disable for good: `launchctl bootout gui/$(id -u)/com.mxthz.claude-kokoro-bar && rm ~/Library/LaunchAgents/com.mxthz.claude-kokoro-bar.plist` (a later `install.sh` run installs it again).

## Per-message reply mode
- A prompt ENDING with `/text`, or with "reply in text", "respond in text" or "answer in text" (an optional "please" is allowed), gets a written, silent reply even if it was dictated.
- A prompt ENDING with `/voice`, or with "reply in voice", "reply out loud" or "read it aloud", gets a spoken reply even if it was typed.
- Markers only count at the very end of the message. The last marker wins.
- The phrase lists live in the `TEXT_PHRASES` / `VOICE_PHRASES` variables at the top of `hooks/dictation-turn.sh`.

## Known gaps
- `mic-running` (stops speech as soon as the mic starts recording; `tts-play.sh` runs `mic-running --watch` and treats exit 0 as "input started", rc 2 as helper failure) is a binary whose source was lost. It is not installed; the scripts skip it when absent. To restore, reimplement it with CoreAudio (`kAudioDevicePropertyDeviceIsRunningSomewhere` on the default input device).
- The model download URLs follow the kokoro-onnx release layout; the int8 file name is not documented in Kokoros, so check it on a first install. The script warns on a sha256 mismatch.
- The `espeak-ng-data` location inside the cargo build output is found by search and was not verified by a real build here.

## Uninstall
```sh
launchctl bootout gui/$(id -u)/com.mxthz.claude-mic-log
rm ~/Library/LaunchAgents/com.mxthz.claude-mic-log.plist
launchctl bootout gui/$(id -u)/com.mxthz.claude-kokoro-bar
rm ~/Library/LaunchAgents/com.mxthz.claude-kokoro-bar.plist
rm -rf ~/Library/Services/{"Speak with Kokoro","Stop Kokoro"}.workflow && /System/Library/CoreServices/pbs -update
rm -rf ~/.claude-pro/tts ~/.claude-pro/hooks/{speak-reply,dictation-turn,tts-start,tts-play,stop-speech,speak-text}.sh \
  ~/.claude-pro/hooks/tts-{queue.sh,control.sh,trim.py,join.py} ~/.claude-pro/tts-{history,queue,voice-turn} ~/.claude-pro/tts-say.pid
rm -f ~/.claude-pro/output-styles/Voice.md ~/.claude/output-styles/Voice.md
```
Then delete the `speak-reply.sh` and `dictation-turn.sh` entries from the `hooks` of each `settings.json` (or restore `settings.json.bak-claude-voice`).
