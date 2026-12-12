# Archives

A lightweight macOS app for extracting archives. Drop files onto the window or double-click to extract.

## Download

[Latest DMG from GitHub releases pages](https://github.com/velocityzen/Archives/releases/latest/download/Archives.dmg)

## Supported Formats

| Format | Extensions |
|--------|------------|
| ZIP | `.zip` |
| 7-Zip | `.7z` |
| RAR | `.rar` |
| TAR | `.tar` |
| Gzip TAR | `.tar.gz`, `.tgz` |
| Bzip2 TAR | `.tar.bz2`, `.tbz2`, `.tbz` |
| XZ TAR | `.tar.xz`, `.txz` |
| Gzip | `.gz` |
| Bzip2 | `.bz2` |

Every format is extracted by ArchiveKit, with the libarchive macOS ships: nothing needs to be installed. An archive holding several items goes into a new folder beside it, named as the archive without its extension. A single folder goes beside the archive as it is, and so does a single file, unless "New folder for a single file" is on in Settings. What's extracted from a downloaded, quarantined archive is quarantined too, so Gatekeeper checks it, and an entry that would be written outside the folder it's extracted into, through `..` or a symlink, ends the extraction.

A .gz's data is checked against the CRC at its end, which libarchive doesn't check, and one that doesn't match it fails, as gunzip fails it. A .tar.gz's isn't checked, nor that of a .gz of several members, as `cat` joins them: the CRC at its end is only its last member's. A damaged one of those can extract as a success, as it does with `tar`.

Archives dropped together extract at the same time, up to one fewer than the Mac's cores. Each extracts in a process of its own, the app's own executable started to extract, which is ended if it stops making progress. libarchive sets the umask of the process it runs in to 0 and back, so the app's own umask is never touched.

## Building

Archives needs macOS 27 and Xcode 27. Open `Archives.xcodeproj` in Xcode and build. ArchiveKit, in `ArchiveKit/`, is a Swift package with tests of its own:

```bash
swift test --package-path ArchiveKit
```

They run in the test process by default. To run them all through a helper process, as the app extracts:

```bash
ARCHIVEKIT_TESTS_IN_HELPER=1 swift test --package-path ArchiveKit
```

Benchmarks are in `ArchiveKit/Benchmarks`, a package of their own. They measure extracting archives of each shape and format, in process and in a helper, next to libarchive extracting on its own and to `tar`. Run them from that folder:

```bash
swift package benchmark
```

CI compares every change with the commit before it, and fails when an allocation, ARC or system call count gets worse. [ArchiveKit/Benchmarks/README.md](ArchiveKit/Benchmarks/README.md) says how to compare before and after a change, and how to find where the time goes.

## Adding New File Formats

A format libarchive reads needs its extensions, its content type and an `Info.plist` entry.

### 1. Add it to `ArchiveFormat`

In `ArchiveKit/Sources/ArchiveKit/ArchiveFormat.swift`, add the format and put it in `all`:

```swift
public static let myFormat = ArchiveFormat(
    identifier: "myformat",
    name: "My Format Archive",
    fileExtensions: ["myf", "myformat"],
    contentTypes: ["com.example.myformat"],
    layout: .archive  // .compressedFile for one compressed file, such as .gz
)
```

A file's format is the one with the longest extension it ends with, so `.tar.gz` is a gzipped tar, not a gzipped file.

### 2. Update `Info.plist`

Add a document type entry. The app's tests check that `Info.plist` opens the content types of exactly the formats in `ArchiveFormat.all`, with their extensions:

```xml
<dict>
    <key>CFBundleTypeName</key>
    <string>My Format Archive</string>
    <key>CFBundleTypeRole</key>
    <string>Viewer</string>
    <key>LSHandlerRank</key>
    <string>Alternate</string>
    <key>LSItemContentTypes</key>
    <array>
        <string>com.example.myformat</string>
    </array>
</dict>
```

If the UTI is not a system-defined type, add a `UTImportedTypeDeclarations` entry:

```xml
<dict>
    <key>UTTypeIdentifier</key>
    <string>com.example.myformat</string>
    <key>UTTypeDescription</key>
    <string>My Format Archive</string>
    <key>UTTypeConformsTo</key>
    <array>
        <string>public.data</string>
        <string>public.archive</string>
    </array>
    <key>UTTypeTagSpecification</key>
    <dict>
        <key>public.filename-extension</key>
        <array>
            <string>myf</string>
            <string>myformat</string>
        </array>
        <key>public.mime-type</key>
        <string>application/x-myformat</string>
    </dict>
</dict>
```

## License

MIT
