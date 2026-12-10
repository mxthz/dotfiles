#!/bin/sh
# UserPromptSubmit hook: when the prompt was dictated (mic recorded just before submit), flag the turn so
# speak-reply.sh reads the reply aloud, and inject the spoken-style instructions; the flag lasts until the next typed prompt.
# The model decides the rest: a dictated turn's context tells it to start a reply the user asked to read (not hear) with an
# invisible U+2063, a typed turn's context to start a reply the user asked to hear with U+2064; speak-reply.sh acts on them.
# Never blocks, always exits 0; prints JSON additionalContext except for agent/task turns and forced-text prompts.

# Dictated = THIS session's claude process (or a descendant) recorded from the mic (mic-log's event log) after this
# session's previous prompt was submitted. Overrides for tests: TTS_MIC_EVENTS (event log), TTS_NOW (epoch s),
# TTS_PS_FILE (synthetic `ps -axo pid=,ppid=,command=` output), TTS_SELF_PID (pid to start the parent walk from).
DICTATION_MAX_AGE_S=${DICTATION_MAX_AGE_S:-600}     # look-back cap, also used when the session has no previous submit

# Per-message overrides: a prompt ENDING with /text or /voice (after trailing whitespace and . ! , ? ; : are trimmed) forces
# the reply mode whatever the mic did; the last one wins. Requests in words ("read it aloud", "par écrit") are left to the
# model, since a phrase list cannot tell "reply in text" from "why is there no way to reply in text".
# A /voice at the START of a message is Claude Code's own /voice command and never reaches this hook as a prompt, so only
# end-of-message markers are handled.
# MARKERS strips every trailing marker (Recent context); the last one is $1. Only a marker at the start or after whitespace
# counts, so a path ("open ~/voice", "src/text") is no marker.
MARKERS='(?:(?<!\S)\/(text|voice)[\s.!,?;:]*)+\z'

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
CFG=$(dirname "$SCRIPT_DIR")
EVENTS=${TTS_MIC_EVENTS:-$CFG/tts/mic-events.log}
FLAGS=${TTS_FLAG_DIR:-$CFG/tts-voice-turn}
DLOG=${TTS_DICTATION_LOG:-$CFG/tts/dictation-turn.log}

INPUT=$(cat)
SID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null | tr -cd 'A-Za-z0-9_-')
[ -n "$SID" ] || exit 0

NOW=${TTS_NOW:-$(date +%s)}

# Turns Claude Code starts itself (agent hand-back, task notification) arrive as UserPromptSubmit too; the input has no
# origin field, so match their markers at the start of the prompt, after any leading <system-reminder> blocks and
# whitespace Claude Code may put in front. A user message that merely mentions them mid-text is not matched.
# Such turns leave the voice flag and the last-submit time untouched.
PROMPT=$(printf '%s' "$INPUT" | jq -r '.prompt // empty' 2>/dev/null)
PROMPT=$(printf '%s' "$PROMPT" | perl -0777 -pe 's/\A(?:\s+|<system-reminder>.*?<\/system-reminder>)+//s' 2>/dev/null)
case "$PROMPT" in
  "Another Claude session sent a message:"*"<agent-message from="*|"<task-notification>"*|"[SYSTEM NOTIFICATION - NOT USER INPUT]"*|"<agent-message from="*)
    if [ -w "$(dirname "$DLOG")" ]; then
      printf '%s sid=%s claude=- since=- match=skip-nonuser\n' "$NOW" "$SID" >> "$DLOG" 2>/dev/null
    fi
    # speak-reply.sh compares this time with .last to label the history entry as an agent report; the description is
    # the <summary> of a task notification, when there is one.
    if mkdir -p "$FLAGS" 2>/dev/null; then
      ADESC=$(printf '%s' "$PROMPT" | perl -0777 -e 'my $t = <STDIN>; print $1 =~ s/\s+/ /gr =~ s/^ | $//gr if $t =~ m{<summary>(.*?)</summary>}s' 2>/dev/null | cut -c1-100)
      printf '%s\t%s\n' "$NOW" "$ADESC" > "$FLAGS/$SID.agent.$$" 2>/dev/null && mv "$FLAGS/$SID.agent.$$" "$FLAGS/$SID.agent" 2>/dev/null
    fi
    exit 0 ;;
esac

# Diagnostic: a marker deeper in the prompt that did not match means the prefix handling missed a form; keep a short sample.
case "$PROMPT" in
  *"<agent-message from="*|*"<task-notification>"*)
    if [ -w "$(dirname "$DLOG")" ]; then
      printf '%s sid=%s match=marker-not-at-start pfx=%s\n' "$NOW" "$SID" "$(printf '%s' "$PROMPT" | head -c 100 | tr '\n' ' ')" >> "$DLOG" 2>/dev/null
    fi ;;
esac

LASTF="$FLAGS/$SID.last"
LAST=0
[ -r "$LASTF" ] && read -r LAST < "$LASTF"
case "$LAST" in *[!0-9]*|'') LAST=0 ;; esac
SINCE=$(( NOW - DICTATION_MAX_AGE_S ))
[ "$LAST" -gt "$SINCE" ] && SINCE=$LAST
mkdir -p "$FLAGS" 2>/dev/null && printf '%s\n' "$NOW" > "$LASTF.$$" && mv "$LASTF.$$" "$LASTF"

# Context for the "Recent" menu: speak-reply.sh copies it into the history sidecar. Prompt without the reply-mode markers,
# one line, 120 chars; best effort only.
CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
# The hook input has no session title (Claude Code logs it in the transcript, which is too slow to scan here): carry over the
# one from the previous context file; speak-reply.sh refreshes it from the transcript when it writes the history sidecar.
TITLE=
[ -r "$FLAGS/$SID.ctx" ] && TITLE=$(jq -r '.title // ""' "$FLAGS/$SID.ctx" 2>/dev/null)
CTX=$(printf '%s' "$PROMPT" | RE=$MARKERS perl -0777 -MEncode -e '
  my $t = decode("UTF-8", scalar(<STDIN>) // "");
  $t =~ s/[\s.!,?;:]+\z//; $t =~ s/$ENV{RE}//i; $t =~ s/[\s.!,?;:]+\z//;
  $t =~ s/\s+/ /g; $t =~ s/^ //;
  binmode STDOUT, ":utf8"; print substr($t, 0, 120);' 2>/dev/null)
jq -n -c --arg prompt "$CTX" --arg project "${CWD%/}" --arg title "$TITLE" --argjson now "$NOW" \
  '{time: $now, project: ($project | split("/") | last // ""), title: $title, prompt: $prompt}' > "$FLAGS/$SID.ctx.$$" 2>/dev/null \
  && mv "$FLAGS/$SID.ctx.$$" "$FLAGS/$SID.ctx" 2>/dev/null || rm -f "$FLAGS/$SID.ctx.$$" 2>/dev/null

DICTATED=
MATCH=none
CPID=
# Forced mode (text|voice) from an end-of-prompt marker; skips mic detection.
FORCE=$(printf '%s' "$PROMPT" | RE=$MARKERS perl -0777 -ne 'print lc $1 if /$ENV{RE}/i' 2>/dev/null)
# Candidate start events since the previous submit; the parent walk only runs when there are any.
CAND=
[ -z "$FORCE" ] && [ -r "$EVENTS" ] && CAND=$(tail -n 400 "$EVENTS" | awk -v s="$SINCE" -v n="$NOW" '$2 == "start" && $1 / 1000 > s && $1 / 1000 <= n + 5')
if [ -n "$CAND" ]; then
  # Parent walk: claude process = first ancestor whose executable is named claude; ANC = its own ancestors (terminal etc).
  psinfo() { if [ -n "$TTS_PS_FILE" ]; then awk -v p="$1" '$1 == p { print $2, $3 }' "$TTS_PS_FILE"; else ps -o ppid=,command= -p "$1" 2>/dev/null; fi; }
  P=${TTS_SELF_PID:-$$}; ANC=,; i=0
  while [ "$P" -gt 1 ] 2>/dev/null && [ $i -lt 40 ]; do
    i=$((i + 1))
    set -- $(psinfo "$P")
    [ -n "$1" ] || break
    if [ -z "$CPID" ]; then
      case "${2##*/}" in claude) CPID=$P ;; esac
    else
      ANC="$ANC$P,"
    fi
    P=$1
  done
  if [ -n "$CPID" ]; then
    # exact pid or event ancestor chain hit = this session; an event pid that is an ancestor of claude with a ghostty
    # bundle = terminal-level attribution (fallback, other tabs of the same terminal could match too).
    MATCH=$(printf '%s\n' "$CAND" | awk -v cp="$CPID" -v anc="$ANC" '
      { if ($3 == cp || index("," $5 ",", "," cp ",")) { print "pid"; found = 1; exit }
        if (index(anc, "," $3 ",") && tolower($4) ~ /ghostty/) term = 1 }
      END { if (!found) print (term ? "terminal" : "none") }')
    [ "$MATCH" = none ] || DICTATED=1
  fi
fi

case "$FORCE" in
  text) MATCH=forced-text; DICTATED= ;;
  voice) MATCH=forced-voice; DICTATED=1 ;;
esac

if [ -w "$(dirname "$DLOG")" ]; then
  [ -f "$DLOG" ] && [ "$(wc -c < "$DLOG")" -gt 65536 ] && mv "$DLOG" "$DLOG.1"
  printf '%s sid=%s claude=%s since=%s match=%s\n' "$NOW" "$SID" "${CPID:--}" "$SINCE" "$MATCH" >> "$DLOG" 2>/dev/null
fi

# U+2063 / U+2064 as octal UTF-8 bytes: typed literally they would be invisible in this file. The model copies them from the
# bracketed sample; speak-reply.sh matches the same bytes.
MTEXT=$(printf '\342\201\243'); MVOICE=$(printf '\342\201\244')
if [ -z "$DICTATED" ]; then
  rm -f "$FLAGS/$SID" 2>/dev/null
  [ "$FORCE" = text ] && exit 0
  C="Only if this message explicitly asks, in any language, to hear the reply (\"read it aloud\", \"say it out loud\", \"read it to me\", \"dis-le à voix haute\"): make the invisible character U+2064 (between these brackets: [$MVOICE]) the first character of your final message this turn (the text after your last tool call), without the brackets, and write that message as one to four short spoken sentences of plain text without markdown. Otherwise ignore this note; it applies to this message only."
  jq -n -c --arg c "$C" '{hookSpecificOutput:{hookEventName:"UserPromptSubmit",additionalContext:$c}}' 2>/dev/null
  exit 0
fi

mkdir -p "$FLAGS" 2>/dev/null && : > "$FLAGS/$SID"

# A trailing /voice already settled the mode, so only an undecided dictated prompt may turn into a text reply.
if [ "$FORCE" = voice ]; then
  HEAD='This prompt ends with /voice, a mode marker that is not part of the request: your reply will be read aloud by a text-to-speech voice, so write the way you would speak to a colleague and follow the rules below.'
else
  HEAD="This prompt was dictated by voice. First decide the reply mode. If the user asks, in any wording or language, for a written reply or for the reply not to be read aloud (\"in writing\", \"as text\", \"I'd rather read it\", \"don't read it out\", \"par écrit\", \"ne la lis pas\"), write a normal reply with your usual formatting and make the invisible character U+2063 (between these brackets: [$MTEXT]) the first character of your final message this turn (the text after your last tool call), without the brackets: that marker keeps it from being spoken. Otherwise your reply will be read aloud by a text-to-speech voice, so write the way you would speak to a colleague and follow the rules below."
fi
jq -n --arg h "$HEAD" --arg r '- Answer in one to four short sentences unless the user explicitly asks for more detail.
- Plain text only. No markdown, no headings, no bold or italics, no code blocks, no tables, no bullet or numbered lists, no emojis, no links.
- If you need to list things, put them in a flowing sentence ("first, then, finally").
- Never read out file paths, commands, hashes, or code character by character. Refer to files by their plain name ("the settings file", "the user service") and describe what code does in words.
- When you changed code, say what changed and why in words, and mention whether tests or the build passed.
- Lead with the result. Skip preambles, recaps, and sign-offs.
- If something failed or you need a decision, say so clearly and briefly.
- Write numbers with digits (85 tests, AP-1250, version 2.3); the voice reads them correctly. Spell out only symbols that would read badly.
- Keep doing the engineering work as thoroughly as usual; only the final reply is short.' '{hookSpecificOutput:{hookEventName:"UserPromptSubmit",additionalContext:($h + " The mode applies to every reply until the next message from the user, including replies to agent or task notifications.\n\n" + $r)}}' 2>/dev/null
exit 0
