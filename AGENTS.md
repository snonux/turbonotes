# Working on TurboNotes

TurboNotes is a Flutter app (Android primary, Linux desktop for development)
that edits every Markdown file in one configured notes folder. It is a sibling
of snonux/quicklog and shares its toolchain, signing and release conventions,
and supports optional S3 sync. Sync is disabled by default and runs only when
the user chooses Sync now. The Android manifest has `INTERNET` permission for
this feature; do not introduce other network use or telemetry.

Before calling anything done: `flutter analyze` and `flutter test` must both be
clean. For anything touching the Android build, build a release APK too --
`flutter build apk --release --split-per-abi` -- because the debug build hides
signing and packaging problems. CI does all three plus a Linux release build.

Toolchain: JDK **17 or 21** only. Gradle 8.14 rejects JDK 25 outright.

## Layout

- `lib/services/note_store.dart` -- the `NoteStore` interface. Notes are
  addressed by relative POSIX paths (`projects/todo.md`), validated by
  `normalizeNotePath`. Two implementations: `DirectoryNoteStore` (dart:io,
  atomic writes) and `SafNoteStore` (Android document tree via the
  `org.buetow.turbonotes/saf-notes` channel, implemented in
  `android/.../SafNotes.kt`). Keep their behaviour identical: same filtering
  (`.md`/`.markdown`, no dot-folders), `create` and `rename` never overwrite.
- `lib/editor/` -- the WYSIWYG editor. `MarkdownStyler` paints the Markdown
  source; it must emit exactly one character per source character (a few are
  substituted 1:1, like `-` -> `•`), or the caret and selection drift. The
  test `emits exactly one character per source character` guards that. Never
  replace this with a converter to another document model: a lossy round trip
  silently reformats people's notes. An inline image off the active line
  hides its source and turns the closing `)` into the `WidgetSpan`
  placeholder, so the count still adds up. The WYSIWYG field needs
  `strutStyle: StrutStyle.disabled`: the default forced strut keeps lines
  from growing around images. Decoded images live in `AttachmentCache`
  (`lib/widgets/note_image.dart`), which relayouts the editor once one loads.
  `StyledLineCache` (in the controller) keeps each line's spans between
  builds, keyed by line text and how it shows (active, code, fence), so a
  keystroke only styles the lines it touched; clear it whenever what a span
  shows changes behind its back (`relayout()` once an image loads,
  `forgetStyledLines()` when the editor switches notes).
- `lib/editor/vi_engine.dart` -- vi's modal editing (Preferences: Vi keys,
  Linux only, since normal mode needs key events an on-screen keyboard does
  not send). A pure engine on the text controller, tested in
  `test/vi_engine_test.dart`; `NoteEditor` feeds it keys from its
  `FocusNode.onKeyEvent` and makes the field `readOnly` outside insert mode,
  so a command key can never type. The sidebar's own vi keys live in
  `NoteTreeView` and are always on. Its rows build their widgets lazily
  (`_Row.child` is a builder), so a rebuild of a large expanded tree, e.g.
  each cursor move, only builds the rows on screen.
- `lib/services/fuzzy.dart` -- the fuzzy matcher behind the finder. Parse a
  query once with `FuzzyQuery` when matching many candidates; a cheap
  subsequence test turns most of them away before the scoring DP.
- `lib/services/note_sync.dart` -- manual S3 sync of Markdown notes through
  immutable content-addressed revisions and parent links. Never replace this
  with overwriting a mutable remote note or manifest: Garage does not need
  conditional writes for the revision protocol. `text_merge.dart` combines
  independent edits against a common ancestor without reformatting source;
  unresolved versions go to `*-sync-conflict.md`, never overwriting a copy.
  Sync never propagates deletions. State is scoped to folder and destination
  in app support data, outside the notes. Editors must be saved and closed
  before sync runs; invalidate the search index afterwards.
  `CachedSyncObjects` (`revision_cache.dart`) keeps every revision read or
  written in app support data (`sync-revisions/`), used only while its bytes
  still hash to their key, so a sync downloads only new revisions; listing
  always asks the bucket. `S3SyncObjects` reuses a connection after a
  successful request and closes it after a failed or timed-out one.
- `lib/services/note_index.dart`, `text_search.dart`, `tags.dart` -- the
  in-memory text index of all notes behind full-text search (typo tolerant)
  and the `#tag` tree. `HomeScreen` keeps the index current through the
  editor's `onSaved`. Startup speed on large folders depends on: the
  `VersionedNoteStore` stores (directory and SAF) scanning with a version
  per note (`mtime:size`), `NoteIndex.load` reading and parsing notes on
  background isolates (SAF through `BackgroundIsolateBinaryMessenger` and
  the batched `readMany` call) and keeping unchanged notes on a refresh,
  and `ListingCache` showing the last listing at once on start. Keep heavy
  per-note work off the UI isolate, and keep the Tags section collapsed by
  default so its tree is only built on demand. `IndexCache`
  (`index_cache.dart`) keeps the index of the folder opened last (text and
  version per note, one binary file in app support data) between starts:
  `HomeScreen` loads it beside the scan, shows it at once, and uses it as
  the `previous` index of the first load, so a start only reads changed
  notes; a load with `changes` saves it again. Nothing on screen waits
  for the index. After a sync the cache is not used (a full read, as
  before). The vocabulary counts notes per word and is carried across
  refreshes. On Android, `readMany` runs on its own executor, so indexing
  never queues ahead of opening or saving a note. Benchmark:
  `flutter test tool/startup_bench_test.dart` (`NOTES=`, `TAGS=`).
- `lib/services/note_export.dart` -- renders a note offscreen (its own
  `PipelineOwner`/`BuildOwner`; GlobalKeys do not work there) to one PNG or
  to an A4 PDF of page images, written by hand with `dart:io`'s zlib.
  `share_service.dart` hands the result to the Android share sheet, or to the
  clipboard and Downloads on Linux.
- Platform channels besides SAF: `org.buetow.turbonotes/clipboard` (image
  paste; `MainActivity.kt` and `linux/runner/clipboard_channel.cc`),
  `org.buetow.turbonotes/images` (gallery pick and camera, Android only;
  `MainActivity.kt` and `DeviceImages.kt`; the camera writes into a
  `ShareProvider` capture file, so no camera permission is needed) and
  `org.buetow.turbonotes/share` (`MainActivity.kt`, files served by
  `ShareProvider.kt`).
- Files other apps hand over (`ACTION_EDIT`/`ACTION_VIEW` of a `text/*`
  content URI, e.g. File Browser's "Edit in TurboNotes"): `MainActivity`'s
  intent filter, `ExternalDocuments.kt` and the
  `org.buetow.turbonotes/external` channel (`initialDocument`, `read`,
  `write`, and `open` for one arriving while running).
  `lib/services/external_document.dart` wraps the URI in a one-note
  `ExternalNoteStore`, so `ExternalNotePage` reuses `NoteEditor` and its
  autosave and conflict check; `main.dart` opens it instead of
  `HomeScreen`. Writing back to the URI is the whole contract: the other app
  takes it from there.
- Notes other apps ask for by path (Player's "Note in TurboNotes" opens
  `Book-And-Podcast-Notes/TITLE.md`): the `org.buetow.turbonotes.OPEN_NOTE`
  intent (`NoteLinks.kt`, extras `...extra.PATH` and `...extra.TITLE`) and
  the `org.buetow.turbonotes/links` channel (`initialLink`, and `open` for
  one arriving while running). `lib/services/note_link.dart` feeds them to
  `HomeScreen.links`, which validates the path with `normalizeNotePath`,
  creates a missing note (never overwriting) and opens it.
- Player controls (the Player audiobook app, snonux/player, package
  `zone.foo.player_android`): `PlayerControl.kt` follows Player's media
  session through `MediaSessionManager.getActiveSessions`, which needs
  notification access for the empty `PlayerSessionListener` service; the
  user grants it from Preferences. Channel `org.buetow.turbonotes/player`
  (`status`, `requestAccess`, `pause`, `play`, `rewind`; `changed` pushed to
  Dart). `lib/services/player_control.dart` holds the state; `NoteEditor`
  shows its bar only while Player has a titled, not stopped session. Never
  bind Player's MediaBrowserService instead: audio_service would start
  Player's Flutter engine headless. Player itself needs no changes.
- Android quick capture is native Kotlin, not Flutter, so it opens without
  starting the engine: `CaptureWidget.kt` (home-screen widget) and
  `CaptureActivity.kt` (the dialog, also the share target) append through
  `DefaultNote.kt`, which reads the Flutter preferences
  (`flutter.ScopedTreeUri`, `flutter.Directory`, `flutter.DefaultNote`).
  Keep those keys in sync with `lib/services/preferences.dart`.
- `lib/screens/home_screen.dart` -- tree plus editor side by side at 760 px
  and wider; narrower, a note opens on its own `NotePage`. Note dialogs
  (path prompt, delete confirmation) live in `lib/widgets/note_dialogs.dart`,
  snackbars and user-facing error text in `lib/widgets/feedback.dart`.
- `lib/widgets/note_editor.dart` -- saves on its own: `saveBeforeLeave()`
  before anything closes the note, and a quiet save when the app goes to the
  background or its window closes. That background save must never overwrite
  a note changed on disk (Syncthing); it writes a conflict copy instead
  (`conflictCopyPath`). Interactive saves ask in the "Changed on disk" dialog.
- User docs: `README.md` (kept short; install points to F-Droid),
  `docs/usage.md` and `docs/install.md`, screenshots in `docs/images/`.
  Screenshots are phone shots only (`phone-*.png`, 400x760), plus tablet
  shots (`tablet-*.png`, 1280x800) only where the wide layout differs; no
  desktop shots except `linux-vi.png` (1280x800), for the Linux-only vi
  keys. Update the docs and shots when the UI changes.

## Releasing

The steps for a new release are in [docs/release.md](docs/release.md). What
must not break in the build:

- The `applicationVariants` block at the bottom of
  `android/app/build.gradle.kts` sets the per-ABI version codes,
  `counter * 10 + abi` (1 armeabi-v7a, 2 arm64-v8a, 3 x86_64). Do not drop it.
- Never remove the `dependenciesInfo` block from that file: F-Droid's scanner
  rejects the Google Play dependency-metadata signing block.
- Release builds are path-sensitive if they are ever to be reproducible on
  F-Droid: build from `/tmp/build` against an SDK at `/opt/android-sdk`, as
  `.github/workflows/release.yml` does.
- Without the git-ignored `android/key.properties`, a local release build
  falls back to the debug keys and says so.

## Testing gotchas

**No `dart:io` directly in a `testWidgets` body.** The body runs on a fake
clock where those futures never complete, and the test hangs. Widget tests use
`test/support/memory_note_store.dart`; filesystem tests are plain `test()`s
(`test/note_store_test.dart`).

**`pumpAndSettle` times out while a save is pending**: the Save button shows a
spinner, which never settles. Pump a fixed duration instead.

Sync replacements use `NoteStore.replaceForSync`: preserve the displaced file
as a hidden recovery backup (including open external writers), then create the
replacement without truncating. Never revert this to a read/check/write sequence.
Directory paths reject symlink components, consistently with note listing.
