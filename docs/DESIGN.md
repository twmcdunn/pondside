# Pondside — design

Status (2026-10-28): the editing loop, multi-file scores, the interface,
speed, the timing and cue tooling, the CLI/MCP/socket, the Lexicon, and
graphic notation on a shared Scheme kit with the agent workflow around it
(§7–8) are built. §9 says what remains.

---

## 0. Principles

- **The `.ly` file is the only source of truth.** Every edit, from the
  score view, the Engraving Settings panel or an agent, is a minimal text
  edit to the user's files. The app keeps no score state anywhere else.
  The only exceptions are derived and disposable: a cache of the latest
  engraving (§8, render cache) and app preferences.
- **A project needs nothing outside its folder.** Everything a score
  includes lives in the project: generated files (`lexicon.ily`, with the
  graphics and collections kits and every Lexicon entry it uses written
  into it; `front-matter.ily`; the patch's `dependencies/`) are copies,
  never `\include`s or loads of files in the app bundle, the user's
  library or Application Support. Take the folder out of Pondside and it
  still engraves and plays. Pondside rewrites those copies (on open, and
  whenever it writes them), so a newer kit reaches the project only then.
- **LilyPond decides.** Timing, links and diagnostics come from LilyPond
  itself (listeners compiled into the engraving), not from re-implementing
  its semantics. Pondside's own models (the CST, the lens) are checked
  against it.
- **All UI is instant.** A control, key or click shows its result in the
  same frame; nothing the user touches waits on LilyPond, the disk, a
  whole-project check or a parse of every file. Slow work runs off the
  main thread or after the frame that shows the change, and the UI shows
  the expected outcome optimistically: the toggle flips, the edit lands,
  the progress indicator stops the moment its outcome is known. When the
  slow work then disagrees, Pondside takes the change back with passive
  red feedback (an edit-rejection notice), not a dialog. A wait the user
  must see (an engraving, a probe still running after the edit) is a
  status activity that starts animating only after 300 ms and stops as
  soon as nothing is pending. Per-interaction main-thread work is
  budgeted in milliseconds: measure it on a real score (release build)
  before assuming it is cheap. Examples (§10, Engraving Settings): meter
  changes verified by `MeterProbe`, settings toggles, system-break
  progress, the autosave contract audit.
- **Nothing on the way to a frame may hang the GUI.** Whatever runs
  between an interaction and the frame that shows it (opening a popover,
  panel or tab, drawing a view, laying out its text) does only what the
  view itself needs: reading the selection and copying what is on screen.
  Anything derived (an agent's context, a help text that names the cue and
  its time, a scan of the project's files, a parse, a disk read) is built
  from that snapshot off the main thread and fills in when it lands. Until
  then the view shows a placeholder that says what is coming ("finding its
  cue and time…"); it never waits for the real text. When the result
  arrives the view checks that the selection and score are still the ones
  it was built for, and drops it otherwise. Example: the lens's graphics
  and SuperCollider tabs open at once; their context (a fifth of a
  second or more on a large score) and the help text it refines come
  after, and the same background build is reused when the request is sent.
- **Portable core, disposable shell.** Everything below `PondsideUI` builds
  and tests on Linux. The AppKit front end is a client of the portable
  modules.
- **Pondside computes time; SuperCollider plays it.** Pondside derives cue
  timestamps from the score and writes them to files. It does not schedule,
  send OSC, or own a clock. The SuperCollider pane (M5) will host sclang
  the way the terminal pane hosts a shell — Pondside launches the
  interpreter but does not drive it. §3 has the details.
- **Open source, for research. Bundle what is small and tested; detect
  or download the rest.** Pondside is academic research software, released
  open source. The installer (`scripts/make-installer.sh`, Appendix A.17)
  bundles a pinned LilyPond and a static FluidSynth with a SoundFont, and
  downloads SuperCollider and MuseScore Studio from their projects only if
  the user ticks them. Tools the user already has are still detected at run
  time: PATH, then platform application directories, then an override in
  `pondside.toml`. When a tool is absent, the feature that needs it degrades
  gracefully: panes show an informative placeholder, CLI subcommands fail
  with an actionable error. Appendix A.16 has the detection rules for each
  tool.

---

## 1. Module structure

```
                 ┌────────────────────────── portable (Linux CI) ──────────────────────────┐
 PondsideCore    │  stdlib only, not even Foundation. Lossless CST and parser (Syntax/),    │
                 │  pitch/duration model (Music/), ScoreEditor, NoteInput, EngravingMap     │
                 │  (Editing/), the command catalog (Commands/), the Notation Lens's        │
                 │  MusicXML window (Lens/), engraving settings (Settings/).                │
 PondsideEngrave │  Toolchain detection, LilyPond driver and warm daemon, session settings  │
                 │  (point-and-click, fast SVG, timing listener), include graph, SVG →      │
                 │  EngravedPage (geometry, staves, links), diagnostics, watcher, mockup    │
                 │  render, render cache.                                                   │
 PondsideTiming  │  Pure functions: the timing dump → stepped tempo map → cue times         │
                 │  (CueSheet), .scd handler sync. Writes data; plays nothing.              │
 PondsideLexicon │  entry.toml (TOML subset), scopes and tiers, validation, \lexicon        │
                 │  expansion and checking, sound expressions, pondside.toml.               │
 PondsideBridge  │  MCP server (stdio) and the app's JSON-RPC socket. No OSC.               │
 PondsideCLI     │  `pondside`. Links only the modules above.                               │
                 └──────────────────────────────────────────────────────────────────────────┘
                 ─────────────────────────────────── seam ─────────────────────────────────────
 PondsideUI      AppKit (and SwiftUI for panels). Canvas, source panes, lens, palette, hints.
 PondsideApp     Executable target: `main.swift` → PondsideUI.
```

Enforcement:

- **Only on macOS:** `Package.swift` declares `PondsideUI`, `PondsideApp`
  and their packages (SwiftTerm, swift-sheet-music) only under
  `#if os(macOS)`.
- **Linux CI:** builds and tests every portable module, against LilyPond
  2.26.0 (2.24 is no longer supported).
- **`scripts/check-seam.sh`:** rejects Apple-only imports below the seam,
  and any Foundation import in Core.

Geometry, hit-testing and link lookup live in Engrave, not UI, so they are
tested on Linux. The UI turns paths into `CGPath` and draws them.

---

## 2. The concrete syntax tree

### Decision: a hand-written lossless parser, not tree-sitter

The CST is a pure-Swift recursive-descent parser
(`Sources/PondsideCore/Syntax`), not a tree-sitter grammar:

- **The hard part would be hand-written anyway.** LilyPond's tokenization
  depends on mode (`\lyricmode`, `\chordmode`, `\markup`, Scheme with
  embedded `#{ #}`), which tree-sitter can only express through a
  hand-written C external scanner.
- **The edit model needs semantics the parser computes for free.** Relative
  octaves, inherited durations, key and note-name language are all resolved
  *lexically* by LilyPond (verified, §6). One parser pass computes them
  exactly.
- **The seam stays clean.** No C target, and Core imports only the standard
  library.
- **Speed is not a reason.** A full re-parse of a large score is fast enough
  to run on every keystroke.

A tree-sitter grammar would still be useful for highlighting in *other*
editors. It would never be the source of truth for Pondside's edits.

### Design principle: structure without meaning

LilyPond can redefine arity and even lexing from Scheme at runtime, so the
parser:

1. **Never encodes arity.** `\foo a b c` is a command followed by a flat
   sequence of items. The CST is a token stream with bracket structure, not
   an AST.
2. **Models what is lexically fixed:** comments, strings, numbers,
   `\commands`, notes (pitch, octave marks, `!`/`?`, octave check),
   durations (dots, `*n/m`), chords, `<< >>`, `{ }`, post-events,
   assignments, property paths, context specs, and Scheme datums. Scheme is
   opaque except for its extent and any embedded music.
3. **Tracks modes** the way LilyPond's lexer does.
4. **Never fails.** Stray closers and unterminated blocks are recovered and
   reported in `SyntaxTree.issues`. Every byte belongs to exactly one leaf,
   so `tree.reconstructed == text` always holds.

The only built-in knowledge is in `KnownCommands`: which bare commands
attach as post-events, which take pitch arguments, and which switch modes.

### How edits use it

Edits never re-print the tree. `ScoreEditor` turns an intention into
`TextEdit`s (byte range → replacement) over the exact characters involved.
Two kinds of compensation keep *other* notes unchanged:

- **Octave marks:** in `\relative`, the marks of exactly the notes whose
  reference changed are rewritten. Raising `d` in `\relative c' { c d e f }`
  gives `c d' e, f`.
- **Inherited durations:** the old value is written on the first inheriting
  note. `{ c'4 d' e' }` → `{ c'4 d'8 e'4 }`.

### The round-trip proof

- **Property tests:** 1,000 random graphical edits per real score, each
  checked for:
  - locality;
  - semantics (every other note keeps its absolute pitch and duration);
  - losslessness;
  - reversibility (inverse edits restore the file byte for byte).
- **Corpus, in CI:** LilyPond's regression suite, snippets and init files
  (2,423 files, 40k edits). Every file is lossless; two exotic
  Scheme-generated files need syntax recovery.
- **Oracle:** an event listener compiled into LilyPond (`EventDump`)
  reports every note's pitch and duration. The model agrees with it on
  every note of every fixture, before and after random edits.

What the corpus taught the edit model:

- **Separators:** inserted and removed text must not fuse tokens.
- **Downstream bare durations:** are written out so they keep sounding the
  same pitch.
- **Chords repeated by `q`:** a chord a later `q` repeats is copied into it
  when the chord is deleted.
- **Refused edits:** edits that can't be meaning-preserving in writing are
  refused rather than guessed.

---

## 3. Time and sound: Pondside computes, SuperCollider plays

This boundary is settled. Pondside does not own a clock, and nothing passes
between Pondside and SuperCollider at run time: no OSC, no live link. The
patch is responsible for playing cues at the right times.

**What Pondside produces**

| Output | From |
|---|---|
| Cue timestamps | `pondside cues score.ly [--format json\|cues] [--rate 48000]` |
| Cue Inspector | the app's pane |
| Handler stubs | `pondside handlers score.ly --scd cues.scd` |
| Mockup | `pondside mockup` (also writes `score.cues` beside `score.wav`) |
| Patch | `score.scd`, started by the SuperCollider pane (`HandlerSync.patchStarter`) |
| Mix | `pondside mix`: the patch rendered offline in mockup mode, `score.mix.wav` (⌘⌥P) |
| Migration | `pondside patch --fix`, `patch_migrate`, the open-time dialog: a patch written elsewhere made into one; the rest for an agent (skill sc-patch-migration). Reference: docs/SUPERCOLLIDER.md |

- **Cue timestamps.** For each cue: measure:beat, the exact rational
  moment, seconds and samples at the project rate, a stable id, and a
  handler name. The `cues` format (`seconds<TAB>bar<TAB>cue N`) is
  byte-for-byte what the lilypond-supercollider loaders already read.
- **Handler stubs.** One stub per cue. Code inside a handler is never
  touched; orphaned handlers are commented out and restored if their cue
  returns.
- **Mockup.** A WAV rendered from LilyPond's own MIDI with MuseScore, or
  fluidsynth as a fallback. Every render is measured, and silence or a
  wrong rate is refused.

**How the times are derived.** Seconds are the MIDI's seconds. The mockup
is rendered from LilyPond's MIDI, which only knows tempo steps, so the
tempo map is stepped:

- a fermata, caesura or timed section is a hidden `\playTempo` step;
- a ritardando is a run of steps.

A model with ramps would disagree with the audio it is meant to sync. The
timing listener (`TimingDump`, injected with `-dinclude-settings` into
every canvas compile) writes the tempo, cue, mark, note and meter rows.
Note rows also carry the note's source `file line character`, which the
playback head uses to find the glyph on the page. `PondsideTiming` turns
the rows into `CueSheet`. Two different tempos on one moment produce a
warning (the "never put a `\playTempo` where a printed `\tempo` is" rule).

The skills Pondside serves describe these outputs and tell agents not to
build a second timing pipeline; docs/API.md ("Skills and the files Pondside
writes") has the contract.

**On the SuperCollider side.** The patch reads the cue file and schedules
everything on its own clock. `sc/Pondside` is an optional SuperCollider
quark that does this:

- it reads the cue file;
- it plays the mockup and fires the handlers, all from one logical start
  time;
- it refuses to run at the wrong sample rate.

It is SuperCollider code running in sclang, not a connection to Pondside.

**cues.json**, as built (`CueSheet`):

```jsonc
{
  "schema": 1,
  "score": "piece.ly",
  "sampleRate": 48000,
  "tempo": [ { "moment": "0", "seconds": 0, "bpm": 72 } ],
  "cues": [
    { "id": "cue-12", "name": "12", "index": 11,
      "position": { "measure": 42, "beat": 1, "moment": "167/4" },
      "seconds": 133.333333, "samples": 6400000, "handler": "cue12",
      "source": { "file": "electronics.ly", "line": 212, "character": 14 } }
  ],
  "marks": [ { "text": "improv 1", "position": { … }, "seconds": 61.2 } ],
  "duration": 410.5,
  "warnings": []
}
```

Moments are canonical and seconds are derived; `samples` is what a patch
schedules against. Measure:beat is for humans: pickups and cadenzas make it
ambiguous, and `moment` is not.

**Known limits:**

- A file with several `\score` blocks restarts moments in each one.
- The quark and the mockup have not been tested against a real
  SuperCollider and MuseScore.

---

## 4. The Lexicon, as built

The Lexicon is Pondside's library of reusable notation with typed
parameters. Its first part is built (`PondsideLexicon`).

**Entries.** An entry is a folder `entries/<id>/` holding:

- `entry.toml`: id, version, gloss, tags, kind, params, an optional
  `[sound]`;
- `README.md`: when to use it, pitfalls;
- `impl.ily`: LilyPond/Scheme.

```toml
schema   = 1
id       = "air-tone"
version  = "1.0.0"
gloss    = "Air sound: diamond noteheads and a label; cues the patch's air noise"
tags     = ["extended", "winds", "air", "electronics"]
kind     = "texture"                # symbol | texture | pattern | gesture | layout | system
lilypond = ">=2.24"

[entry]
command   = "\\lexicon \"air-tone\" #'((amount . 0.7)) { d''2 e'' }"
attaches  = "span"                  # point | span | staff | system
music-arg = true

[params.amount]
type = "float"                      # float | int | bool | string | enum | duration | pitch | markup
default = 0.5
min = 0.0
max = 1.0
doc = "Air to tone: 0 is nearly all tone, 1 all air"

[sound]                             # optional: names a cue and the patch's parameters
synthdef = "airNoise"
cue      = "airTone"
params   = { amp = "0.05 + 0.4 * amount", dur = "spanDur", rate = "tempo / 60" }
emit     = "onset"
```

**Built**

- **Tiers.**
  - Tier 0: `index.json`, one line per entry (id, gloss, tags, param
    names; about 20 tokens).
  - Tier 1: `entry.toml` plus `README.md`.
  - Tier 2: `impl.ily`.

  Over MCP these are `lexicon://index`, `lexicon://entry/{id}` and
  `lexicon://impl/{id}`.
- **Scopes:** core (bundled) → user (`~/Library/Application
  Support/Pondside/Lexicon`, `$XDG_DATA_HOME` or `$PONDSIDE_LEXICON`) →
  project (`Lexicon/` beside the score). Later scopes win by id, and
  shadowed or broken entries are reported.
- **Validation:** reports every problem at once, so an agent can fix an
  entry in one pass.
- **Sound expressions:** `+ - * /`, parentheses, `min`/`max`. Names are
  checked against the params and `beatDur`/`spanDur`/`tempo`.
- **Invocation:**
  - `\lexicon "id" #'((param . value) …) music`, through a generated
    include (`pondside lexicon include score.ly`).
  - A `[sound]` entry puts a hidden `cue-label` at its start, so its cue
    reaches cues.json like any `\ecue`.
- **Static checking:** `pondside lexicon check` reports unknown entries
  (with near matches), unknown params and out-of-range values, by line.
- **Core entries:**
  - `air-tone`
  - `feathered-beam`
  - `niente-hairpin`
  - `proportional`
  - `senza-misura`
  - `timed-fermata`

**Built since** (2026-10-28):

- **Graphic entries** on the kit (§7): `grain-cloud`, `staff-ripple`, `wedge`,
  `swell-shape`, `scribble`, `arc`, `squiggle`, `pitch-band`,
  `aleatoric-box`. `kind = "graphic"`, `envelope` and `list` param types.
- **Drafts:** a fourth scope, `Lexicon/drafts/`, for entries an agent
  proposed. They are usable at once and accepted (`pondside lexicon promote`,
  or the Lexicon pane) or discarded by a person.
- **The Lexicon pane:** three tabs. Graphics: search, params, README, an
  engraved preview, accept or discard drafts, insert a graphic over the
  selection. SuperCollider: the SC Lexicon, read only (params, usage,
  README, `impl.scd`). Discoveries: the score's and the global discoveries
  (docs/API.md, "Discoveries"), edited per entry through the agents' own
  writer and watched so an agent's note appears at once. Help › Agent
  Discoveries opens that tab, or a window of the global file with no score
  open.
- **The version lock:** `pondside lexicon lock` writes a
  `%% pondside-lexicon-lock` comment block; `check` reports drift.
- **Sound params in cues.json:** the hidden cue event carries the entry, its
  length and its params; the dump passes them on; `CueSheet` evaluates the
  `[sound]` expressions with the cue's real `beatDur`, `spanDur` and `tempo`.
- **Checks and includes** cover every file of the score's include graph.

---

## 5. Engraving and speed

Instant editing is solved. What stands:

- **Warm daemon.** One long-lived `lilypond` process runs the per-file half
  of `lilypond-all` for each job. Nothing in LilyPond is patched.
  - Startup costs 2.9 s of a 3.3 s cold compile on a small score, so warm
    compiles are 10–20× faster.
  - It is robust: a stuck or dead job falls back to a cold compile, and the
    daemon restarts every 150 jobs. Export never uses it.
  - On 2.26, `include-settings` is append-only and the backend must be set
    at start; both are handled. CI now runs 2.26.0 only.
- **Fast SVG.** On large scores the SVG backend, not engraving, dominated:
  `output-svg.scm` searched the whole SVG font with a regular expression
  for every glyph. `SessionSettings.fastSVG` replaces that with a per-font
  table, taking 18.2 s to 5.0 s on a 12-page score. All pages are
  byte-identical, pinned by a test on each CI LilyPond. It checks its own
  answers and turns itself off on any difference.
- **Single-flight renders.** A new edit cancels the render in flight and
  advances a generation counter. Only the newest generation may publish
  pages.
- **The screen answers first.** Edits draw provisional marks at once: the
  real engraved notehead moved, a strike-through, or a duration badge.
- **The Notation Lens** (§8) shows the edited passage engraved instantly.
- **Render cache** (§8): a reopened score shows its last engraving
  immediately.
- **Page ranges** (2026-11-25, `PageRanges.swift`, `PageRangeSettings.swift`,
  `PageRangeEngraving.swift`). When a score's breaks are fixed
  (`% pondside-structure v1 breaks=1`), each page starts at a known moment,
  so a LilyPond run can typeset only some pages: `Score.skipTypesetting` is
  on elsewhere. LilyPond still interprets all the music, so bar numbers,
  clefs and the timing rows are the whole score's. Runs go to warm daemons
  of their own, up to six, and run at once.
  - **An edit re-engraves only from its page on.** The edited span lies
    between two linked positions in the pages showing; pages before the
    first of their pages are kept, their links moved to the new text
    (`LinkMover`). Music only reaches forward, so later pages are redone.
  - **Each run typesets more than it keeps.** It starts at a step on the
    page before, so what LilyPond does at its first typeset moment (a bar
    line, the tempo it hadn't seen) lands on a page thrown away. It ends at
    the next page's first moment, so the last system ends as in the whole
    score. It widens, by pages, until no spanner crosses either end. A
    spanner cut short draws wrongly, or makes the score's own Scheme fail.
    Pages before the first typeset one are replaced by blank pages, so
    page numbers and first-page rules hold. The cover, notes and legend
    (markups, book parts) are left out of runs that don't start at the
    beginning.
  - **The layout comes from the last full compile.** Every canvas compile
    logs each page's first moment (`page-post-process`, after page
    breaking) and every spanner's extent (`SessionSettings.layoutDump`).
  - **Checked twice.** Each run must report the pages starting where the
    layout says (an edit that moved a break fails this), or the score is
    compiled whole. When the score is left alone for two seconds, a full
    compile replaces the pages and compares them (`PageEquivalence`: same
    elements, any order, last digit aside). Two disagreements turn page
    ranges off for that score. Its warnings (range runs drop the ones
    skipping causes) and the render cache come back with it.
  - **Measured on `as-the-wind3`** (9 pages, 2.26.0, warm): full compile
    14.6 s. All pages by range: 9.3 s, because pages 1–5 share
    electronics graphics and go in one run, and page 6 alone takes ~8 s in
    the score's own graphics Scheme. An edit on page 9: 0.8–1.1 s. An edit
    on page 7: 1.1 s. Each warm range daemon holds ~250 MB, so they stop
    after three idle minutes.
  - **Why this is not the rejected tile renderer:** that one rebuilt
    systems and fitted them into the old page. Here LilyPond lays out
    whole pages itself, with breaks the score fixes, and every page is
    compared with a full compile.

Rejected along the way:

- **A per-system tile renderer:** it never fitted the old page reliably.
  Page ranges (above) replace it for fixed-break scores.
- **Memoizing the collections kit's callbacks** (2026-11-25): pages came
  out the same, but no faster on `as-the-wind3` once measured on a quiet
  machine (14.6 s both ways). Its layout time is in the score's own
  graphics Scheme, not in the kit.
- **`-dsvg-woff`:** it crashes on 2.24.3.
- **The brief's sub-100 ms *compiled* feedback:** impossible, since
  LilyPond breaks lines and pages globally. The perceived latency is met
  instead.

### Multi-file scores, the interface and the programmable surface

- **Multi-file scores.**
  - **The include graph:** `SourceGraph` resolves `\include`s from the
    includer's directory, then the root's, then `-I`. It parses each file in
    the language earlier includes left in effect, iterating to a fixed point.
  - **Per-file state:** every file has its own text, tree, undo stack,
    autosave, watcher, snapshot, diagnostics and links.
  - **Following clicks:** clicking a glyph from another file shows that
    file. Files with notes but no links are named in the status line.
  - **Known limit:** the default duration does not carry across
    `\include`.
- **The catalog** (`PondsideCore/Commands`) is the single list of commands.
  - **Readers:** menus, the palette, hints, the ⌥ reveal and the context
    overlay all read it.
  - **Leader:** Space in the score, ⌥Space anywhere. Groups: `f` file, `g`
    go, `a` add, `e` edit, `v` view, `p` pane, `w` workspace, `h` help.
  - **Audit:** `KeyboardAuditTests` fails if a command has no keys, or if
    chords collide or shadow each other.
  - **Remapping:** `keymap.txt`, ignored as a whole if it breaks the audit.
- **Panes** are frames and content is cargo: content is unique across
  panes, and cycling never changes geometry. The panes are score, source,
  compiler output, terminal (SwiftTerm, pinned 1.5.x; agents run here), Cue Inspector and Lexicon.
  Planned content shows a placeholder.
- **CLI:** `check`, `render`, `cues`, `timeline`, `handlers`, `mockup`,
  `lexicon …`, `links`, `doctor`, `watch`, `rpc`, `mcp`, `completion`.
- **MCP** (`pondside mcp`, stdio): tools `check`, `query`, `render`, `cues`,
  `lexicon_check`, and the graphic workflow of §8; the Lexicon tiers and the
  two skills are resources (the skills are prompts too).
- **JSON-RPC socket** for the running app:
  - methods: document state, selection, context, select, engrave, cues, open;
  - events: `score.changed`, `compile.finished`, `selection.changed`.
- **`pondside.toml`:** the LilyPond pin, sample rate, renderer, SoundFont
  and SuperCollider paths. docs/API.md documents all of it.

---

## 6. Facts established empirically (LilyPond 2.24.3, checked on 2.26 where noted)

Pinned in tests, so an upgrade that changes them fails loudly:

- **Point-and-click URIs** are `textedit://PATH:LINE:CHAR:COLUMN`:
  - `LINE` is 1-based.
  - `CHAR` is a 0-based offset in **Unicode scalars**: `{ c'4^"ééé" d'4 }`
    puts `d` at 12.
  - `COLUMN` is 1-based and tab-expanded.
- **Diagnostics** are `FILE:LINE:COLUMN: error: MSG`. `COLUMN` is a 1-based
  display column with tabs at 8.
- **Canvas SVG** uses `<path>`, `<rect ry>`, `<line>`, `<polygon>`,
  `<circle>`, `<ellipse>`, `<text><tspan>`. Colours are on `<g color>` with
  `fill="currentColor"`.
- **`\pointAndClickOff` in a user's file** (musicxml2ly writes it) is
  neutralized in canvas compiles. The session settings wrap `ly:set-option`
  and ignore any `'point-and-click` value but `#t`. Export passes
  `-dno-point-and-click` and scans its output for leaked paths.

Music semantics, measured with `EventDump` (`SemanticsTests`):

- **The `\relative` chain is lexical.** It runs across `<< >>` voices and
  `\repeat` alternatives. Chord members chain from one another, and the
  next event is relative to the chord's first note. Nested `\relative`,
  `\fixed` and `\absolute` are isolated.
- **`\transpose` pitch arguments** become the chain's reference; `\key`
  and `\transposition` arguments do not.
- **Octave checks** pin the pitch, and the chain continues from there.
- **`\relative` without a start pitch** reads as relative to the F below
  middle C.
- **The default duration is lexically global**, multipliers included.
  Tuplets scale the sounding length, not the inherited written value.
- **A bare duration repeats the previous pitch**, or the previous chord
  like `q`. A space between pitch and duration is allowed.

---

## 7. Graphic notation as Lexicon entries on a Scheme kit

Built as proposed below, with two departures found while building it:

- **Params are declared once**, in `entry.toml`; the kit merges the
  defaults. A second declaration in `\defineGraphic` would have had to be
  kept in step. Entries register with `(define-graphic! "id" (lambda (g p) …))`.
- **The invocation is a post-event on any event**, a skip or a note
  (`c''4\startGraphic …`), so a box can sit on the notes it boxes.

The kit is tested by rendering: every graphic entry across a line break,
twice (identical SVG), with its point-and-click link to the invocation.

### What graphic scores need

`Tests/Scores/large-graphic/graphics.ily` (1,700 lines, 129 definitions)
is the reference. Each graphic there:

- **is a spanner** from one moment to another on a staff;
- **is drawn at layout time**, in staff spaces, so it follows the music
  when spacing changes;
- **responds to the layout:** tongue rams sit on the real note columns,
  textures stay clear of the pitch collections, and staff lines turn into
  ripples;
- **survives line breaks**, as one piece per system;
- **is shaped by time:** envelopes (swells, densities, LFOs) driven by
  moments and by the cue times the score itself produces;
- **is reproducible** from fixed seeds.

Most of its 65 `ly:grob-*` calls are the same layout plumbing written again
for each graphic: which system, coordinates relative to a common
reference, other grobs' extents, broken spanner pieces, and note columns.
That plumbing is where the fragility lives, and it is the hard part for an
agent.

### Options considered

| | Raw Scheme per graphic | Python → data | Python → Scheme | **Kit + entries** |
|---|---|---|---|---|
| Sees the layout (columns, other grobs, systems) | yes | no | partly | **yes** |
| Follows respacing | yes | roughly | yes | **yes** |
| Languages, build steps | 1, none | 2, generate | 2, generate | **1, none** |
| What an author writes | everything | shapes | everything, twice | **shapes** |
| Reuse | copy-paste | classes | poor | **entries with typed params** |
| Compiles without Pondside | yes | yes | yes | **yes** |

**Python is out as the drawing language.** LilyPond's horizontal spacing
is not proportional to time (unless proportional notation is on), so a
drawing computed beforehand puts notes and cues in the wrong place. It also
cannot see the other grobs or the system breaks. Python stays as an
optional source of *data*: a script that turns a sound file's analysis into
a list of numbers, which an entry takes as a parameter.

### The kit: `pondside-graphics.ily`

The kit is a core Lexicon file, written and tested once, that owns the
plumbing. An entry receives a context `g` and returns shapes as plain data;
the kit turns them into the stencil.

| Kit API | Gives |
|---|---|
| `(g-width g)`, `(g-pieces g)` | the span's width; its pieces when broken across systems |
| `(g-x-at g moment)`, `(g-x-at-cue g "12")`, `(g-columns g)` | x of a moment, cue or note column, from the real paper columns |
| `(g-staff-y g line)`, `(g-lines g)` | staff line heights (y = 0 is the middle line, in staff spaces) |
| `(g-clear-of g interface)` | intervals to keep clear of (e.g. collections, dynamics), from the skylines |
| `(g-seconds g x)` | time at x, from the score's own tempo (the timing listener) |
| `(g-rand g)` | a seeded random source: same drawing every compile |
| envelopes | `(constant v)`, `(linear a b)`, `(swell peaks lo hi)`, `(lfo rate depth)`, `(from-cues …)`, composable with `env+`/`env*` |
| shapes | `(dot x y r)`, `(stroke pts thick)`, `(fill pts)`, `(wedge x0 x1 h0 h1)`, `(curve pts thick)`, `(text x y markup)`, with `gray` |

The kit handles line breaks. An entry draws as if the span were one strip,
and the kit cuts the strip at each system, clips every shape to its piece
(a stroke or fill crossing a break is drawn in two parts, never into the
margins) and shifts each piece. Entries that care (a ripple that restarts
its phase each line) can ask `(g-pieces g)` instead.

Graphics reach the ends of their systems, like the staves around them. A
piece that goes on past its system ends where that system's staff lines end
(the widest StaffSymbol on it), not at its last note, and a span stopped on
the first note of a system ends with the system before: the sliver LilyPond
leaves there is dropped (the `to-barline` idea, done in Scheme because
2.24's TextSpanner may not know the property). `(g-staff-span g)` gives the
system's staff lines on a piece and `(staff-lines (y …) thick)` draws lines
that stand in for a staff out to both ends of every system they continue
on. Scores whose graphics are their own Scheme get the same through the
graphic-notation skill's `staff-span` helper (`score_context` says whether
it exists: `section_support.staff_span`).

### The entry contract

```scheme
% entries/grain-cloud/impl.ily
\defineGraphic grain-cloud
  #'((density 0.5  number?   "dots per staff space, 0..1")
     (height  (swell 3 0.5 4) envelope? "half-height of the band, staff spaces, over the span")
     (avoid   (note-collection-interface) list? "grobs to keep clear of")
     (seed    0    integer?  "same seed, same drawing"))
  #(lambda (g p)
     ;; returns a list of shapes; nothing else
     …)
```

- **One procedure, `(lambda (g p) → shapes)`.** `p` holds the declared
  params with defaults merged in. It must not draw stencils or touch grobs
  directly, so everything fragile stays in the kit.
- **Declared params are the schema.** `entry.toml` lists the same params
  for tier 0 and tier 1, and `pondside lexicon check` keeps the two in
  step.
- **Invocation is a spanner caused by an event:** `\startGraphic
  grain-cloud #'((density . 0.7)) … \stopGraphic`, in a voice of skips. It
  is linked by point-and-click, so a click on the drawing selects its
  invocation (§8).
- **Entries are generalized versions of specific code.** `graphics.ily`
  becomes a handful of entries (`staff-ripple`, `grain-cloud`, `wedge`,
  `swell-shape`, `echo-burst`, `pixelate`, `tongue-ram-row`) and one
  invocation per passage. A new piece reuses them with new params.
  Promotion is how one piece's custom code becomes the library.

### Two skills, served by the MCP

An agent works at two levels, and each has its own skill. Both are
published by `pondside mcp` as resources and prompts
(`lexicon://guide/graphics`, `lexicon://guide/entries`), and live in the
repo as Claude-style skills, so any agent gets them.

**1. Graphic notation with the Lexicon** (high level, the default). It
assumes the agent stays on the API:

- **Workflow:**
  1. `score_context` (§8).
  2. `lexicon_search`.
  3. Choose an entry and params.
  4. `graphic_preview`.
  5. `graphic_insert`.
- **The kit's vocabulary:** envelopes, shapes, `avoid` lists, cue- and
  system-relative spans, and how words map to params ("expanding and
  contracting" → `swell`; "until the next system" → end at the system
  break).
- **Composition before invention:** layer two entries, or pass an envelope
  built from others, before writing anything new.
- **When to drop down a level:** the user rejects every combination, or the
  idea needs a shape no entry can make.

**2. Writing Lexicon entries** (low level, the recourse). It is for an
agent writing an original entry, or extending the kit, from scratch:

- **The contract:** `\defineGraphic`, param predicates, shapes as data,
  determinism, and what a procedure may and may not do.
- **LilyPond and Guile conventions and gotchas:**
  - Guile 3 has no `string-match`.
  - Music types are lowercase and music names CamelCase.
  - `ly:make-duration` takes the factor as two integers.
  - Callbacks run before the layout is final, so their results get cached.
  - When `after-line-breaking` or a deferred stencil is needed.
  - Skylines and `ly:grob-extent` reference points.
  - Broken spanners and `ly:spanner-broken-into`.
  - Units: staff spaces versus `\mm`.
  - Making the drawing look the same in the PDF and the SVG backends.

  This draws on the existing `lilypond` and
  `lilypond-contemporary-notation` skills.
- **Extending the kit itself:** when a new layout query belongs there
  instead of in an entry, and how to add it with a test.
- **The entry folder:** `entry.toml`, `README.md` (when to use it,
  pitfalls), `impl.ily`, `examples/preview.ly`, and the checks to pass:
  - `pondside lexicon check`;
  - a preview compile on 2.26;
  - two compiles giving identical output.

The low-level skill is long and loaded only when needed. The high-level
one stays short because the kit carries the complexity.

The Lexicon is a **library of reusable notation**, not a required
intermediate representation for every score change. Existing entries and new
reusable visual effects belong there; a one-off notation/layout change
(barlines, beams, clefs, spacing) is score code and uses `skill://lilypond`.
A wavy-barline section, for example, is not a `graphic` entry: it overrides
`BarLine.stencil` over a span. If it becomes reusable, it is a `layout` entry
(`kind = "layout"`, `attaches = "span"`), not a graphic one. Forcing every
request through the Lexicon was a distraction in the run that took 5½ minutes.

### Preview, validation, trust

- **Preview.** `graphic_preview` compiles a snippet (the passage's staff,
  bars around the span, the entry) on the warm daemon in about 0.2 s and
  returns an SVG. The agent iterates without touching the score.
- **Validation.** `pondside lexicon check` compiles every entry's example
  and checks determinism (two compiles, identical SVG). It also checks that
  `entry.toml` and `\defineGraphic` agree.
- **Trust.** Scheme inside LilyPond can read and write files, so an
  agent's entry is untrusted until the user accepts it. It lives in
  `Lexicon/drafts/` and is used in the score so the user can judge it
  engraved. Accepting promotes it with a version, a README and a preview.

---

## 8. Agents and the MCP ("put a grainy texture here")

Built: `score_context` (from the files, plus the app's `document.context`
for the system: its first and last events in the staff, and the next
system's first), `lexicon_search`, `lexicon_entry`, `graphic_preview`,
`graphic_insert` (which also writes `lexicon.ily` and includes it in the
root), `lexicon_propose`, and the two skills as resources and prompts.
Systems are found from the engraved staves by their gaps
(`EngravedPage.systems`). Promotion is deliberately not an MCP tool.

The intended workflow is right. The user points, the agent reads what
"here" means, reuses or writes an entry, and the user accepts the result
before it joins the Lexicon. The best practices that make it work:

1. **"Here" comes from the app, as data, not from the agent's guess.**
   - **Today:** the MCP server runs separately and the running app's state
     is only on the JSON-RPC socket.
   - **Proposed:** the MCP server reads the socket when the app is open and
     adds a `score_context` tool. It returns:
     - the clicked point: file, line:char, staff name;
     - measure:beat, moment and seconds;
     - the system it is on: the moments where that system starts and ends,
       from the engraved pages and their links;
     - the pertinent `.ly`: the staff block's measures around the point, as
       the lens already finds them (`LensBlockFinder`), plus any
       definitions the passage uses.

     "Until the next system" is then a moment the app supplies, not an
     inference.
2. **Graphics are edited from a marked range.** A normal click is always
   note-oriented: it selects the note under it, or (on empty staff space)
   chooses the event to insert after and the clicked octave, so typing a–g
   inserts there. ⌥ is the graphics key: ⌥-drag marks a range from the
   click's x on the starting system to the release's x on the nearest
   system, the whole staff tall, and opens the request line on release;
   ⌥-click on a graphic shows its source without an outline. There is no
   clicked-part selection. `score_context` returns the Lexicon graphic's
   entry and params, or for the score's own code (`ScoreGraphic`) the
   command, its stop, definition, stencil procedure, helpers and comments,
   plus the range's `from`/`to` edges and each system's selected x. The one
   graphic skill windows the drawing so only the box changes; a new graphic
   goes in the same box.
3. **Few tools, compact answers.** The tools are:
   - `score_context`;
   - `lexicon_search` (tier 0 lines ranked by tags and gloss);
   - `lexicon_entry` (tier 1);
   - `graphic_preview` (compile an entry on the span in a snippet and
     return an SVG);
   - `graphic_insert` (one minimal edit: the invocation in the right voice
     plus its data file);
   - `lexicon_propose` (write a new entry to the project's
     `Lexicon/drafts/`);
   - the two skills of §7, as resources and prompts.

   Each answer is JSON with source positions, so the agent's next edit is
   exact.
4. **Reuse before writing.** The agent searches the Lexicon, then tries
   existing entries with new params or layered together. Only if the user
   still rejects the result does it switch to the low-level skill and write
   a new entry.
5. **A human gate on the library.**
   - A draft is used in the score at once, so the user sees it engraved,
     but it stays in `drafts/`.
   - The app shows the preview and the diff.
   - Accept promotes the draft to project or user scope, with a version,
     README and preview.
   - Reject removes the draft and its invocation as one undoable edit.
6. **Agent code is untrusted until accepted.** Scheme can reach the file
   system, so drafts run only in previews and in the user's score, and stay
   in `drafts/` until the user accepts them (§7).

Option-drag ranges use the full system width even where a staff's lines
stop around a graphic. Aligned staff-line fragments are one selectable
staff. `page_x` and `staff_x` retain the entire selected range; drawing
fractions remain clipped to the clicked graphic's piece. Source anchors
prefer the selected staff, and timing uses the same system bands as the
selection (including hidden staves covered by system delimiters).

Marked-range context also includes `staff_drawings`: custom
`StaffSymbol.stencil` overrides with their source assignments, complete
stencil procedures and dependencies (including word banks and window
parameters). These drawings lack point-and-click links. They are candidates,
not proof that the nearest linked event belongs to that staff; agents must
match each drawing's source and window to the selected system. The context
does not report “No graphic” when these candidates exist.

**A marked section (2026-11-01).** A normal click is always note-oriented:
it selects a note or, on empty staff space, sets the insertion point and
octave. A graphics range is marked by holding ⌥ and dragging on the score.
- **What the drag makes.** It starts on whichever staff the click is nearest
  (a graphic's area or plain staff), at the click's x on that system. The box
  is the whole staff tall. The release's y picks the end system (the nearest
  system), and its x is the end edge. The start system runs from the click to
  its end, the systems between are whole, and the end system runs from its
  start to the release; a drag upwards is the same range, ordered top down.
  A normal click, a new drag, or ⎋ clears it.
- **Pattern** (HIG): an inline marquee over content, not a control. Each
  covered system gets a solid accent box over the staff, drawn without
  animation and without taking focus. On release the request popover opens
  beside the box; its field takes the keyboard because the user just asked
  to type a request. Increase Contrast is the ordinary accent line; there
  is no material.
- **What the agent gets.** `selection.kind` is `"graphic-section"`:
  `from`/`to` each carry `page`, `x` (the edge as a fraction of that system's
  broken piece), `page_x`, `spanner_x` and `at` (bar, moment, event and
  source at the edge; the moment is interpolated from the engraved notes'
  x positions by `SectionTimeMap`, before the agent runs); `systems` lists
  each covered system's selected x range, its `staff_x` fractions and its
  1-based `ordinal`. The moments identify the start and end systems; the
  edges stay the fractions.
- **The skill.** The MCP server bundles the graphic workflow at
  `lexicon://guide/graphics` (`skill://graphic-notation`) and general
  LilyPond at `skill://lilypond`. The graphic skill describes the marked
  range, the `section-window` (1 inside, 0 outside, short ramps at the
  edges), new graphics in the same range, the Lexicon entries, envelopes
  and the legend. A marked range with no drawing is either a new drawing
  (graphics) or a notation/layout change (`lilypond`); a one-off notation
  change does not force a Lexicon entry. There is no second graphic skill
  and no clicked-part selection; a normal click is a note selection or
  insertion point.

**Requests from the lens (in the app).** The same workflow runs without a
terminal:
- **Where you type.** ⌥-drag marks a range and opens the request line, a
  popover beside it with one field ("Describe what you want… e.g. grainy
  swell"). ⌘L reopens it for the marked range; a normal click never opens a
  graphics request. On notes, ⇥ switches the Notation Lens to the request
  line when a range is marked, and ⇥ switches back.
- **Notes too (2026-11-09).** The request line also opens on a note
  selection: ⇥ from the Notation Lens, or the mode bar's Graphics segment,
  whenever notes are selected (a caret on a note means that note), with no
  ⌥-drag. Its placeholder asks for a notation change ("staccato, up an
  octave, slur them"). `selection.kind` is `"notes"`: `from`/`to` (file,
  line, character, bar, moment of the first and last selected event), the
  selected `events` and source `text`, plus the root `\layout` and the
  definitions index, built off the main thread. The prompt
  (`AgentRun.RequestTarget.notes`) carries the LilyPond skill, changes only
  the selected notes and what is attached to them, and sends a drawing over
  them to `graphic_insert` by the graphic skill's reference. A marked range
  still wins when both exist; the selection is checked again on ↩.
- **What runs.** ↩ sends the request to the agent chosen in Settings
  (`AgentSession`: Claude Code or opencode, each kept running between
  requests). Its prompt holds the
  selection's context (`score_context`) and the request. For an existing
  drawing it holds the graphic skill; for a range with no drawing it holds
  both the graphic skill and LilyPond, and routes between a new drawing and
  a notation/layout change. The agent edits the score's files and the edit
  tool returns the engraving.
- **While it works.** The status bar's one pulsing dot lists it ("Claude
  Code: “grainy swell…” · editing..."). When the agent changed the score,
  the dot and the badge on the selection stay ("Engraving the change...")
  until an engraving started after its last write has finished, so the
  reply never arrives over the old pages; then its one-line reply is
  flashed there. ⌘Z (or ␣ e z) puts back the files it changed, as
  one undo step on the active file's stack, and ⌘⌥. stops it.
- **One conversation per window** (`AgentSession`), so follow-ups ("taller",
  "the other one") have the earlier requests in context:
  - **Claude Code** runs as one process kept open (`claude -p --input-format
    stream-json`); each request is a message on its stdin. If the process
    stops (⌘⌥., 30 minutes idle, a crash), the next request starts it
    again with `--resume <session>`, and the conversation carries on.
  - **opencode** runs as one process kept open too: `opencode acp`, the
    Agent Client Protocol (JSON-RPC on stdin/stdout). Pondside sends
    `initialize`, then `session/new` with its MCP server (or
    `session/resume` after a restart; a session that can't be resumed
    starts a new one, logged), then a `session/prompt` per request.
    `session/update` streams text and tool calls into the log and the status
    bar; `session/request_permission` is answered "allow" (as `--auto`);
    ⌘⌥. sends `session/cancel` and the process keeps running. (`opencode
    run --attach` wasn't reliable in 1.19.4; ACP is opencode's supported
    integration for editors.)
  - **No cutoff.** Both agents compact a long conversation themselves, so
    a conversation lasts until ␣ e n or the agent changes in Settings.
  - **A stopped request** stays in the agent's history unanswered, and
    agents carry it on in the next turn; the next prompt opens by saying the
    user stopped it.
  - **Follow-up prompts** are short: the request and the selection, plus a
    reminder to re-read files before editing, since you may have changed
    them.
- **Why the field may take focus.** The field is the only lens surface that
  takes the keyboard. It is opened explicitly and needs typing (HIG:
  "Avoid changing focus without people's interaction"); ⎋ returns focus to
  the score. A click on a graphic flashes the hint "⌘L: describe a
  change".

**Settings (⌘,).** Pondside ▸ Settings… holds only what belongs to the app,
not to a score: the agent (Automatic, Claude Code, opencode, Codex or Off, with
where each is installed), "Ask Again About Declined Patches", Lights Out
(also in View) and installing the command-line tool. A score's own settings
stay in its files and `pondside.toml`. The window applies changes at once,
as macOS settings windows do. The installer can install either agent
(Claude Code or opencode) with the vendor's own script, pinned by version
and script checksum (`scripts/installer/versions.env`).

**Agent Log (⌘⌥A).** Every agent run the app starts (lens requests,
patch refactors) is logged as JSONL in `~/Library/Logs/Pondside/agents.jsonl`
(`AgentLog`, portable): the command line, the prompt, the context sent, each
tool call and reply from the agent's event stream, stderr, exit status,
changed files and the outcome, each with the seconds since the run started.
The agent's `pondside mcp` inherits the run (`PONDSIDE_AGENT_RUN`, or a run
file for Claude's long-lived process) and logs each tool call with its
duration, so model time and Pondside time can be told apart. ⌘⌥A adds a pane
beside the others, or closes it, without moving focus. HIG pattern: a
console-style content view, like Compiler Output, not an alert. Errors and
warnings carry a ✕ or ! as well as their colour; d, v and f toggle details,
verbose and the filter. Rotated at 8 MB.

**Agent speed (measured 2026-10-31).** Claude runs with `--tools` limited to
the file tools and `ENABLE_TOOL_SEARCH=false`, so Pondside's tools load up
front: a one-tool request went from 10 s ($0.22) to 2–5 s ($0.02–0.09).
opencode runs with its shell, web and subagent tools denied
(`OPENCODE_CONFIG_CONTENT`) and `--title` set (otherwise it asks a second
model for a session title first). Over ACP its process starts once (about
1 s, plus Pondside's MCP server); a request's first output then comes in
about 2–3 s, against about 4 s when each request started `opencode run`.
The patch migration, a single long run, still uses `opencode run`.

---

### Faster lens requests, and the patch agent (built 2026-11-01)

**Faster graphics requests.** A run timed at 38 s spent about 25 s in the
model, 5 s engraving and 3 s starting; most of the rest went on re-reading
code the context had already quoted, because it came without line numbers
and listed helpers only by signature, and because the harnesses' own edit
tools insist on a read first. Now:
- every piece of code in `score_context` (`definition`, `drawing`, `uses`,
  `music`) is numbered as in its file (`412| …`), and `uses` carries the
  helpers a drawing calls in full when short (under 60 lines, 400 in all),
  their own callees by definition line;
- the `edit` tool replaces exact text or numbered lines without a prior
  read, and for a score file returns the app's engraving (`check`), so a
  request is one tool call and a reply;
- the prompt and skill ask for a change visible at a glance (about 2× per
  word, not 1.4×): the slow run's edit "succeeded" by thinning a dense
  cloud by half, which looked like nothing.
- a failed `edit`/`check` returns the bounded tail of LilyPond's own log,
  including Guile backtraces the diagnostic parser cannot locate, and a
  diagnostic that names no open file is kept on the root instead of dropped.
  A run that failed 13 checks with `errors:1` and no message now has the
  actual error on the first failure;
- a marked range with no drawing gets the root's `\layout` blocks and a
  short index of top-level definitions, so a notation/layout request does
  not read the 100 KB graphics file. `from.at`/`to.at` are computed from
  LilyPond's timing and the engraved note x, not inferred by the model;
- the graphic skill's `system-moments` guards `ly:grob?`: a BarLine's
  `ly:grob-system` can be `()`, which used to reach `ly:grob-object` and
  fail without a diagnostic.

**Requests from LilyPond source.** Selecting code, including part of one
line, shows the same request chip as the SuperCollider editor. It opens a
growing request card for the score agent. The context freezes the active
`.ly`/`.ily` file, exact UTF-16 selection ranges and text, numbered selected
lines and twenty surrounding lines per range; gaps in multiple selections
are context only. Pending source saves must succeed before submission.
Changing files or editing the source dismisses the card. Its geometry uses
TextKit's input-client API so the source remains in TextKit 2.

The score agent receives the LilyPond skill on every source request and
uses the existing graphics-role MCP tools, with native writes blocked.
Syntax questions use `answer_user` and its follow-up dialog without editing;
fixes use guarded atomic `edit` calls with the root score, the shared score
contract preflight and returned engraving diagnostics. This surface has no
marked graphic range or visual scaling instruction. It shares the score
conversation, request queue, progress and cross-file undo with the lens.

**The patch agent.** A request at a point in the score about the
electronics ("more reverb here", "a grain cloud on this chord") goes to a
second agent with its own conversation (⇥ from the lens's request line, or
Edit › Ask the Patch Agent…, ␣ e p). In the SuperCollider pane, selecting
code, even within a single line, puts a faint chip beside the last selected
line; clicked, it opens into a
request line about those lines (context `scope: "selection"`: the
selected code and 20 lines around it, numbered; ⌘Z covers that file too).
Four decisions shape it:
1. **The patch doc is the memory, not the conversation.** A conversation
   is compacted, reset, or lost when the model changes. `patch/score.patch.md`
   holds an outline built from the code on every read (`PatchOutline`:
   SynthDefs, patterns, proxies, buses, buffers, functions, cue handlers,
   live blocks, with file:lines), so it is always current, and notes on
   intent under each item (`patch_note`), each stamped with its code's
   hash and flagged stale when the code changes. The agent reads it first
   and opens only the lines it needs; ␣ e N starts a new conversation and
   loses little. What either agent works out about the tools themselves
   (gotchas, syntax) goes in the discoveries files instead (docs/API.md,
   "Discoveries"): the project's in every context, the global one in
   Application Support behind `discovery_search`.
2. **The point maps to a cue.** `patch_context` (the app's
   `document.patchContext`) gives the cue at or before the point, its
   handler's code numbered, its window until the next cue, what the
   handler touches with their code, the pitch collections around it, the
   doc and the SuperCollider Lexicon, in one answer, as `score_context`
   does for graphics.
3. **Separate agents, separate files, one at a time.** Each agent's MCP
   server runs with a role (`pondside mcp --role graphics|patch`): it sees
   only its tools and instructions, and `edit` refuses the other's files
   (the patch agent changes `.scd`, never `.ly`; neither touches
   `pondside.scd` or `sc-lexicon.scd`). The app runs one request per score
   at a time, and logs it if the patch agent changed a score file anyway.
4. **Verification like `check`, without audio.** `patch_check` runs the
   patch's code as the mix does, in sclang only (no scsynth), to the end of
   the cue's window: errors, what the patch posted under each cue, and the
   server activity per SynthDef in the window, so "it doesn't play there"
   or "the value never arrives" is visible in seconds. The agent never
   renders; the app renders the mix when the request ends. (Until
   2026-11-12 it rendered audio and reported levels; SUPERCOLLIDER.md, "How
   the patch agent checks its work", has why and how to go back.) ⌘Z
   restores the patch files the request changed, and the mix re-renders.

The SuperCollider Lexicon (`Sources/PondsideLexicon/Core/SCLexicon`)
mirrors the graphic one: entries of kind `effect` (two SynthDefs each, an
insert for a pattern's bus and a `_mono` version for `~live`), `synth` and
`pattern` (functions in `~lx`), with params, usage, README and code; a
kit builds the effects. `sc_lexicon_add` writes the ones a patch uses into
`patch/dependencies/sc-lexicon.scd`, like `lexicon.ily`. The starting set
is the sc-pattern-fx skill's effects (filter, drive, ring mod, decimate,
feedback delay, FDN tail, reverb, a buffer-free granulator) and pattern
parts (pitches from a collection, glide, density, cloud, effects on a
pattern). `SCLexiconTests` compiles them all in sclang.

**One lens, three views (2026-11-01).** The Notation Lens and the two
request lines share a mode bar (Notation · Graphics · SuperCollider, each
with its icon) and one size, so ⇥ (in that order, skipping what the
selection doesn't offer) and the bar change only what is below the bar. A
mode that isn't available is greyed, with a tooltip saying why. While an
agent works the highlighted region pulses and fades between blurred and
sharp; there is no spinner. The highlighted part of a large drawing is
always the one the agent's `selection` describes, however the highlight
was made (a click, the keyboard, a re-highlight after an engraving).

## 9. What remains

Built in this pass (2026-10-28) and no longer listed: the graphics kit and
nine graphic entries, the two skills, the MCP tools of §8 with the app's
`document.context`, drafts with promotion and discarding, previews, the
version lock, sound params in cues.json, the Lexicon pane, source
colouring, the LilyPond version picker, mockup padding and per-staff stems,
in-app audition, the shadow history and the CLI installer (§10).

**Notation Lens** (tabled, 2026-10-29)
- Multi-staff systems and repeats: tabled with the fork.
- The `swift-sheet-music` fork (`docs/SHEET_MUSIC_FORK_PLAN.md`): manual and
  feathered beams, beams reaching the middle line, and two-chord tremolo
  heads.

**Editing**
- Adding a note to a chord from the score view.
- Hover tips and the ⌥ reveal only cover a few controls.
- Vim/Emacs presets: dropped as planned. The chords are remappable
  (`keymap.txt`), but the source pane isn't a modal editor, so a preset
  would only rename chords. Revisit with M5's editor.
- Inserting before a staff's first note is still unsupported; a click on
  empty staff after a note selects the insertion anchor and octave.
- The last main-thread contract check (noted 2026-11-04): a GUI structural
  edit (meter, break, Finish Unmetered Bar) made within about half a
  second of a Source edit, before the background audit of that edit
  finishes (`ScoreDocument.scheduleAudit`, 400 ms pause then
  `StructuralEditing.validate` off the main thread), runs `validate`
  itself, paying about 165 ms once on a 4,000-line score. To remove it,
  those edits could wait for the pending background audit, showing
  progress (a status activity), instead of running the check themselves
  (§0, "All UI is instant"; §10, Engraving Settings).

**M5: editor and toolchains**

*SuperCollider pane — built (2026-10-29).*

Pondside hosts sclang the way the terminal pane hosts a shell. It still
computes no time and drives nothing: it starts the interpreter the user
has and streams its output.

- **Interpreter** (`SCLangSession`, Engrave): one sclang per app
  (`SCLangHost`), started as `sclang -i pondside` so stdin is plain, not
  readline. Code ending in `0x0c` runs and posts `-> result`; `0x1b` runs
  silently. Restarted if it crashes after a healthy start; quit with the
  app. Pondside's own requests (help paths, the class list, server load)
  are answered on lines starting with `0x1E PONDSIDE <id>`, which
  `SCPostStream` (Core) keeps out of the post window.
- **Editor** (`SCCodeView`): ⌘↩ sends the selection, else the outermost
  `( … )` whose `(` starts its line, else the line (`SCRegion`, Core,
  skipping strings, symbols and comments); ⇧↩ the line; ⌘. stops sound
  (`CmdPeriod.run`) from any pane; ⌘B boots or quits the server. Colouring
  from `SCLexer`, auto-indent, bracket matching. The `.scd` is written as
  you type and changes made elsewhere merge in, as with the `.ly`.
- **Autocomplete and signature help** (`SCCompletion`, Core): after each
  start or recompile the interpreter writes its class library (classes,
  superclasses, SCDoc summaries, methods with argument defaults) as TSV in
  ~0.5 s, cached in `~/Library/Caches/Pondside/SuperCollider`. Completion
  infers the receiver from what the text shows (a class, a literal,
  `SinOsc.ar(…)`), else offers every method; ⎋ asks explicitly.
  Patch-defined functions also show parameter names, defaults and the active
  argument for `~name.(…)`, `~name.value(…)` and local function variables.
  The editor reads literal assignments with `|…|` or `arg …;` headers from
  the current text, respecting lexical scopes, without evaluating the patch.
  Signature requests are debounced and coalesced on a serial background worker; revision
  checks discard results after edits, caret moves and file switches. The worker
  (`SCSignatureWorker`, Engrave) caches literal environment-function exports
  from the project's other `.scd` files by modification date and size, so dependency definitions work without
  evaluation. Current-buffer definitions take precedence; ambiguous exports
  across modules are omitted because source cannot establish evaluation order.
  Literal dictionary-key functions (`~lx[\pitches].(…)`) are indexed too;
  arbitrary computed keys and dynamically constructed functions remain unknown.

- **Help**: ⌘D renders the SCDoc page for the class or method at the
  caret (`SCDoc.prepareHelpForURL`) and shows it below the editor; links
  are rendered before they are followed, and ⌘↩ runs code selected in a
  page.
- **Not built**: LanguageServer.quark (not needed: the interpreter answers
  directly), go-to-definition, Qt GUI windows docked in the pane (they open
  as sclang's own windows).

Detection (Appendix A.16): `PONDSIDE_SCLANG`, then `pondside.toml`'s
`supercollider.path`, then SuperCollider.app, then PATH. Collision: if
another program's scsynth is running, ⌘B says so and doesn't boot a second.

Source colouring of `.ly` comes from the CST, not tree-sitter.

**M6: programmability**
- `pondside insert` (notes from the command line) and `query --measures`.
  Agents insert graphics through `graphic_insert`.

**M7: Lexicon**
- Previews are rendered on demand (the browser, `graphic_preview`), not
  shipped as `preview.svg`.

**M8: time and sound**
- Playing the mockup through the quark against a booted server (the quark
  compiles and loads its cues in SuperCollider 3.14.1; MuseScore 4 renders
  mockups and stems; nothing was played aloud in testing).
- The timing dump reads the scores with a `\layout`; a `\score` that has only
  `\midi` (an unfolded copy for playback) restarts moments. Point the
  dump at the layout score, or keep one `\score` with both.

**M9: graphic notation**
- **Graphics voices (phase 2).** Tab through the graphics voices of a marked
  section, see each layer in isolation, and target, delete or add one. The
  section context can carry a `voice`/`layer` field when that starts.
- Microtonal accidental entries and annotation layers.
- The full aleatoric-box system with links and arrows lives in the
  `lilypond-contemporary-notation` library; `aleatoric-box` is the drawn,
  single-box form.

**From the brief**
- Licensing: a decision for the author (LilyPond is GPL-3 and runs as a
  separate process; SwiftTerm and swift-sheet-music are MIT).
- Glass on macOS 26: needs the macOS 26 SDK; floating chrome uses
  `GlassView` (blur plus a dimming layer) meanwhile.
- Canvas text fonts fall back through C059 → TeX Gyre Schola → …; only
  text can differ from the PDF.

---

## 10. Built since M3 (2026-10-28)

### Notation Lens

The lens answers the typing gap with a disposable local engraving, not a
second score file.

- **How it renders.**
  1. `PondsideCore/Lens` finds the staff-level block around the edit (the
     outermost `{ … }` below any staff group, a voice split kept whole,
     named by its top-level assignment).
  2. It scans that block's clefs, meters, pickup, tuplets, tremolos and
     graces, following variables such as `\global`.
  3. It writes one staff of MusicXML in memory.
  4. `swift-sheet-music` (pinned 4.11.0) parses and lays it out.
- **Timing comes from structure, not bar checks.** A sequence adds
  durations, every branch of `<< >>` starts together, graces take no time,
  and tuplets and `\repeat tremolo` scale.
- **What the writer spells out.** Explicit accidentals, by LilyPond's
  default rule per voice and measure.
- **Attached after parsing.** Slurs, tuplet brackets, tremolos, dynamics
  and hairpins, all of which the importer drops. A dynamic becomes a voice
  element just before its chord (inserted before tuplets, which record
  element indices); a hairpin hangs on its start chord like a slur and ends
  at its `\!`, the next dynamic or the next hairpin, inside the window.
- **What the importer can't do.** Manual or feathered beams.
- **Presentation** (HIG Popovers and Loading; `.claude/skills/pondside-ui`).
  - **Popover:** an `NSPopover` above the edited staff, on paper a shade
    off white. It never takes key focus and stays put once open.
  - **Showing it:** it appears without animation, and fades out once the
    render has landed and it has been up 1.5 s since it last changed.
  - **Keys:** `⌘L` keeps it open until `⎋`, and ←→ step through the
    target's voice. ⇧←/→ widen the score's selection; the lens marks the
    same events (all the notes of each selected chord) and widens its
    window to keep them in view.
  - **Reduce Motion:** turns the motion into jumps.
- **Speed.** Building the window takes under 1 ms; parse plus layout
  takes 14–16 ms warm.
- **Requirements.** macOS 15 behind a macOS-14-safe protocol, built with
  Swift 6.4.1.

### Engraving Settings

File › Engraving Settings… (`⌘⇧E`) is a floating panel, because
people change a setting and watch the score. It holds LilyPond's
score-wide settings in seven groups:

- **Page:** paper size, margins, indents, page numbers.
- **Staves & Systems:** staff size, staff and system distances,
  justification and page filling.
- **Notes & Beams:** automatic and subdivided beaming, note spacing.
- **Accidentals:** style, key cancellation.
- **Meters & Bar Lines:** time signature visibility and style, bar line
  style, bar numbers, compressed rests.
- **Tuplets:** brackets, numbers.
- **Text:** tagline.

The defaults are LilyPond's own, and every statement compiles on 2.24 and
2.26.

**How it reads and writes** (`PondsideCore/Settings`):

- **Where settings are read:** each setting is read where the score keeps
  it: top-level `\paper` and `\header`, any `\layout`, and its `\Score` and
  `\Staff` contexts.
- **How a change is written:**
  - it replaces that statement in place (comments kept);
  - or it adds one line at the end of its block;
  - at the default, it removes the line.

  A missing block is added where LilyPond reads it. A user's alist is read
  but never rewritten.
- **Other files** are only read. What they set is shown under the control,
  and changing it writes an explicit statement in the root.
- **Undo:** each change is one undoable edit.

Restore Defaults is one small dialog, offered once on first open and
available in Engraving Settings. It offers the original converter repairs
for `autoBeaming = ##f` and `printKeyCancellation = ##f`, when still
needed, plus a single coordinated meter/break editing choice. Unchecking
leaves that aspect alone. The rest of the engraving preferences stay in
their Settings controls and are never reset by this offer.
`\pointAndClickOff` needs nothing (§6).

The structural contract lives entirely in LilyPond source: a marked block
before the root's includes defines `pondsideBarA`, `pondsideBarB`, etc.,
and every voice references those definitions through `\pondsideMeasure`.
The helper returns sequential music, preserving relative pitch chains,
puts the shared meter first and breaks last, and pads each body to its
shared length. Elastic spacers and full-measure rests follow length
changes; sounding content is never cut. A meter shorter than a bar's
music splits the bar instead (`splitMeterChange`): new bars after it in
the new meter, the last holding the remainder, when every new barline
falls between top-level notes in each voice; a barline inside a note,
tuplet or tremolo, or in function-generated music, refuses the change.
Overflow is a LilyPond error,
including in a compile outside Pondside. Meters are changed at measure
starts, never inside the selected note's tuplet/tremolo braces.

`StructuralEditing` plans minimal edits below the seam. The GUI always
runs `PondsideEngrave.StructuralMigration` as a separate cancellable job
with a progress sheet, before engraving the final source. LilyPond
evaluates temporary original, instrumented and candidate copies. Their
event traces verify timing, notes and layout boundaries before any save.
Custom functions remain source calls; their evaluated timing supplies the
importer's evidence. Ambiguous timing, pickups, cadenzas, independent
meters and reused source at differing positions are refused.
Separate silent layout tracks are mapped onto the musical boundaries;
finite spacer `\repeat unfold` bodies are expanded, grouped bar checks
need not match the music's bar checks, and `\pondsideLayout` keeps
evaluated rhythmic slots anchored to the shared `pondsideTimeline`.
A slot's written length need not match the time it stands for (a meter
changed in unmetered entry leaves a layout skip at its old length), so
`q`, `k` and collection moves read a layout voice's moments from its
anchors, and a skip they split is rewritten in the time it covers.
The lower-level source-only importer uses `\pondsideSpace` anchors.
Automatic line/page policy and spacing sections stay local; explicit
breaks at boundaries are collected from every supported stream.
Scheme helper templates and front-matter examples are not score voices.
Failures expose LilyPond diagnostics without saving. File → Make Score
Pondside-Ready… and the Settings button always permit retrying; converter
repairs can still run separately. API.md documents the supported source contract.
Unchecking a dialog choice preserves its current source. The portable
contract opt-out operation can expand source-only shared definitions and
proportional layout spaces back into literal LilyPond music; evaluated
layout wrappers require their source anchors to remain valid.

The window applies structural plans with revision/ownership checks,
rollback on a save failure, one graph refresh/engraving, and one invoking
file undo/redo action. Unmetered insertion, duration edits, dots and
deletions update the shared definition in the same transaction. The lens
reads the root's definitions and accounts for padding when it builds its
measure timeline. GUI meter/break/unmetered commands require the relevant
shared choice; Source remains available for arbitrary LilyPond.

Built-in note edits preserve the contract by construction and never run a
whole-project validator. Metered entry checks only changed measure bodies
for overflow. Prepared CSTs are adopted directly, without reloading or
reparsing unchanged includes. Autosave recognizes revisions produced by
these constrained commands (and their undo); arbitrary Source edits retain
their separate audit. That audit (`verifyLengths`, 165 ms on a
4,000-line score) and the dependency read run off the main thread in the
timed autosave; the disk transaction then runs on the main thread only if
the texts are still those audited (an edit meanwhile cancels the save and
schedules its own). A flush that must finish before returning (closing,
quitting, resolving a conflict) still saves synchronously. Shared meter lookup indexes the root once per lens
build, and mode availability reuses that lens instead of building it again.
Note entry does not invoke migration or a blocking interpreter compile. Opaque timing remains LilyPond's job
during normal background engraving. Custom commands the score defines as
taking no time, and Scheme that only sets values, are not opaque
(`TimelessCommands`, docs/API.md); the window caches that set per parse of
the score's files. Nor are music functions without a music argument
(`\playTempo 120`) for the overflow check: the written notes are a lower
bound on such a bar's length (`StructuralEditing.writtenLowerBound`), so
an entry that pushes them past the meter is refused, and a bar they fill
sends entry on to the next one, at the cost of the same one-bar scan. Unmetered changes update the shared
length and preserve enough room for other voices' music. At a completed
metered bar's final event, entry continues at the next wrapper in that voice.
A meter shortened in a bar whose music comes from functions (`\showStaff`,
an improvisation helper) can't be measured from the CST. `MeterProbe`
asks LilyPond instead, without engraving: temporary copies of the
snapshot are parsed with every book handler a no-op, and the root's
helper, instrumented in the copy only, prints each body's length as
`pondsideMeasure` computes it (an elastic full-bar rest counts as 0). It
is its own process, never queued behind the canvas daemon, and takes
about 0.4 s cold on LilyPond 2.26 for a 130-body score, against 4 s for
its engraving. When the music visible in the source already fits, the
edit is applied at once (optimistic) and the probe confirms it. It joins
the undo history only when the probe accepts it (or cannot tell), so an
edit the probe refuses is taken back outside the history, leaving no Undo
or Redo of a meter that never fit; NSUndoManager cannot drop a single
redo, and clearing it with a no-op leaves an empty step that swallows the
next ⌘Z. "Meter too short for content" then appears as the red notice described below,
in the Notation Lens when it is open, otherwise on the page. When the
visible music alone is too long, the edit waits for the probe, shown as
the "Measuring bar" status activity. A probe that fails proves nothing:
an applied edit stays (the engraving reports a real overflow) and a
waiting one is refused.
Either way the new meter shows at once: on the page as ghost time
signatures, and in an open Notation Lens as its strip with the new
signatures (`LensScoreWindow.previewingMeters`; notes stay where they are,
an empty bar's rest takes the new length) until the edited source builds
the real strip or a refusal restores the old one.
Instant UI (§0) in this panel and its commands, measured on a 4,000-line
score: a settings toggle shows its new value in the same frame and edits
the root on the next run-loop turn, in the root's own text view rather
than by showing the root and switching back; `EngravingSettingsDocument`
reads the other files' lines once and indexes their words (380 ms to
13 ms for all values). Meter, break and finish-unmetered-bar edits skip
the whole-project validator (165 ms) when the project is at an audited
revision: `ScoreDocument` remembers the texts that last passed
`validate`, a built-in edit keeps an audited project audited (it preserves
the contract by construction, but cannot detect damage made before it),
and a Source or outside edit is audited off the main thread 400 ms after
typing pauses. Only an edit made before that audit finishes runs the
check synchronously. Undoing an agent's change checks the project off the
main thread too. A break's progress icon goes
the moment a toggle returns the breaks to what the page shows, so a
second ↩ that takes back the first stops it at once.
Overflow or a meter too short for another voice is passive inline feedback:
an opaque label with an SF Symbol beside the selection and a short red
caret pulse. It never takes focus, moves the music, or requires dismissal;
Escape or the next accepted edit clears it. Reduce Motion uses a solid
caret, Increase Contrast strengthens the border, and the label is announced
to VoiceOver. The opaque card also works with Reduce Transparency. This
follows the UI skill/HIG rules for frequent, nonblocking feedback near the
edit; the existing fixed dark Theme remains the app's documented departure
from following the system appearance.

The Add menu also has Clef…, Time Signature…, Key Signature…, Tempo…,
Text…, Cue and a Tuplet… picker for any ratio. Clef, key and tempo replace
the same command already standing before the note. Time Signature edits
the selected shared measure's definition.

### Render cache and Open Recent

- **Render cache.** A reopened score shows its last engraving at once
  while LilyPond engraves it afresh.
  - **Where:** `PondsideEngrave/RenderCache`, one entry per score in
    `~/Library/Caches/Pondside/Renders`.
  - **What an entry holds:** LilyPond's SVG pages plus each file's text as
    engraved, so links map onto text that has changed since.
  - **Writing:** atomic replacement, one store at a time, the 50 most
    recent entries within 500 MB.
  - **Status bar:** reads "Last engraving · Engraving..." until the fresh
    pages land.
- **Open Recent.** Uses the list macOS keeps.

### Interface details

- **First engraving:** a subtle drawing staff in the empty pane, after
  250 ms.
- **Status dot:** pulses, and the ellipsis fills in, during engravings
  longer than 300 ms. Both stay still under Reduce Motion.
- **Hints:** include "⌘/ all actions".
- **Delete:** deleting a staff's last note selects the note before it, not
  the next staff's first.
- **Glass chrome** (palette, hover tips, the lens popover): the blur stays,
  with a dark layer inside (`GlassView`) so a white page behind can't wash
  out the text, and lighter secondary text (`Theme.glassSecondaryText`, above
  4.5:1). Solid under Reduce Transparency; darker, with a border, under
  Increase Contrast.
- **Menus show their keys:** commands without a macOS shortcut show their
  score key or chord in the shortcut column (in the secondary colour).
  ⌘⇧E works: Engraving Settings was missing from the File menu.
- **Panes:** the Lexicon pane (§4). Agents run in the Terminal pane:
  opening a score writes `.mcp.json`, `opencode.json` and `.codex/config.toml` beside it, so
  `claude` or `opencode` there reaches Pondside through `pondside mcp`.
- **Pane collapse** (⌥C; 2026-11-05): a pane folds to its edge
  (the last to the trailing edge, the others to the leading edge) and the
  open panes share the window; at least one stays open. Each open pane has
  a small borderless button in the title bar strip above it, at the corner
  it folds toward, arrow to the line (`arrow.left.to.line.compact`); a
  folded pane leaves a plain arrow pointing away from its edge, on the open
  neighbour, that brings it back. The strip covers no code or music. Only
  the button ⌥C would press shows "⌥C" (the focused pane's, or the expand
  button while anything is folded). Folding the focused pane moves the
  keyboard to the nearest open pane; opening never takes focus (HIG). No
  animation: the split jumps, so Reduce Motion needs nothing. `collapsed`
  is saved with the layout (`PaneLayout`, older layouts decode without it);
  fractions keep the open arrangement and come back on expand. Presets and
  adding/removing a pane open everything. Stacked (rows) layouts line their
  buttons up at the strip's trailing end. A folded pane's slot leaves the
  split view (a hidden subview would keep its divider, a stray line at the
  window's edge), so its divider goes with it; a button at the window's
  leading edge stays clear of the traffic lights. The first launch opens
  the Electronics layout (SuperCollider left, score right,
  `PaneLayout.initial`); after that the window opens with the layout last
  used, dividers included (saved on every change, on close and on quit).
- **⌥ shortcuts are window-wide:** the window's key monitor runs a
  catalog command whose shortcut is ⌥ or ⌥⇧ plus a key (⌥C, ⌥B, ⌥⇧B, ⌥U,
  ⌥T, ⌥F, ⌥⇧F, ⌥H, ⌥N) before the first responder sees the key, so they work in the
  source editor instead of typing "ç", "∫" and so on. Those characters
  can't be typed there; other ⌥ keys still type theirs.
- **Hidden notation on hover:** the canvas engraving (never an export)
  draws what the score hides — `\hideNotes`, `\hide`, any `transparent`
  grob, and a tempo hidden with `\once \omit Score.MetronomeMark` (⌥H on a
  selected tempo) — in a marker colour, changing only what LilyPond reads
  when drawing, so the layout is the export's (`SessionSettings.hiddenGraphics`).
  The page leaves it out; under the pointer it fades in, grey in a dashed
  box, and stays clickable. A visible note over a hidden one wins the click.
  Skips (`s4`, `s1*0`) draw nothing in LilyPond, and anything drawn would
  change spacing, so the canvas places them itself (`SkipMarkers`, once the
  moment map is built): a marker at each skip's onset on its voice's staff,
  linked to its `s`, hidden like the rest and selected, outlined, deleted
  and cut like any element. A rectangle takes skips only when it holds
  nothing visible, and click-to-insert ignores them.
- **Source colouring** from the CST's token kinds (commands, strings,
  numbers, comments, Scheme, braces), as TextKit 2 rendering attributes, so
  undo and the text are untouched.
- **File › LilyPond Version…** lists every installation; choosing one pins
  it in pondside.toml, which the app now honours as the CLI does.
- **View › Play from Here** (⌘⇧P) plays the mockup from the selected bar,
  timed by the score's own tempo map; again, or ⎋, to stop. With no notes
  selected (a cue, a collection, a click on the page) it starts at the bar
  of the dashed selection line.
- **Pondside › Install Command-Line Tool…** (Appendix A.11).

### Playback head (2026-11-01)

Auditioning the mockup (⌘⇧P) or the mix (⌘⌥P) draws a playback head on the
score.

- **Pattern.** An inline cursor over content, not a control: a thin accent
  line with a round cap at the system top. It never takes focus, is not in
  the key loop, and disappears when the audio stops.
- **Where it is.** The timing dump now writes every note's source
  `file line character`. `PlayheadTrack` (`PondsideEngrave`, portable)
  matches those to the page's point-and-click glyphs, so repeats walk back
  through the printed bars, and the mockup and the mix use the same track.
  Notes generated by the playback (trills, tremolos) have no origin; the
  head stays on the last printed note until the next one.
- **Height.** The whole system: its band is the system's start delimiter
  (`EngravedPage.systems`, the SystemStartBar from the top staff's top to
  the bottom staff's bottom), so it also covers staves the page draws no
  lines for, such as an electronics staff drawn by graphics. Pages without
  a delimiter (single-staff systems) group staves by their gaps as before.
- **Motion and following.** Between two notes on one system the line
  glides; crossing a system or page it jumps. With View › Follow Playback
  (⌥⌘F, on by default, also in Settings › Playback) each new system glides
  to the middle of the view (0.45 s ease; Reduce Motion jumps); between
  systems nothing scrolls, so the user can scroll freely and the next
  system brings the view back. Off, the view never moves by itself. The
  same for the mockup and the mix. Playing the mix with the SuperCollider
  pane open, following also scrolls the patch: as the head passes each
  cue (the latest at or before it, so starting mid-piece shows the cue in
  force), that cue's handler moves to the top of the pane and flashes.
  The caret stays put and the pane keeps the file it shows.
- **Stopping.** Either play command again, or ⎋, which stops playback
  before it does anything else (close the lens, clear a selection).
- **Appearance.** Solid `Theme.accent`, with a filled round cap: colour and
  shape together. No material, so Reduce Transparency changes nothing;
  Increase Contrast thickens the line and cap. It is drawn after Lights Out
  so it stays readable.
- **Edits.** An engraving during playback rebuilds the track around the
  player's current time; the head is cleared while the new pages land and
  reappears on the next tick.

---

## 11. Score Setup: staves, cover page, notes and legend (2026-10-31)

File › Score Setup… (`⌘⇧U`) is a floating panel like Engraving
Settings, with four pages: Staves, Cover Page, Notes and Legend. It keeps
no state. Each control is a minimal edit of the root, a file it includes,
or `front-matter.ily`, undoable in that file's history.

### Decision: front matter in LilyPond, not LaTeX

`lilypond-book` puts notation inside LaTeX, and `\markup \score { … }` puts
it inside LilyPond's own text, so the cover, notes and legend can stay in
LilyPond. LaTeX would add a second source document and a second compile,
and its pages would be missing from the canvas, the render cache, and what
agents see. TeX Live is also too big to bundle (§0). LilyPond's text
setting is plainer: no hyphenation, simple justification. That is enough
for a cover and a few pages of notes. If LaTeX-set prose is ever wanted, the
place for it is a PDF joined to the export, never a parallel source.

### Staves (`PondsideCore/Setup/StaffSetup.swift`, `Instruments.swift`)

- **Reading.** Every `\new Staff` (and the other staff contexts), its
  `= "id"`, and its `\with` fields: `instrumentName`, `shortInstrumentName`,
  `midiInstrument` and `\clef`.
  - The starting clef is the first `\clef` before the staff's first note,
    following variables (`\new Staff \violinI`) into any file. A
    `\set Staff.instrumentName` there counts too.
  - A `\markup` name is shown but changed only when the user types a new
    one.
- **Writing.**
  - A string is replaced where it is.
  - A missing field is added to `\with`; a staff without one gets one.
  - A clef already in the music is changed there; otherwise it goes into
    `\with` (`\with { \clef bass }`, the staff's initial clef).
  - Treble is never written when nothing is there.
- **Instruments.** A catalog of 48 instruments: name, short name, family,
  clef, General MIDI sound and transposition.
  - Choosing one writes its names, `midiInstrument` and clef.
  - Typing a name that means an instrument ("Flute", "Vln I", "Vc") does
    the same. Any other name is a custom name, with a sound picked from
    the 128 General MIDI sounds.
  - Electronics stay silent: the patch plays them.
- **Concert pitch.** Scores are concert pitch: Pondside never writes
  `\transposition`. Octave transposers that read better at their written
  octave get the octave clef (`treble_8` for guitar and tenor, `bass_8`
  for double bass, contrabassoon and bass guitar), which keeps the sounding
  pitch. The catalog records each instrument's transposition for parts
  later.
- **Mockup sound.** The playback table in `pondside-playback.ily` still
  guesses a sound for names written by hand. An explicit `midiInstrument`
  always wins.

### `front-matter.ily` (`PondsideCore/Setup/FrontMatter.swift`)

- **The file.** `\bookpart`s that the root includes just before its first
  top-level `\score`. LilyPond makes the top-level scores after them into a
  bookpart of their own, so the root needs no other change.
  - Each part starts at a `%% ---- cover` / `notes` / `legend` line, in that
    order. Turning a part off removes it; turning it on puts it back in its
    place.
  - The preamble defines `\pondside-heading`, `\pondside-paragraphs` (a
    markup list of justified paragraphs that flows across pages) and
    `\pondside-legend-item`.
- **Cover.** It prints the root's `\header` (`title`, `subtitle`,
  `composer`, `dedication`, `instrumentation`, `duration`, `year`) through
  `bookTitleMarkup`, so the words live in one place. Instrumentation can be
  filled from the staves' names. The cover has no page header or footer;
  the score's first page still has its title.
- **Notes.** A heading and `\markuplist \pondside-paragraphs #'("…" …)`.
  - The panel edits the paragraphs as plain text (a blank line starts a new
    one) and writes on Update Score or when the editor loses focus.
  - Notes holding other markup are left to the source.
- **Legend.** Each row is `%% legend: <id>` and then
  `\markup \pondside-legend-item "Name" "Meaning" \score { … }`.
  - The example calls the same Lexicon entry as the score. A graphic gets
    two bars of a bare staff; any other entry gets its `entry.toml` example.
  - "Add from the Score" adds the entries the music uses that the legend
    doesn't explain yet. Other symbols get a row with `\null` and a comment
    showing where their notation goes.
- **Legend candidates** (`PondsideCore/Setup/LegendScan.swift`). The Legend
  page lists the special symbols the instrumental staves use, as checkboxes:
  ticking one adds its row, unticking removes it.
  - **The rule.** A candidate is a command the score defines itself and that
    appears in an instrumental staff's music. That means a music or event
    function, a variable of overrides with no events (`\slapOn`), or a
    post-event (`-\tweak …`, `#((fixed-span …))`). The walk follows
    variables into any file and looks inside voices of skips (box voices).
    LilyPond's own commands are standard notation and are left out, except
    a few extended techniques (`\xNote`, `\harmonic`, `\flageolet`…).
    Electronics staves are left out: their name, id or enclosing group says
    electronics.
  - **Variants.** Literal number, boolean and symbol arguments make variants
    (`\wind #1`, `#0.75`, `#0.5`). Index and integer arguments don't, and
    more than four values make one symbol with a parameter (`\playTempo`).
    `xOn`/`xOff` and `startX`/`stopX` pairs are one symbol.
  - **Probably not printed.** A definition that omits or hides what it makes
    (`\omit`, `stencil ##f`, `\tag #'played`), or a command named `play…` or
    `midi…`, goes under "Probably not printed". It can still be ticked.
  - **Words.** The title comes from the command name (`slapOn` → "Slap",
    `\wind #0.75` → "Wind 0.75"). The meaning is the comment above its
    definition, which is often written for the composer, so the user edits
    it.
  - **Examples.** Each is rebuilt from the first use, with notes taken only
    from the music that use is in. Pitches are absolute, durations
    effective, spelled in the root's note-name language, inside
    `\cadenzaOn` with no time signature.
    - A post-event goes after the note it followed. When it starts a spanner
      (`\startTextSpan` in its body, or a `stopX` partner), two notes follow
      and the second carries the stop.
    - A switch shows three notes between On and Off.
    - A function that takes music wraps the next three notes.
    - A `\once \override` goes before its notes, beamed when it is about
      beams.
    - A Scheme-built post-event often relies on the score's own machinery
      (a box registry), so its example is `\null`, with the notation in a
      comment for the user to try.
  - Checked on `as-the-wind3`: wind tones 1, 0.75 and 0.5, slap tongue,
    feathered beams, caesuras, trills, time fields and boxes. Every
    generated example engraves in the score's context.
- **Legend examples take no time.** A `\score` in markup is interpreted
  like any other. Without a guard, an example of an entry that has a sound
  would add a cue at 0 s. `\pondside-legend-item` sets `pondside-in-example`
  while it draws, and the timing listener (`TimingDump`) writes no rows
  then.

### Arranging the legend (2026-11-01)

The legend stays a table: rows of example | name and meaning. File ›
Arrange Legend (␣ f a, or Score Setup › Legend › Arrange on Page) turns on
handles on the legend's pages; ⎋ ends it.
- **What is written.** Everything lives in `front-matter.ily`:
  - the table in the legend's `\paper`: `pondside-legend = #'((x . 0) (top
    . 0) (example . 40) (gap . 7.5) (text . 0) (row-gap . 4) (scale . 1))`.
    That is the offset from the left margin and below the heading, the example
    column, the gap, the meaning column (0: to the right margin) and the
    space under each row, all in mm, plus the examples' scale;
  - per row, an optional `\pondside-example #'((left . 3) (right . 2)
    (scale . 1.2))` before the example: a crop in mm of the example as
    engraved, and a scale times the table's.
  The first arrange replaces a file's older definitions
  (`FrontMatter.upgradeEdits`) and the `\markup \vspace #1` spacers
  between rows, which row-gap replaces.
- **Cropping is a real clip.** In the PDF it is PostScript `rectclip`
  (`embedded-ps`). In the canvas SVG it is a `data-pondside-clip` group
  whose first `pondside-clip:` link names the rectangle;
  `EngravedPage` gives the graphics inside it a `clip`, and the renderer
  clips them. 2.26 no longer dispatches `embedded-svg`, so an SVG
  `clipPath` isn't possible.
- **Where things are.** In SVG output only, each row leaves invisible
  `pondside-legend:` links (`full`, `example`, `words`, `row`, `line`) that
  `EngravedPage.markers` collects. `LegendArrangement` (portable) builds
  the rows from them, finds the handle under the pointer, and solves a drag.
- **Handles.** The table moves (x, top). The meaning column's left edge sets
  the example column, its right edge the meaning column (dropped on the
  right margin: back to "to the margin"). The space under a row sets
  row-gap, with the next row following the pointer. An example's edges crop
  it; its corner scales it, and ⌥ scales every example.
- **Snapping** (⌘ while dragging turns it off): sides to the margins, a
  centre to the page's centre or thirds, edges to other rows' examples.
  The guides show while dragging.
- **While dragging** the affected music is drawn moved or scaled, and what a
  crop hides is veiled. On release it is one undoable edit, and the preview
  stays until the engraving replaces it.
- **Dragging again before the engraving lands** starts from the preview,
  not the old page: `LegendArrangement.Sheet.applying` applies the committed
  moves to the rows, so the handles sit where the last drop left them and a
  second drag adds to it instead of repeating or losing the first.

### Hints for the legend and the cover (2026-12-04)

- **Arranging** replaces the hint bar with what each part does under a
  drag, as icons: ✥ table, ⇹ column edge, ↕ row gap, ⇤⇥ crop, ⤡ scale
  (⌥ all), ⌘ no snap, ⎋ done. With the legend mostly in view, the bar
  offers ␣ f a "✥ drag the legend".
- **Cover image.** File › Draw Cover Image… (␣ f c) opens Ask Agent on
  `front-matter.ily` with the request begun ("Draw a cover image on the
  cover page…"); the lilypond skill says where the drawing goes. It is
  offered as ✨ in the hint bar while the cover fills the view, and as a
  button on Score Setup's Cover Page.

### User manual (2026-12-04)

Help › Pondside Manual (␣ h m) opens `PondsideUI/Manual/manual.html` in a
window of its own (WKWebView, Pondside's palette, a contents sidebar with
search). Its last chapter, every command and its keys, is written from
`CommandCatalog.standard` when it opens, so it can't drift from the keys.
Change the manual's prose with the feature it describes.

### Panel (HIG)

- **Pattern.** A utility panel, not a sheet, because people change a staff
  and watch it re-engrave. It is non-activating until a text field is
  clicked, and Esc closes it.
- **Writes.** Text fields write on Return or when they lose focus, never
  per keystroke, because each write is an edit and an engraving.
- **Show in Source.** A staff row's file and line jump to its `\new Staff`.
  The cover's button goes to the root's `\header`; the other pages' go to
  their part of `front-matter.ily`.

### Not built

- Adding, removing or reordering staves.
- Parts with transposition.
- Page numbering that restarts at the score.
- A template picker for the cover.
- MCP/CLI tools for Score Setup. Agents follow the skills' description of
  these files instead.

---

## 12. Agents: choosing opencode's model, stopping, provider errors (2026-10-31)

- **Model.** Settings shows a Model pull-down when the agent is opencode.
  - It lists what `opencode models` prints for the providers the user has
    set up (about 0.8 s, read in the background), grouped by provider. A
    provider with many vendors, like OpenRouter's 363 models, gets one
    submenu per vendor.
  - The choice (`Pondside.opencodeModel`) goes into the
    `OPENCODE_CONFIG_CONTENT` Pondside already passes, as `"model"`. That
    covers both `opencode acp` (lens requests) and `opencode run` (patch
    migrations); the ACP session reports it as its current model.
  - A user's own `OPENCODE_CONFIG_CONTENT` still wins. Changing the model
    starts a new conversation. "opencode's default" leaves the choice to
    opencode's config.
- **Agent status text.** Patch requests, graphics requests and patch refactors
  derive their activity text from the active request and progress model.
  Finishing, failing or stopping a request removes its animated ellipsis;
  a pending score engraving shows its own “Engraving the change...” activity.
  Playback and mix rendering keep their separate progress indicators.
- **Stopping.** Edit › Stop Agent (⌘⌥., enabled only while an
  agent works), and a Stop Agent button in the status bar beside what the
  agent is doing.
  - A lens request is interrupted with `session/cancel`; the conversation is
    kept. A patch migration's process is ended.
  - Files already changed stay changed; `␣ e z` puts them back.
- **Work in progress on the page.** While a lens request runs, the region
  the agent was asked about (the selection's outline when it was sent)
  shows the agent at work.
  - **Pattern** (HIG Progress indicators, Loading): an indeterminate
    indicator on the content it describes. Not a blur or dim: the music is
    content, and blurring or dimming a region is the modal sheet idiom,
    which would hide the very passage the user is waiting to see change.
  - **The outline.** The selection's own accent outline, on a layer above
    the page (`PageView.workLayer`), breathes slowly between full and 30%
    opacity, 1.1 s each way. Only the layer animates, so the page never
    redraws per frame. It survives the agent's own re-engravings.
  - **The spinner.** A 20 pt spinner capsule (`WorkBadge`) sits on the
    outline's top-right corner. A labelled capsule above the region was
    tried and covered the staff above it, so the words moved to the status
    bar, the tooltip and VoiceOver. Clicks go through it.
  - **Settings.** Reduce Motion: no pulse, a dashed outline instead, so
    "working" still differs from "selected". Increase Contrast: a heavier
    line and fill, pulsing only down to 55%. Reduce Transparency changes
    nothing, because the capsule is solid chrome. These are re-read when
    the display options change.
  - **VoiceOver.** An announcement when work starts, and the capsule is a
    labelled progress indicator. Both fade out (0.2 s; none under Reduce
    Motion) when the request ends or is stopped.
- **Provider errors.** When a provider refuses (free usage limit, no
  credit, bad key, rate limit), opencode 1.19 logs `level=ERROR … message="stream
  error" session.id=… error.error="…"` and sends nothing over ACP: the
  `session/prompt` never answers. Checked on 2026-11-01: big-pickle's free
  limit; `opencode run` behaves the same.
  - `OpencodeLog` follows `~/.local/share/opencode/log/opencode.log` from the
    moment a request is sent and finds the working model's error for that
    session, ignoring `small=true`, the session-titling model. The request
    fails within about 1.5 s, and its turn is cancelled.
  - The message says what to do, for example "opencode's free usage limit is
    reached for this model (opencode/big-pickle). Choose another model in
    Settings (⌘,)…". It appears in an alert with Open Settings, not in a
    status-bar flash.
  - Silence with no tool running for 3 minutes also fails the request, with
    the log's path.

---

## 13. Pitch collections (2026-11-06)

A pitch collection is a set of pitches shown at one moment on a staff, for
the harmony or scale of a passage (an electronics part's, or an
improvisation's). It began as a score's own `\collection` (the
lilypond-electronics-staff library); it is now Pondside's.

### Decision: zero time, in the voice, laid out by the kit

- **Source.** `c'4 \collection { e' g' bes' } d'4`: the command stands
  between two events of a voice, or splits a skip (`s4 \collection { … }
  s4*3`). Its notes carry no durations. The `.ly` stays the only state.
- **It takes no time.** The kit makes it a chord of length zero in a voice
  of its own (`\new Voice` from inside the music, so it stands beside the
  staff's own note at that moment instead of joining its stem). Only its
  start is anchored: the moment where it is written. The measure contract,
  the lens and every editor duration rule treat its body like a grace's
  (`LensContext.collections`, also in `graces`).
- **Layout belongs to the kit** (`PondsideLexicon/Core/Lexicon/kit/
  pondside-collections.ily`). Each head's `X-offset` puts it after the heads
  and accidentals before it, `collection-gap` apart, so the notes keep their
  distances whatever the spacing around them. The hidden stem's `X-extent`
  is the whole row, enclosure included, so spacing makes room for it (and a
  score's graphics can find collections by it). A collection whose moment
  has another voice's note starts after that note. Stacked layout places
  heads as a chord with its stem up and accidentals in columns.
- **Accidentals from the pitch alone.** The voice sets `nullAccidentals`,
  so LilyPond's accidental engraver neither prints nor records the notes:
  the key, earlier notes, the accidental style and later notes are all
  untouched. The head stencil draws the pitch's own sharp or flat; anything
  else is natural. The bug this replaced: a collection was a chord in the
  bar, so D after an earlier D♯ got a natural and the D♯ beside it nothing.
- **Links and sound.** Each made note keeps its source note's `origin`, so
  every head links to its own pitch (the old function dropped it: clicking
  a collection gave no link). Zero-length notes make no MIDI.
- **`\relative`.** A `to-relative-callback` reads the notes one after
  another and continues from the last, as the CST does, so editing keeps
  octaves.
- **Display options** are `NoteHead.details` (heads, enclosure, layout,
  gap): Engraving Settings › Collections writes them in the root's `\Score`
  context; a staff's `\with` can override. Details need no new context
  property, so they compile on 2.24 and 2.26 alike.
- **Inclusion.** Every generated `lexicon.ily` contains the kit (written
  in, not included from the app, §0); inserting
  or pasting a collection writes `lexicon.ily` and its `\include` when
  missing. A score's own later `collection` definition still wins (see
  as-the-wind3's migration note).

### Editing (`PondsideCore/Editing/Collections.swift`)

| Key | What |
|---|---|
| `k` (Space a o) | an empty collection at the moment the selected music starts, on the score's collections staff (`CollectionStaves.collectionStaff`: the staff whose music holds the most collections, else one whose declaration has `\collectionStyle`, else one named for electronics/tape; none: the selection's own), selected (the line shows where; the lens opens once a note is typed); a–g fill it (nearest octave, `=` `-` for sharp and flat; no rests, no durations). A moment inside a note there moves to where it ends. A click on a staff (no selection): where the click falls |
| `k` at a collection | the next one, at the first note column the latest engraving shows clear of this one's right edge (`CollectionFollow`); notes typed since that engraving are extrapolated from the engraved ones' spacing, and a collection it doesn't show yet is placed by its moment and an estimated width. Nothing to measure (no engraving, or it runs off its system): the input duration later |
| `r` | repeat it at the first note column clear of it, as `k` (a moment inside a note moves to where the note ends, said in the status bar) |
| `i` | invert the whole collection (any of its notes selected) |
| `⌥←` `⌥→` | move it by the input duration |
| `⌥⇧↑` `⌥⇧↓` | move it to the staff above / below at the same moment (`CollectionStaves`: each staff's first music variable, from Score Setup's staff scan); across files it is one undoable structural change. While typing into it, typing goes on there |
| ⌘C ⌘V | copy as `\absolute { \collection { … } }`; paste after the selection, or the input duration after a selected collection |
| ⌫ | with all its notes selected, the whole collection; the event before it in its voice (else after) is selected, so the lens follows |

Moments come from the voice's managed bars (`\pondsideMeasure`: bar starts
from the root's shared definitions, bodies padded), else the voice read in
order; `<<` inside a bar is refused. A skip is split (`s4*49` → `s4*2 … 
s4*47`), a padded bar gets a skip before the collection, and a following
event that inherited its duration gets it written. Every collection edit
re-parses and restores every other note's absolute pitch (relative chains),
then collapses to one minimal replacement. Stepping a collection note
ignores the key; `=` `-` `0` set its pitch directly; a note typed after a
collection takes no accidental from it (`entryAccidental`, the lens writer).

A dashed line in the accent over the system marks where the selection starts in
time: a collection's anchor, else its first event's moment
(`MomentMap`, PondsideEngrave, built off the main thread once per
engraving). It is placed on the latest engraving between the note columns
around that moment, so a move, repeat or new collection shows before the
engraving that prints it; a click places it from the clicked glyph's
moment (a lookup) before the source is consulted. Its time stamp is in the transport. While a collection is
selected the lens points at the line's system, beside the line, not over
it. A collection `k` made that the selection leaves still empty is removed
("Remove Empty Collection", its own undo step; the new selection stays).

### Transport (`PondsideUI/TransportView.swift`)

A HUD-style floating control over the score pane (HIG: a panel-like
control on glass over content, not a toolbar): top right by default,
dragged by its background anywhere in the pane and remembered there
(`transport.offset`), with a soft shadow; `GlassView` turns solid under
Reduce Transparency. Its controls refuse first responder, so typing stays
in the score. From left: the two recordings as icon toggles (♪ the mockup,
waveform the mix with the patch's electronics; the chosen one in the
accent, so the colour still means "selected"), play/pause, stop, the time
stamp and a slim timeline. The stamp (`ScoreClock`: bar, beat, clock time
from the timing log) shows the selection's start when nothing plays and
the head when playing or paused. Tooltips carry the keymap's shortcuts
(⌘⇧P, ⌘⌥P, ⎋ stops). Pausing keeps the head on the page; ⌘⇧P/⌘⌥P on the
paused recording resume it. Switching recordings while playing continues
at the same time in the other (they share their timing); one not rendered
yet is refused with the reason, the other playing on. A click on the
timeline seeks, or when stopped starts there.

**In the lens.** The lens's renderer (swift-sheet-music, after MuseScore)
hangs a grace on the next note of its voice and drops graces with none, so
collections written as graces vanished from a staff of skips. The writer
(`MusicXMLLensWriter`) now draws a collection as the page does where it can:
each note a stemless, unbeamed 128th taken from the skip after it (or
borrowed from a rest right after it, which is then written by length alone,
since a `<type>` would give the time back). Sharps and flats always show,
naturals never. In a bar holding a collection every skip is a hidden chord
(`LensGraceHost`), so each collection stands at its moment instead of
packing against the last. A collection with no time after it (right before
a note) stays graces leaning on that note, small and stemmed. The adapter
hides the hosts, strips the stems and beams, and skips both when it counts
a voice's chords (`LensTimedCollectionNote`, `LensGraceHost`). Collection
notes are selectable either way (a note, or a `GraceNoteID` for graces): a
click selects the note's source, the lens marks the selection while `k`
and a–g fill a collection, and ←→ step through its notes.

### Timing and SuperCollider

The dump writes `cnote` rows (staff, MIDI, index), so a staff's own note at
the same moment is never part of its collection (as the old group-based
reading allowed); `Collections.find` still reads older logs' groups.
`pondside mockup` writes `renders/<name>.collections.scd` (`~collections`,
every staff's, each an Event; `~collectionsOn['staff']`) and the engine
loads it after the cue list. A collection edit changes the playback
signature (it is custom music), so the file follows every edit.

**Labels on the page** (View › Show/Hide Collection Indexes ⌘⌥I, Show/Hide
Cue Times ⌘⌥T; app-wide, display only). `ScoreAnnotations` (Engrave) puts
`ec[i]` under each collection, `i` counting that staff's collections in
score order (`~collectionsOn[staff][i]`, so `~ec[i]` for the patch's
`~ec`; with collections on several staves, a staff other than `elecUp` is
named, `elecDown[2]`), and each cue's mockup time (`1:04.9`) over its box.
Both hang on the glyphs linked to the `cnote`/cue rows' source positions,
from the latest timing (the mockup's, once rendered). File › Export › Export Mockup
as WAV… (chord `fv`) copies `renders/<name>.wav`.

### Not built

- A collection beamed across by the staff's own beam: allowed, untouched.
- A collection at the very end of a bar in a voice with no note in that
  bar: the lens has no time to give it and the renderer no note to hang it
  on, so the lens doesn't draw it (the page does).
- Names (`\collection #'opening`) for the patch: indices shift when one is
  inserted earlier.

## 14. Cues from the keyboard (2026-11-09)

`q` puts the next electronics cue at the moment the selected music starts,
the way `k` places a collection: `s4*0\ecue "N"` on the voice the score
keeps its cues in (`CueStaves.cueVoice`: the music variable holding the most
`\ecue`s, else one named `…Cues`, else the collections staff), with N one
past the highest numbered cue. A skip there is split; before an event with
no written duration, that event gains its own (the `s4*0` would otherwise
lend it `4*0`). A moment inside a note moves to where the note ends. A cue
already at that moment is selected instead of doubled. The old chord
(Space a q) is gone: `add.cue` has only the key.

Cue selections support ⌘C, ⌘X and ⌘V on the score, including Command-clicked
sets in one voice. Copy stores a LilyPond fragment with the relative gaps
between cues; paste places the first at the selected music's start on the cue
voice, retaining those gaps and the `\ecueToCaesura` variant. Cut retains labels
and patch-handler identity; labels still present when pasted get fresh numbers.
A cue already at a destination moment refuses the entire paste, including when
a sounding note forces placement to its ending. Pasting a single `\ecue` command
copied from source works too. No handler code travels on the clipboard.

Delete and Cut hide cue boxes immediately; paste and `q` show numbered cue
annotations until engraving replaces them. Cue previews follow source changes,
so undo restores removed boxes, hides pasted annotations, and redo restores
those annotations before engraving. Edits and their inverses preserve the
LilyPond source byte for byte through the existing undo system.

LilyPond links a cue's box to its `\ecue`, so a click selects
`\ecue "N"` (`SyntaxTree.cue(at:)`); ⌫ deletes it, and the `s4*0` that
carried it when nothing else (`\edesc`, a dynamic) rides on that skip
(`ScoreEditor.deleteCue`); deleting renumbers nothing. `q` numbers a new
cue in score order (`CueStaves.label(at:trees:)`, `insertNext`): after
the last numbered cue it is the next number; before numbered cues it
takes the number of the first one after it, and every cue numbered from
there moves up by one in the same edit. The patch follows at once
(`HandlerSync.renumber`): each block's id and every `\cueN` symbol take
the new number, so the composer's code stays with its cue, and the new
cue's stub goes before the block of the cue after it; one undo takes back
the score and the patch (`HandlerSync.unrenumber`). Numbers already out of
score order around the new cue: it is numbered last. Otherwise the patch
gains a new cue's stub, and comments out a deleted cue's handler, at the
next mockup (`HandlerSync`, docs/SUPERCOLLIDER.md). With the patch pane open and the
LilyPond source pane not, the click also puts the patch's caret on the
first line of the cue's handler: its `// @pondside cue` header, else a
handler written outside the markers (`HandlerSync.handlerLine`), opening
the score's patch if the pane shows another `.scd`. With the source open,
the source keeps the link.

## Appendix A. Corrections to the brief (decided 2026-10-27)

1. **No MusicXML export from LilyPond.** Mockups go through LilyPond's
   MIDI (§3).
2. **Leader chords:** Space is the leader in the score (⌥Space anywhere),
   because `a`–`g` enter notes. LilyPond syntax typed into the score is the
   fast path.
3. **Sub-100 ms compiled feedback** is impossible; perceived latency is met
   instead (§5).
4. **Core Graphics into Core Animation, not Metal.** Revisit only if
   profiling asks for it.
5. **Automatic commits never touch the user's repository.** Built as
   `ShadowHistory`: a git repository per score under
   `~/Library/Application Support/Pondside/History` (its work tree the
   score's folder, so nothing is written into the project, not even a
   `.pondside/` folder, and no consent is needed). A checkpoint follows 30 s
   after the last save, on open/close, and every 30 s while open;
   scanning and Git run in the background. `pondside history` lists, shows and
   restores, and File ▸ Revert to Checkpoint… (`␣ f h`) checkpoints the
   current state, then restores a chosen checkpoint as one undoable edit.
   Both agents can inspect the same history through read-only MCP tools:
   `history_list`, `history_read` and `history_diff`. They list revisions and
   saved paths, read earlier text (including files since deleted), and
   compare checkpoints or current disk contents. They never restore files
   or use the user's repository. New snapshots cover authored project text,
   including the patch, custom dependencies and notes, with additions and
   deletions; `ProjectHistoryFiles` excludes binaries, generated outputs and
   Pondside configuration (docs/API.md, "Checkpoint contents"). Old snapshots
   remain intact. Edits inferred from history retain the agent's normal
   scope and contract checks.
   Checkpoints need a git that runs (`ShadowHistory.workingGit`: on macOS
   `/usr/bin/git` is only a stub until the Command Line Tools are
   installed); without one nothing is kept and the command is greyed, with
   a tool tip saying why, so the menu never promises a safety net that
   isn't there.
6. **Autosave races:** content-hash ownership, atomic writes, minimal-diff
   merges, and a conflict sheet with recovery files.
7. **`\ecue`, not `\cue`** (LilyPond already has cue notes). Timing comes
   from a LilyPond listener, not from parsing tempo out of the CST.
8. **Shortcuts:** they avoid macOS conventions. Workspace save is `⌘⌥S`;
   `⌘/` is the context overlay in the score.
9. **Hold-⌥ reveal:** arms only on a bare ⌥ held 500 ms.
10. **Canvas text fonts:** see §9.
11. **Install location:** Pondside › Install Command-Line Tool… links
    `pondside` into `~/.local/bin` (no admin rights) and says how to add it
    to `PATH`.
12. **Licensing and intent.** Pondside is academic research software,
    released open source. Its dependencies run as separate processes (LilyPond
    GPL-3, SuperCollider GPL-3) or are MIT (SwiftTerm, swift-sheet-music).
    Because they are not linked into the binary, GPL-3 does not propagate.
    The licence for Pondside itself is TBD by the author; candidates are MIT,
    Apache-2.0 and GPL-3 (for full copyleft compatibility).
13. **Muse Sounds from the CLI:** silence detection and the fluidsynth
    fallback are mandatory, and both are built.
14. **Over-specified brief items** (gradient budget, music font, layout
    presets) are defaults, not acceptance criteria.
15. **Glass on macOS 14 vs 26:** see §9.
16. **Toolchain detection.** Each external tool is found by the same
    strategy: check PATH, then check the platform's default application
    directories, then honour the `pondside.toml` override. The installer's
    own copies (Appendix A.17) live in
    `/Library/Application Support/Pondside/Toolchain` (`BundledToolchain`
    in `Toolchain.swift`, origin `.bundled`): its LilyPond is a candidate
    right after `PONDSIDE_LILYPOND`, and `ToolchainDetector.select` still
    picks by the score's `\version`; its fluidsynth and SoundFont are used
    before any on PATH and whenever no SoundFont is configured.

    | Tool | PATH name(s) | Default location (macOS) | `pondside.toml` key |
    |---|---|---|---|
    | LilyPond | `lilypond` | `/Applications/LilyPond.app/…/bin/lilypond` | `lilypond.path` |
    | sclang (SuperCollider) | `sclang` | `/Applications/SuperCollider.app/Contents/MacOS/sclang` | `supercollider.path` |
    | MuseScore | `mscore`, `MuseScore4` | `/Applications/MuseScore 4.app/…/mscore` | `musescore.path` |
    | FluidSynth | `fluidsynth` | Homebrew: `/opt/homebrew/bin/fluidsynth` | `fluidsynth.path` |

    **Why not bundle SuperCollider (like Sonic Pi)?** Sonic Pi bundles
    scsynth only, because it never runs sclang — it has Ruby as its own
    language layer. Running real `.scd` patches requires sclang *and*
    SCClassLibrary, and sclang links about 500 MB of Qt. A Qt-less sclang
    (`SC_QT=OFF`) would be small but drops `Window`, `Pen` and the rest of
    the GUI classes, so patches that draw would fail. The installer
    downloads the official, notarized SuperCollider.app instead.

    **Portability.** The portable modules (everything below `PondsideUI`)
    already build and test on Linux. The detection logic uses only the
    standard library; platform paths are injected from above the seam. A
    future Linux or Windows headless build would supply different defaults
    to the same code.

    **Graceful degradation.** When a tool is absent:
    - The SC pane shows: *"SuperCollider not found. Install it from
      supercollider.github.io, or set `supercollider.path` in
      pondside.toml."* The rest of the app is unaffected.
    - `pondside mockup` falls back from MuseScore to FluidSynth; if both
      are absent it exits with an actionable message.
    - `pondside cues` and `pondside check` need only LilyPond.

17. **The installer (decided 2026-10-29).** `scripts/make-installer.sh`
    builds `.build/Pondside-<version>-<arch>.pkg`, a standard flat package
    (`pkgbuild` components, `productbuild` with
    `scripts/installer/distribution.xml`). Installer.app shows welcome,
    licence and conclusion pages and a Customize pane of checkboxes:

    | Component | Default | Contents |
    |---|---|---|
    | Pondside | locked on | `Pondside.app` in `/Applications` (not relocatable, so Installer never "upgrades" a developer build elsewhere) |
    | LilyPond | locked on | pinned (`versions.env`) in `Toolchain/lilypond-<v>`: on Apple silicon built from source by `build-lilypond.sh`, on Intel the official tarball |
    | Command-line tool | on | links `/usr/local/bin/pondside` |
    | FluidSynth + SoundFont | on | static universal fluidsynth (`build-fluidsynth.sh`) and GeneralUser GS |
    | SuperCollider | on unless installed | downloaded at install time |
    | MuseScore Studio | off | downloaded at install time; Muse Sounds still needs Muse Hub |

    **Gatekeeper.** The package and app are ad-hoc signed (or unsigned),
    not notarized. A downloaded `.pkg` is quarantined, so the user opens it
    once with System Settings → Privacy & Security → Open Anyway (on
    macOS 15 Control-click → Open no longer bypasses Gatekeeper). Files
    Installer writes carry no `com.apple.quarantine` flag, only
    `com.apple.provenance`, so `Pondside.app` then opens without a prompt.
    Checked 2026-10-29 on macOS 15.2: a quarantined package's ad-hoc-signed
    payload launched with no Gatekeeper evaluation. A Developer ID
    certificate and notarization would remove the one remaining step.

    **What was measured.** Homebrew's fluidsynth targets the build machine's
    macOS (15), and FluidSynth publishes no macOS binaries, so the installer
    builds one: FluidSynth (`osal=cpp11`, no glib) and a codec-free
    libsndfile linked statically, universal, macOS 14 minimum, 2.2 MB,
    system frameworks only. LilyPond 2.26.0's official arm64 tarball requires
    macOS 26 (it calls `strchrnul`); its x86_64 tarball needs 10.15 and
    under Rosetta engraves about twice as slowly (0.56 s against 0.29 s
    for `Tests/Scores/invention.ly`). So `build-lilypond.sh` runs
    upstream's own release scripts (`release/binaries`) with
    `MACOSX_DEPLOYMENT_TARGET=14.0`: a native build, macOS 14 minimum,
    system libraries only, which engraves `invention.ly` to SVG faster
    than Homebrew's on the same machine. It takes about 30 minutes, once
    per LilyPond version, on the machine that builds the package; users
    only receive the result. One local patch: Python's configure is told
    to ignore `libintl.h`, because clang searches `/usr/local/include`
    and a leftover Intel Homebrew there broke the link. The script and
    `make-installer.sh` both refuse a binary that needs a newer macOS or
    a non-system library. The build is not byte-reproducible, so it is
    cached in `.build/installer` rather than pinned by checksum; hosting
    it as a release asset would let `make-installer.sh` fetch it pinned.
    Installed LilyPond is about
    130 MB; the package is about 115 MB.

    **Downloads at install.** `fetch-app.sh` pins each disk image's URL and
    SHA-256, checks the app's Developer ID team (SuperCollider
    `HE5VJFE9E4`, MuseScore `6EPAF2X3PR`), and copies it to
    `/Applications`. A failed download is logged to `/var/log/install.log`
    and never fails the installation; Pondside reports the missing tool
    when a feature needs it.

    **Licences.** LilyPond is GPL v3 and ships its own and its libraries'
    licence texts; FluidSynth and libsndfile are LGPL v2.1, linked
    statically (relinking is possible from the published sources and
    `build-fluidsynth.sh`); GeneralUser GS's licence asks for a local copy
    rather than a link to its author's downloads, which is why it is
    bundled. The licence page is generated from these texts. Pondside
    itself still needs a `LICENSE` file (A.12).

    **Uninstalling.** Delete `/Applications/Pondside.app`,
    `/Library/Application Support/Pondside/Toolchain` and
    `/usr/local/bin/pondside`.

### Input queue, general requests and performance deployment

Unmetered entry builds a proposed CST and a real LensScoreWindow for each
keystroke on a worker, then hands that model directly to the lens. There
are no ghost notes. MusicXML parsing and layout run on a serial actor with
a measure cache and a small recent-layout cache; selection-only changes
reuse the displayed layout. Revision checks discard stale layout results.
A separate worker coalesces coordinated source commits; unmetered deletion,
pitch and duration changes use this same proposed-CST pipeline as insertion.
Neither disk writes nor LilyPond engraving block the proposed notation.
Committed-source lens windows also prepare on a serial actor, with cancellation
and source/file/selection revision guards. The lens presentation path only retargets a
cached window or presents a prepared one; it never builds a timeline/XML or
checks the shared-measure contract. Cache validity uses immutable CST identity,
and a new engraving alone does not discard it. Indexed event and chord-member
lookups keep ordinary selection changes local. Managed timeline traversal
indexes wrapper starts and event counts instead of repeatedly searching all
wrappers. Queued arrow presses survive preparation at a window edge; Escape
cancels a pending opening. MusicXML parsing/layout retain their separate actor.
Collection discovery is part of each immutable CST, with binary event lookup;
selection never rediscovers collections. Page-anchor timing uses a separate
cached worker, with one lexical context index per voice timeline. The lens's
music surface is unchanged during navigation: prepared source-to-item geometry
drives a native selection overlay, including collection graces. Scrolling only
follows a target outside the comfortable visible area, without a key-by-key
animation. Source/page highlighting and RPC selection feedback follow after a
short navigation pause. Mode controls and footer text update only when their
values change, and intermediate TextKit carets during an edit never reconfigure
the lens. Open-lens pitch, octave, accidental and duration commands prepare their
source, local length check and lens model on a worker. Queued intentions resolve
against each predecessor's accepted source without waiting for autosave or
engraving; undo registration still occurs with the accepted source change.
Known minimal replacements compose the page offset map immediately while a
background diff compacts it. Syntax and cue decoration coalesce after input.
Contract-audit freshness compares retained CST identities instead of hashing
every project file for each built-in note edit; the audit itself stays on its
background worker.
Note undo/redo in both input modes restores exact source revisions and
explicit before/after selections through the same provisional-CST pipeline.
Actions register with NSUndoManager as soon as a draft is prepared; inverse
registration remains synchronous during undo/redo, while persistence remains
independent. History waits for CST preparation, never for queued disk writes
or engraving. Cursor mode and selection are restored with the source, rather
than mapped through a replacement spanning meter definitions and music.
Ordinary typing in Source retains TextKit undo. Navigation, closing and
termination still wait for queued source edits; the .ly text remains the
only durable score state. Metered/unmetered is
an input preference and never changes time-signature visibility. A break
pulse represents a net change from the displayed engraving and disappears
immediately if that change is undone, including before the deferred write.
These follow HIG Loading and Motion: show feedback immediately, keep the
editing loop responsive, and use no motion when Reduce Motion is enabled.

**Overflowing systems.** With `\autoLineBreaksOff` the systems are the
user's, and one with more than fits runs into the right margin: LilyPond
widens a line it cannot fit rather than squeeze its notes past their
minimum distances. No spacing setting narrows it. Lowering
`Score.SpacingSpanner.spacing-increment` (or `packed-spacing`,
`strict-note-spacing`, `shortest-duration-space`) changes the ideal
distances, which an overfull line no longer uses; on 2.26 a forced line 44
staff spaces too long stayed exactly as long at increments 1.2 to 0.1. So
Pondside never edits spacing or breaks for it. `SystemOverflow` finds such
systems on the engraved pages (the right edge most staves share is the
justified line's end; staves past it overflow; legend pages and
ragged-right scores, with no shared edge in the outer quarter of the page,
are skipped) in the render's own background step, with the SVG parsing, so
note entry never waits for it. The page tints the overrun red past a rule at
the margin with its amount ("+8.9 mm"), passive like the edit-rejection
notice; the status bar says once which system and how far. `check` (CLI,
MCP, the app's document state) lists them as `overflows`.

`s` runs the same slur toggle as Space a s: selecting the full span again
and repeating either command removes both endpoints. A slur can also be
selected on its own: click its curve on the page (LilyPond links a slur to
its `(`; slurs are hit on their drawn outline, not their bounding box, so
empty staff under a slur still sets the insertion point) or in the
Notation Lens (the renderer's curve hit test; the lens outlines the slur,
since its renderer tints only notes and text). The selection is the
opening mark in the source, so selecting `(`, `)`, `\(` or `\)` in the
source pane is the same selection. Delete then removes both marks
(`ScoreEditor.removeSlur`, which follows the slur's voice to its matching
close) and selects the opening note; the slur's ink is hidden at once,
before the engraving lands.

Every other mark works the same way (`ScoreEditor.mark(at:)` and
`removeMark(at:)`): LilyPond links an articulation, dynamic, hairpin,
fermata, tie or text script to its own post-event, so a click on it (on the
page, or on a dynamic, hairpin, articulation or fermata in the lens) selects
that post-event and Delete removes it. A hairpin takes its `\!` along (not a
dynamic that ends it), a manual beam its `]`, and a `-\tweak` just before a
mark goes with it. A time signature links to its `\time`: Delete removes it
from the music, or, with shared measures, returns the bar it began and the
following bars in the same meter (up to the next change) to the meter
before it (`StructuralEditing.planMeterRemoval`), with the same length
checks, and LilyPond probe for function-generated bars, as Add Time
Signature. The first bar's meter has nothing to return to and is refused. Escape in a lens with
a note selection moves to cursor entry after the last selected note; a
second Escape closes it. Footer hints reflect the current Escape action.
This changes selection/presentation only, without editing source or waiting
for engraving. Dismissing during queued input suppresses late automatic
reopening; the next edit or explicit open can show the lens again.

`=`, `-`, and `0` toggle visible sharp, flat, and natural accidentals on
selected notes. With the entry cursor they arm that accidental for the next
pitched note. Compact `♮ 0`, `♭ -`, and `♯ =` hint groups sit beside the
meter control; a border and semibold key highlight the armed group without
changing focus or animating. At narrow widths the mode switch keeps its
icons and tooltips while dropping labels, avoiding overlap with these
keyboard hints. With no accidental armed all groups stay
unhighlighted. Opening the lens on an empty measure starts entry, so those
keys arm its first note rather than attempting to edit the placeholder.
Unarmed entry inherits the last accidental for the same pitch and octave
in the current measure, falling back to the key signature at each new
measure. Explicit signs
write LilyPond `!`, and the lens emits those signs even when the key or an
earlier note makes them redundant. The adapter carries those source display
marks into layout as user accidentals; unforced notes retain automatic
suppression. The layout cache includes that explicit-display intent.
Toggling a visible sign off restores the
contextual pitch, preventing an automatic accidental from reappearing.
Option-arrow pitch changes remove explicit display marks and retain normal
LilyPond accidental suppression. `-` is exclusively the flat key; directed
articulations remain available through `^` and `_` prefixes.

The graphics request line opens before drawing dependencies and section
timing are expanded. A frozen source/engraving/selection snapshot prepares
the complete agent context on a worker; unchanged openings reuse that task.
Only the detail label updates when preparation completes, preserving the
typed request and focus. Endpoint lookups request musical context only,
without repeating drawing expansion. Source, selection and engraving
revisions are checked again before submission. Mode availability uses a
cheap CST target check, deferring notation XML/layout until that mode opens.

Ask Agent is an explicit document sheet, appropriate for a deliberate
project request with target/file choices (LilyPond, SuperCollider, or Both:
the score's agent, then the patch's agent following it, one undo for the
two). Its segments and file menu have fixed widths, so switching tabs never
resizes the sheet. It is separate from the transient lens. Deploy Patch is
one sheet that stays open from choosing a build to its result (HIG: a
progress page, not a status-bar flash that ends before the result appears):
name the repository, watch it build, then review and publish in place. Neither sheet opens during note
entry. The exported player uses opaque dark chrome and vector score cards,
with two systems visible and a large number-only cue badge. It has no
frequent scrolling animation or translucent score surface, so Reduce Motion
and Reduce Transparency do not introduce a second performance path. All
controls retain accessibility labels; the score remains uncoloured.

Saved performance builds are explicit export artifacts, retained under
Pondside/Deployments with a receipt and publication checkpoints. The review
sheet offers local testing, publication or keeping the build for later;
opening Deploy Patch again offers saved builds before making a new one,
and deletes one or all of them after a destructive confirmation.
This follows HIG explicit-action sheets without adding confirmation to
ordinary editing. Finder opens only through an explicit reveal control.
The local and released player share a per-launch sound-inventory check.
Healthy sounds mean no network; missing files are restored before audio
starts. No installer or privileged directory write is needed. A local
build has adjacent repair archives; the released copy uses release assets.

The review keeps the public-publishing decision and local-test controls in
one native sheet. Its text explains what will be shared and how to return;
the saved filesystem path is behind Show Saved Build in Finder, rather
than consuming the sheet with a wrapped path. The device-code sheet uses
selectable, centered monospaced text. These use native controls for system
appearance/accessibility and require no transient animation.

### Codex and per-refactor agent choice

Settings discovers Codex alongside Claude Code and opencode, retaining the
existing Automatic priority before falling back to Codex. Codex uses exec
JSONL and explicit thread-ID resume, with native writes blocked and source
changes routed through role-scoped, contract-checked MCP tools.

The explicit patch refactor sheet includes a native Agent pop-up and a
short scope hint. It defaults to Settings and can override the agent for
that one refactor without changing preferences. Uninstalled options remain
visible but disabled. The primary button names the current choice, and No
Agent / Refactor Only leaves manual work marked. Native controls preserve
keyboard and accessibility behavior without additional animation or focus
changes (HIG sheets, choices and feedback).

## 15. Hairpins and expressions from the keyboard (2026-11-09)

`<` and `>` toggle a crescendo / decrescendo hairpin over the selection
(`\< … \!`, `\> … \!`; one note: the opening half alone). The chords
Space a c, Space a r and Space a d are gone.

`\` starts an expression, typed after it and placed with ⏎
(`Expression`, in `PondsideCore`). Space separates its elements: a dynamic
is any number of p's or f's, mp, mf or one of LilyPond's sforzandi; every
other word is text, and neighbouring words join into one phrase. A lone
predefined dynamic is written as itself (`\mf`), on every selected note,
as before; anything else is one `-#(make-dynamic-script (markup …))` on the
selection's first note, words in `#:normal-text #:italic` (the expression
font), dynamics in `#:dynamic`, so text sits on the dynamics line with the
dynamics and hairpins. `^\` and `_\` direct it. A single word that names a
LilyPond post-event command (`\trill`, `\fermata`) stays that command,
except for words in `Expression.vocabulary` (`espressivo` is text, not the
articulation). While typing, the status line shows the completion from the
vocabulary (multi-word: `poco a p` → `poco a poco`), then commands; ⇥ or →
accepts it. A dynamic ending the input is not completed. The menu's Add
Expression takes the same syntax. A click on an expression selects it as a
dynamic mark ("Expression"), so ⌫ deletes it.

## 16. One-key notation and keys that teach themselves (2026-11-10)

The leader chords were a second language to learn. Now nearly everything
in the score is one key, and the leader (`␣`) keeps only rare commands
with no quicker key (migrations, checkpoints, agent conversations, some
SuperCollider items). `KeyboardAuditTests` fails if a command with a
shortcut or a score key also has a chord.

**Marks** (`PondsideCore/Editing/Marks.swift`, `NotationMarks`). Each key
is a family. Pressing it again steps to the next variant and then removes
the mark, and the status line names the next step ("Fermata · u again:
short fermata"):

| key | family |
|---|---|
| `'` | staccato → staccatissimo |
| `"` | tenuto → portato |
| `v` | accent → marcato |
| `u` | fermata → short → square (`\longfermata`) → very long; rests too |
| `/` | caesura (`\caesura`, railroad tracks) |
| `o` | harmonic (`\flageolet`) → open |
| `+` | stopped → snap pizzicato |
| `n` | down-bow → up-bow |
| `w` | trill → mordent → prall → turn |
| `z` | tremolo, 3 → 2 → 1 strokes (`:N` from the note value) |
| `x` | notehead: × → circled × → white diamond → black diamond → triangle (highest note) → inverted triangle (lowest) → slash → square → normal |
| `l` | l.v. · `⇧G` glissando · `⇧W` arpeggio |

**Score keys** (`ScoreKeys`). `t` tuplet. The ⇧ layer opens what its letter
names: ⇧C clef, ⇧M meter, ⇧K key, ⇧T tempo, ⇧X text, ⇧D dynamics, ⇧N add
bar, ⇧E edit in source, ⇧H hide. Contemporary notation: ⇧B aleatoric box,
⇧A arrow (new Lexicon entry `arrow`, with optional `from`/`to` text such as
"ord." and "s.p."), ⇧F time field (new entry `time-field`, a bracket with
its duration in seconds; it is drawn only, so pair it with `timed-fermata`
for playback), and ⇧S sync line (`\bar ";"` before the selection, dotted
through every staff, takes no time). `⌘←` and `⌘→` go to the first and last
note. Caps Lock alone never turns note letters into the ⇧ layer.

**Teaching on the fly.**
- The hint bar shows only what the current selection's keys do (nothing
  selected, entering notes, a note, a rest, several notes, a collection, a
  cue, a mark), with keys in the accent colour (`ScoreHints`).
- Keys the user has used three times count as learned (`KeyLearning`,
  stored in the app's preferences) and drop out of the bar, so the bar
  moves on to keys not yet learned and gets less cluttered over time.
- A command run from the menu, the palette or a chord shows "Next time
  ⇧C Add Clef…" in the hint bar, at most three times per command.
- Holding ⇧ alone in the score for half a second shows the whole ⇧ layer.
- Menus come from the catalog and show each score key. Add groups its
  items into Marks and Contemporary submenus.
- The palette matches a title's initials ("as" Add Slur, "ge" Go to Error),
  as the old chords did.

**Shown at once.** Every one of these edits appears in the same frame,
before LilyPond answers:
- **Ghosts on the page** (`PageGhost`, `ScoreCanvasView.provisionalMark` and
  `provisionalSpan`) are drawn in ghost ink with a synchronized opacity pulse until engraving
  replaces them. Reduce Motion keeps them steady. Provisional note previews
  stay light and steady, so rapid note input does not fill the page with motion.
  Each mark is its SMuFL glyph in Bravura (`MarkGhost`), or its words
  (l.v., gliss.): above the note, on the stem for tremolo strokes, after
  the note for caesuras and breath marks. Pressing the key again swaps the
  ghost. A notehead's ghost replaces the engraved head, hollow on half and
  whole notes as LilyPond draws it. Whatever the edit takes out of the source leaves the page at
  once (`provisionalHide`). ⇧B, ⇧A, ⇧F and ⇧S draw a ghost box, arrow,
  time-field bracket and dotted sync line from the selected notes' glyphs.
  A mark typed as LilyPond after `\` (`\fermata⏎`, `^.`) gets the same
  ghosts. The next engraving replaces all of them.
- **The lens** reopens after every edit, as before. Its MusicXML now
  carries fermata shapes, harmonics, arpeggios, glissandi, and the
  caesuras and breath marks written after a note. Its renderer has no
  trills, mordents, turns or single-note tremolos, and the graphics are
  Lexicon entries it cannot draw. For those, the page ghost is the
  preview.

**Noteheads (2026-11-25).** `x` is one more mark family, for the heads
of extended techniques. Each head is LilyPond's own style, written as
`\tweak NoteHead.style #'cross` straight before the note's name: it
changes that note alone (a tie's second note keeps its head), a chord can
mix shapes (a touched harmonic's diamond over the stopped note), and
nothing is included, so the project still engraves without Pondside (§0).
The inverted triangle is the triangle (`#'do`) with a second tweak,
`NoteHead.rotation #'(180 0 0)`. The key also replaces a `NoteHead.style`
tweak typed by hand, and the lens writes each head as MusicXML's
`<notehead>`. Passages of one head (`\override NoteHead.style`) stay
LilyPond typed in the source. Score Setup's legend candidates list each
head the instrumental music uses, tweaked or overridden, as a row of its
own (`notehead-cross`, `notehead-do-inverted`), however many shapes the
score mixes: the key's name as its title, the usual meaning as its text
for the user to rewrite, and the note it is on as its example.

## 17. Discontiguous selection

Command-click toggles a note, cue or dynamic on the page, or a note or
dynamic in the Notation Lens. Delete removes selected dynamics together,
preserving their notes and any unselected marks. Shift-click continues to select a passage. The source editor's native
multiple selections hold the exact UTF-8 ranges; highlights and edit targets
use their union and exclude gaps. Selection is transient, never saved as score
state. A normal click replaces the selection; changing source files starts a
new selection in that file. Cue Delete removes all selected cues in one edit.
Note edits and undo/redo preserve separate ranges, including through the
unmetered input worker. The notation lens highlights only selected events.

Double-clicking a dynamic, expression or text on the page opens its words in
the entry field, selected. ⏎ writes them back in place of the mark's own: a
dynamic or expression as `\` typing writes it (keeping its `^`/`_`), a text
inside its existing markup commands (`ScoreEditor.replaceText`); empty words
delete the mark. A markup whose words are formatted in pieces
(`\markup { a \flat }`) is left to the source.

Agent requests carry explicit selected source ranges. Note requests include
only selected event text, while patch requests for multiple cues include each
cue's complete patch context in `selected_cues` (handler, time and dependencies).
The from/to summary is context; it does not select intervening notes or cues.

Metered notation paste fills shared measures event by event, continuing in
the next wrapper of the same voice whenever an event ends exactly at the
barline. A single event may not straddle a meter boundary; that rejects
the entire paste. Following measures use their own shared meter. Existing
music retains its pitches and durations, and the complete paste is one
undoable source edit. When the voice has no following measure, paste asks
for another measure instead of reporting a duration overflow.

### Navigating LilyPond errors

The app-wide status bar follows editor focus. In the SuperCollider editor
it shows ⌃I indent first, then click cue in score to show its handler
(when the LilyPond source pane is hidden),
⌘↩ evaluate selection/block, ⇧↩ evaluate
line, ⌘D help and ⎋ completion. Score selection hints and armed note-input
text return when focus leaves that editor; focus changes dismiss teaching
tips and the held-Shift score layer so they cannot mask the new hints.

When LilyPond reports errors, the status bar offers plain Previous Error
and Next Error buttons beside its compile indicator. The Go menu and
palette expose the same actions (⌘' next, ⇧⌘' previous), without leader
chords. Each jump reveals the source pane, switches to the included file
if necessary, selects the underlined token and shows the message with its
file, line and position in the error sequence. Navigation follows source
order across all score files and wraps at either end. Errors without a
source location fall back to compiler output when none can be located.
The controls disappear when the score has no compiler errors.

### Find selected source text

In the LilyPond and SuperCollider source editors, ⌘F seeds the native
find bar with the selected text before focusing it. With no selection,
the current search text is retained. This also applies to included source
files and the Find menu action.

### SuperCollider structure before patch migration

`SCStructure` (Core) checks closure nesting with a token stack, ignoring
quoted/commented brackets and diagnosing unterminated literals/comments.
The first mismatch names its opener and the expected closer, preventing a
broken main block from cascading into loose-definition/migration warnings.
`PatchMigration` reports these as `syntax` findings and refuses migration
writes until repaired, including in loaded dependencies. Contract validation
runs the same structural check before its existing performance checks. The
app opens a separate syntax sheet with Open Source at the reported line;
ordinary patch migration and its agent picker remain for balanced source.

### Metrical position grid

With the score focused, ⌥←/→ moves the dashed metrical position line by
an eighth note by default, including between engraved events. ⌥↑ halves
the step and ⌥↓ doubles it, from 1/128 to a whole note. Holding ⌥ shows
`▦ 1/8` (the current step) and arrow hints in the status bar; a selection
with a visible line also teaches ⌥←/→ without holding the modifier.
The transport stamp follows this transient position. Moving the line
deselects the notes entirely (the caret stays in their voice), so no
command reaches them instead of the line: Add Time Signature, Add Bar(s)
and the system and page breaks act on the shared bar the line stands in,
even an empty bar past the last note. Selecting different
music returns the line to that selection; navigation never edits the score.
Add Collection and Add Cue use this grid moment rather than the selected
event’s onset, splitting the destination voice’s skip when needed. A cursor
three quarter-note beats into a whole note therefore anchors at 3/4, while
the sustained note stays unchanged.

### Empty unmetered entry and skip selection

Finishing an unmetered bar places an entry cursor in the next silent
measure. Its first note replaces plain full-bar skip/rest filler (including
imported `s4*7` beside `\barNumberCheck`) with a zero-length `s1*0` anchor.
Commands and comments stay in place; subsequent notes extend the new music.
An explicitly selected timed skip retains its duration, and marked skips,
cue carriers and collections are never treated as empty filler.

The Notation Lens shows timed `s` events as muted rests, only in the editing
view. Clicking them or stepping with arrows selects the original skip, so
duration, Delete and clipboard commands operate on its source. The footer
identifies a selected Skip (s). The engraving remains unchanged. Zero-length
empty-measure anchors keep their existing entry behavior; once a measure
contains music they stay hidden. Collections retain their exact lens timing
and source mappings while the surrounding skips become selectable.

### Revision protection for direct edits

Agent `edit` calls require old-text guards for every hunk or a whole-file
revision. Open-project changes pass through `document.applyEdit`, with
worker contract validation and final disk/buffer checks on the main actor;
app rejection never falls back to disk writes. Offline edits use the same
revision-checked transactions. Short nonblocking per-file locks coordinate
Pondside writers across processes, without blocking the UI waiting on a
writer. Unmanaged score saves and SC saves check their synced disk revision
as well. The SC pane retains conflicting drafts and unique Recovery copies,
uses the source editor's conflict choices, and prevents navigation or quit
from discarding unresolved drafts. Uncoordinated external writers are still
outside the lock protocol; atomic writes, recovery and checkpoints remain
necessary.

### Agent dialog appearance

Agent answers, clarifying questions, project requests, refactor decisions and
results, stop confirmation and provider errors share the answer panel’s dark
glass, Pondside header and readable prose. Explicit decisions remain document
sheets (HIG Sheets); selection requests remain transient popovers or inline
cards (HIG Popovers). Native buttons, choice results, agent selection and input
shortcuts retain their existing behavior. Shared GlassView chrome responds to
Reduce Transparency and Increase Contrast without adding presentation motion.

## 18. Deleting: bars, and everything the score selects (2026-11-25)

Everything the score lets you select, ⌫ deletes, as one minimal edit and
one undo step; what LilyPond prints but links to nothing has a picker row
instead. The audit:

| Object | How it is selected | How it is deleted |
| --- | --- | --- |
| Note, rest, chord member | click, arrows, rectangle | ⌫ (`ScoreEditor.delete`) |
| Slur, phrasing slur | click | ⌫, both ends (§15) |
| Articulation, dynamic, hairpin, fermata, tie, beam, text | click | ⌫ (`removeMark`) |
| Tempo mark | click | ⌫ (`removeTempo`) |
| Time signature | click | ⌫ (`planMeterRemoval`, §10) |
| Key signature, breath mark | click (linked to `\key`, `\breathe`) | ⌫ (`removeMusicCommand`) |
| Clef | not linked by LilyPond | Add Clef… (⇧C): "No Clef Change" |
| Key, by the same route | ⇧K | "No Key Change" |
| Graphic (box, arrow, time field, a score's own `\start…`) | ⌥-click | ⌫, its start (with its arguments) and stop (`removeGraphic`) |
| Cue | click | ⌫ (§14) |
| Collection | click | ⌫ (§13) |
| System or page break, sync line, breath mark | ↩, ⇧↩, ⇧S, `,` | the same key again |
| Bar | any note in it, or the grid cursor | ⌥⌫ Delete Bar |
| Staff | — | Score Setup (§11): adding and removing staves is not built |

An ⌥-click on a graphic used to put the caret on its source; it now
selects the graphic and keeps the score focused, so ⌫ works, and ⇧E edits
its source as before (an ⌥-drag still marks a range for the agent).

### Delete Bar

Edit › Delete Bar (⌥⌫ with the score focused; ⌥⌫ in the source still
deletes a word) takes out the bars from the selection's first to its last,
or the grid cursor's, in every staff, with their music
(`StructuralEditing.deleteMeasures`). It needs shared measures, as Add Bar
does. Like a note deletion, it keeps everything else as it sounds:

- **Every other note keeps its pitch and duration.** The bars' events go
  through `ScoreEditor.delete`, which respells the next note of a
  `\relative` chain and writes out a duration inherited from the bar;
  the edits inside the bars are dropped in favour of removing each
  `\pondsideMeasure \pondsideBarX { … }` with its bar check (its line, when it
  stands alone on one).
- **What a deleted bar set still holds after it.** Its last `\clef` and
  `\key` move to the start of the voice's next bar, unless that bar sets
  its own. A break that ended it now ends the bar before (the stronger of
  the two), so the bar after still starts its system or page; a final
  `\bar "|."` moves to the new last bar of its voice. `\barNumberCheck #N`
  after it counts down.
- **No half graphics.** A graphic with one end in a deleted bar loses the
  other too: what was left would start or stop another one.
- **Layout voices** (`\pondsideLayout`, §10) keep their skips, since the
  anchors count them; anchors naming a deleted bar move to its barline
  (`(previous . 1)`, or `(next . 0)` at the start), so its slots take no
  time and slots across it shrink by its length. What happens in the bar
  goes: post-events on its skips, the `<>` that carry dynamics, cues, the
  graphics that start there and end there or at its barline, and tempos,
  except the last when nothing else sets a tempo where the next bar
  starts. The skips pair with anchors from the front and back by kind and
  written length (as `reanchor` does), so a function making skips of its
  own (`\playAccel`) leaves only its neighbourhood untouched.
- **Refused:** the score's last bar, and a `\pondsideSpace` outside the
  bar that measures it.

Bar names are identities (§10): a deleted bar's name is not reused, and an
Add Bar right after leaves the score as it was. The plan takes about 40 ms
on the 4,000-line test score (release); the 450 ms contract check is
skipped at an audited revision, as for Add Bar. The selection moves to the
first note of the bar that followed.

Not handled: other state a deleted bar's layout voice sets in a score's own
commands (a `\hideStaff`) collapses to its barline and still takes effect
there, which is what keeps later bars as they were.

