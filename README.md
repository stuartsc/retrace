
# Retrace

> ⚠️ **VERY EARLY DEVELOPMENT** - This project is in very early development. Expect breaking changes, incomplete features, and bugs.

A local-first screen recording and search application for macOS, inspired by Rewind AI. Retrace captures your screen activity, extracts text via OCR, and makes everything searchable—all locally on-device.

See [Updates and changelog](CHANGELOG.md) for bug fixes, improvements, validation and release status.

The audio repair branch gives Live one transcript for the microphone and permitted Mac audio.
Words appear as speech is recognised. Better wording and speaker labels update the same paragraph.
Scroll back to older speech, play the original audio for a saved passage, or use **Return to live**.
Recording status and transcription progress are available in **Details**. [See the conversation at two widths and across a quiet stretch](docs/fixtures/release-validation/2612.30.13/README.md)

**30 December 2026 · Recorder candidate `2612.30.15`.** The last verified laptop installation was `2612.29.1`. This candidate gives recent speech another chance when a draft arrives late, even after hours of blank entries. It checks the original audio and keeps the earlier words if a proposed correction lacks support. A completed review can leave the text unchanged. [What the tests show](docs/fixtures/release-validation/2612.30.15/README.md) · [Engineering journal](docs/transcription-handoff-20261229.md) · [Run the read-only checks](scripts/product_quality/README.md)

[Follow one sentence from live speech to a corrected transcript](docs/retrace-transcription.html) · [View the one-page illustrated guide (PDF)](docs/retrace-transcription.pdf)

[![Whisper checks the original recording and corrects “pick-up” to “kick-off” in one example sentence. Open the illustrated guide.](docs/fixtures/live-transcript-reading/transcription-guide.png)](docs/retrace-transcription.pdf)

Signed build `2612.10.2` introduced overlap checks in Conversation. The reader checks the five seconds shared by neighbouring recordings before combining matching words. It checks the audio unique to each recording for genuine repetitions and keeps both readings when the words are uncertain. Each original recording still opens. During a short load spike, the local preview keeps the words already on screen and their links to the original recording. It retains the last 400 ms of microphone audio so it can resume partway through a word. Expand **Overlapping recordings** to play the originals. Sending personal recordings to the companion Mac is an opt-in under **Settings → Audio → Private companion**. [Missing words and Live delays](docs/live-speech-coverage.md) · [Installation checks](docs/local-live-reader-update.md)

In the `2612.10.1` preview timing test, with 500 recordings waiting and a saved transcription occupying the decoder, the first correct microphone word reached Live in 1.31 seconds, down from 2.40 seconds on the previous build. Mac audio went from 2.49 to 1.24 seconds. The paired headless test measured delivery to the Live controller and opened both original recordings from search. The physical display has a separate timing check. [Two-source timing and search results](docs/fixtures/release-validation/live-repair-2612.10.1-signed-contention.json)
[Recording and transcription diagram](docs/live-conversation-delivery.md#how-a-recording-becomes-searchable) · [Earlier build history](docs/live-conversation-delivery.md) · [November repair journal](docs/repair-20261113-journal.md)

Progressive recall Phase 0/1 is in development on `feature/push-to-dictate`: an opt-in activity timeline, metadata search during OCR backlog, confirmed organisation changes, and exact saved evidence navigation. Activity context starts disabled and can be enabled with **Collect activity context while recording**; master pause still applies. [Validation and remaining Mac/Timely acceptance](docs/progressive-recall-validation.md) are tracked separately from installation and release.

## What is Retrace?

Retrace is an open source alternative to Rewind AI that gives you photographic memory of everything you've seen on your screen. It continuously captures screenshots (every 2 seconds by default), extracts text using OCR, and stores everything in a searchable database—entirely on your Mac with no cloud dependencies.

## Current Status

### ✅ What's Working

- **Continuous screen capture** with configurable intervals (every 2 seconds default)
- **OCR text extraction** using Apple's Vision framework
- **Full-text search** with advanced filters (app, date, exclusions)
- **Timeline viewer** - Scrub through your screen history frame-by-frame
- **Dashboard analytics** - Visualize app usage, screen time, and activity patterns
- **Rewind AI import** - Seamless, resumable background import of existing Rewind data
- **Settings panel** - Comprehensive controls for capture, storage, privacy, and shortcuts
- **Global hotkeys** - Quick access (Cmd+Shift+T for timeline, Cmd+Shift+D for dashboard)
- **HEVC video encoding** - Working but not yet optimized for efficiency
- **Search highlighting** - Exact evidence shows overlays only when retained text and geometry agree; unsupported legacy boxes are suppressed
- **Privacy controls** - Exclude apps and private browsing windows
- **Audio transcription and push-to-dictate** - Local audio processing and dictation history

### 🚧 Coming Soon

- **Optimized storage** - Improving HEVC compression efficiency
- **Advanced keyboard shortcuts** - More customizable shortcuts
- **Decrypt and backup Rewind database** - Export your Rewind data

## Architecture

**Data Flow:**

```
CGWindowListCapture (every 2s)
    ↓
Frame Deduplication
    ↓
Split into two paths:
    ├─ OCR Path: Vision OCR → Text Extraction → SQLite Database
    └─ Video Path: HEVC Encoding → .mp4 segments
    ↓
Full-Text Search (FTS5) → Timeline/Dashboard UI
```

Retrace is built with a modular architecture:

- **Database** - SQLite + FTS5 for metadata and full-text search
- **Storage** - HEVC video encoding for screen recordings
- **Capture** - Screen capture using CGWindowListCapture API
- **Processing** - OCR text extraction using Apple's Vision framework
- **Search** - Query parsing, FTS5 ranking, and result snippets
- **Migration** - Import from Rewind AI databases
- **App** - Coordination, lifecycle management, service container
- **UI** - SwiftUI interface with search, timeline, and settings

See [AGENTS.md](AGENTS.md) for detailed architecture documentation.

## Tech Stack

### Active

- **Language**: Swift 5.9+ with async/await, Actors, Sendable
- **Platform**: macOS 13.0+ (Apple Silicon required)
- **UI**: SwiftUI with custom design system
- **Screen Capture**: CGWindowListCapture API (legacy, no privacy indicator)
- **OCR**: Vision framework (macOS native)
- **Video**: VideoToolbox (HEVC encoding)
- **Database**: SQLite with FTS5 full-text search
- **Encryption**: CryptoKit (AES-256-GCM) for database

### Planned for Future Releases

- **Automatic speaker naming** requires calibration against held-out human speech.
- **Embeddings**: llama.cpp for semantic search (prepared but not active)

## Requirements

- **macOS 13.0+** (Ventura or later)
- **Apple Silicon** (M1/M2/M3) - Intel not supported
- **Xcode 15.0+** or Swift 5.9+ for building from source

### Permissions Required

Retrace needs the following macOS permissions:

- **Screen Recording** - To capture your screen
- **Accessibility** - For enhanced context extraction (app names, window titles, browser URLs)

## Quick Start

### 1. Clone the Repository

```bash
git clone https://github.com/haseab/retrace.git
cd retrace
```

### 2. Build and Run

**Option A: Using Xcode (Recommended)**

```bash
open Package.swift
```

1. Wait for Swift Package Manager to resolve dependencies
2. Select the `Retrace` scheme in Xcode
3. Build and run (⌘R)

**Option B: Command Line**

```bash
# Build the project
swift build -c release

# Run the executable
.build/release/Retrace
```

**First Launch:**

1. Grant **Screen Recording** permission when prompted (System Settings → Privacy & Security)
2. Grant **Accessibility** permission for enhanced context extraction
3. Complete the onboarding flow
4. Optionally import existing Rewind AI data
5. Configure settings (capture interval, excluded apps, shortcuts)

The app will create its database at the default location (`~/Library/Application Support/Retrace/`) or a custom location if configured in Settings.

### 3. Development Scripts

**Reset database** (keeps settings):

```bash
./scripts/reset_database.sh
```

**Reset onboarding** (safe, preserves data):

```bash
./scripts/reset_onboarding_safe.sh
```

**Hard reset** (deletes everything):

```bash
./scripts/hardreset_onboarding.sh
```

## Development

Retrace follows a Test-Driven Development (TDD) approach. See [CONTRIBUTING.md](CONTRIBUTING.md) for:

- Development workflow and conventions
- Testing requirements (TDD, mocking protocols)
- AI-assisted development guidelines
- Module boundaries and architecture decisions
- Code style and Swift patterns

### Running Tests

```bash
swift test
```

### Project Structure

```
retrace/
├── App/                 # App coordination and lifecycle
├── UI/                  # SwiftUI views and view models
├── Database/            # SQLite + FTS5 implementation
├── Storage/             # HEVC video encoding and file management
├── Capture/             # Screen capture (CGWindowListCapture)
├── Processing/          # OCR and text extraction
├── Search/              # Query parsing and FTS5 ranking
├── Migration/           # Rewind import tools
├── Shared/              # Protocols and shared models
└── scripts/             # Build and utility scripts
```

## Roadmap

### Current Release ✅

- [x] Screen capture with deduplication
- [x] OCR text extraction (Vision framework)
- [x] Full-text search (SQLite FTS5)
- [x] Dashboard with app usage analytics
- [x] Timeline frame viewer
- [x] HEVC video encoding (working but not optimized)
- [x] Settings and preferences
- [x] Rewind AI import (resumable)
- [x] Menu bar and global hotkeys
- [x] Search highlighting

### Future Releases - TBD

_Roadmap for future releases to be determined based on user feedback and priorities._

## Performance

**Current Metrics:**

- **Capture Rate**: Every 2 seconds (configurable: 1-60 seconds)
- **OCR Speed**: ~200-500ms per frame on Apple Silicon
- **Search Speed**: <100ms for typical queries

**Storage (Work in Progress):**

- **Current**: ~50-70GB/month (HEVC working but not optimized)
- **Target**: ~15-20GB/month with optimized compression

## Known Limitations

- **macOS 13.0+ and Apple Silicon only** - Intel Macs not supported
- **Storage not yet efficient** - Currently 4-5x less efficient than Rewind AI (~50-70GB/month vs ~15GB/month). HEVC encoding is working but not optimized
- **No audio capture** - Audio recording and transcription infrastructure exists but is currently disabled

See [GitHub Issues](https://github.com/haseab/retrace/issues) for known bugs and feature requests.

## Privacy & Security

- **100% Local** - All processing happens on your device
- **Encrypted at Rest** - AES-256-GCM encryption for stored data
- **No Telemetry** - No data sent to external servers
- **Open Source** - Audit the code yourself

## Dependencies

Retrace uses minimal external dependencies:

- **[swift-sqlcipher](https://github.com/skiptools/swift-sqlcipher)** - SQLite with encryption for Rewind database import
- **[Sparkle](https://github.com/sparkle-project/Sparkle)** - Auto-update framework
- **Apple Frameworks**: CoreGraphics, Vision, AppKit, SwiftUI, VideoToolbox, CryptoKit

Future releases will add:
- **whisper.cpp** (bundled in Vendors/) - Local audio transcription
- **llama.cpp** (bundled in Vendors/) - Local embeddings for semantic search

## Contributing

Contributions are welcome! Please read [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines on:

- Code conventions and testing requirements
- How to work with AI assistants (Claude, GitHub Copilot)
- Architecture decisions and module boundaries
- Submitting pull requests

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## Attribution

Created with ♥ by [@haseab](https://github.com/haseab)

- GitHub: [haseab/retrace](https://github.com/haseab/retrace)
- Twitter/X: [@haseab\_](https://x.com/haseab_)

## Acknowledgments

- Inspired by [Rewind AI](https://www.rewind.ai/)
- Future audio transcription will use [whisper.cpp](https://github.com/ggerganov/whisper.cpp) by @ggerganov
- Future semantic search will use [llama.cpp](https://github.com/ggerganov/llama.cpp) by @ggerganov

---

**Would appreciate a Github Star if the project is useful!** ⭐
