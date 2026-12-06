---
name: annotate-t3
description: Handle in-app iOS visual feedback bundles delivered by AnnotateKit (`annotate t3`) into T3 Code threads, and report live per-pin progress back to the iOS device pill and badges.
---

# AnnotateKit × T3 Code Workflow

When a user sends visual feedback from the running iOS app via AnnotateKit, `annotate t3` delivers a session bundle from `.annotate/sessions/<session-id>/` directly into T3 Code.

## Handling an incoming annotation session

1. **Inspect the visuals first.** Use `read_file` on every annotated screenshot (`screens/<n>-annotated.png`), per-pin crop (`crops/<pin>.png`), and attached photo (`attachments/<pin>-<k>.jpg`) cited in the prompt.
   - Coordinates are iOS points, origin top-left; screen PNGs are 1x (`pixel = point`).
   - Arrows include exact start → end screen coordinates and deltas (`Δx, Δy`).
   - Notes marked as voice-dictated may contain minor speech-to-text homophones; interpret them in the context of the screenshot and codebase.
2. **Keep the iOS app updated live while you work.** Run the `annotate` CLI (installed on `PATH` at `~/.local/bin/annotate`):
   - Starting a pin:
     ```sh
     annotate ack <session-id> <pin>
     ```
   - Finishing a pin:
     ```sh
     annotate resolve <session-id> <pin> "one-line summary of what changed"
     ```
   - Declining a pin:
     ```sh
     annotate dismiss <session-id> <pin> "why this wasn't changed"
     ```
   - Asking the user a clarifying question right on their iPhone/Simulator (blocks for their reply):
     ```sh
     annotate ask <session-id> <pin> "Should this match the card width?"
     ```
   - Updating session-level progress (e.g. before rebuilding/reinstalling):
     ```sh
     annotate status <session-id> working "Changes applied · Rebuilding"
     ```
   - Completing the session:
     ```sh
     annotate status <session-id> done "Updated rack sizing and button contrast"
     ```
3. **Starting the T3 bridge manually** (if not already running via T3 Code Project Scripts):
   ```sh
   annotate t3
   ```
   Optional flags: `--thread <id|auto|new>`, `--model <slug>`, `--provider <id>`, `--no-wait`.
