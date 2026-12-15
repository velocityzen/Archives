# ArchiveKit

ArchiveKit is the Swift package that extracts archives for Archives. It extracts the formats in `ArchiveFormat.all` with the libarchive library that macOS includes.

## How It Extracts

An entry (one item in an archive) can try to write outside the destination folder through `..` or a symlink. If an entry does this, the extraction stops.

Quarantine is the macOS flag that makes Gatekeeper examine a downloaded file. If an archive is quarantined, ArchiveKit gives each item that it extracts the quarantine of the archive.

A `.gz` file ends with a CRC, a checksum of its data. libarchive does not compare the data with this CRC, but ArchiveKit does. If they do not match, the extraction fails, as it does with `gunzip`.

ArchiveKit does not compare the CRC of a `.tar.gz` file. It also does not compare the CRC of a `.gz` file with several members (compressed parts). When `cat` joins `.gz` files, it makes a file like this. The CRC at the end of such a file applies only to its last member. Thus a damaged file of these two types can extract without an error, as it does with `tar`.

`ExtractionProcess` extracts each archive in a helper process. Archives is its own helper: it starts its executable again to extract. The helper tells the app each entry before it writes the entry. It also tells the app that it is alive, at most once each quarter second.

If the app cancels the extraction, it tells the helper to stop. If the helper does not stop in half a second, the app ends it. If the app hears nothing from the helper for 30 seconds, it ends the helper as stalled. If the archive is quarantined and a helper ends before it finishes, the app quarantines each item that the helper told it about.

The umask is the mask that sets the default permissions of new files in a process. libarchive sets the umask of its process to 0 for a moment, and then sets it back. Because libarchive runs in the helper process, the umask of the app never changes.

## Adding a Format

You can add a format that libarchive reads. You need the extensions of the format and its content type (the uniform type identifier that macOS uses for a file type). Then do these two steps. The first step changes ArchiveKit, and the second step changes the app.

### 1. Add it to `ArchiveFormat`

In `ArchiveKit/Sources/ArchiveKit/ArchiveFormat.swift`, add the format. Then add it to `all`:

```swift
public static let myFormat = ArchiveFormat(
    identifier: "myformat",
    name: "My Format Archive",
    fileExtensions: ["myf", "myformat"],
    contentTypes: ["com.example.myformat"],
    layout: .archive  // .compressedFile for one compressed file, such as .gz
)
```

ArchiveKit gives a file the format with the longest extension that matches the end of its name. Thus a `.tar.gz` file is a tar archive compressed with gzip, not a single compressed file.

### 2. Add it to the `Info.plist` of the app

In `Archives/Info.plist`, add an entry for the format to `CFBundleDocumentTypes`:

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

If macOS does not define the content type, also add an entry for it to `UTImportedTypeDeclarations`:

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

The tests of the app make sure that `CFBundleDocumentTypes` lists the content types of the formats in `ArchiveFormat.all`, and no other content types. The tests also make sure that each entry in `UTImportedTypeDeclarations` has the extensions of its format.

## Tests

To run the tests, run this command in the root folder of the repository:

```bash
swift test --package-path ArchiveKit
```

By default, the tests run in the test process. To run all of them through a helper process, as the app does, set `ARCHIVEKIT_TESTS_IN_HELPER`:

```bash
ARCHIVEKIT_TESTS_IN_HELPER=1 swift test --package-path ArchiveKit
```

CI (the GitHub Actions workflows of this repository) runs the tests both ways.

Some tests of the helper depend on time. These tests give the helper a clock that they move themselves, so they do not wait for time to pass.

Some tests are property tests. A property test runs on many inputs that Hegel makes, such as damaged archives and hostile paths. CI gives each property test the same inputs on every run. To try more inputs, set `HEGEL_TEST_CASES`:

```bash
HEGEL_TEST_CASES=10000 swift test --package-path ArchiveKit
```

## Benchmarks

The benchmarks are in `ArchiveKit/Benchmarks`, which is a separate Swift package. They measure ArchiveKit as it extracts archives of each format and shape. A shape is the tree of files and folders in an archive. The benchmarks run ArchiveKit in the benchmark process and in a helper process. For comparison, they also measure libarchive alone and `tar`.

To run the benchmarks, run this command in the `ArchiveKit/Benchmarks` folder:

```bash
swift package benchmark
```

CI compares the benchmarks of each change with those of the commit before it. If a count of allocations, ARC operations (retains and releases), or system calls increases past its threshold, CI fails. [Benchmarks/README.md](Benchmarks/README.md) tells you how to compare the benchmarks before and after a change. It also tells you how to find where the time goes.
