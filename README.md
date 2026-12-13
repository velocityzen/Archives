<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Archives">
</p>

# Archives

Archives is a macOS app that extracts archives. To extract an archive, drop it on the window or double-click it.

## Download

Download the [latest DMG from the GitHub releases page](https://github.com/velocityzen/Archives/releases/latest/download/Archives.dmg).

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

ArchiveKit (the Swift package in `ArchiveKit/`) extracts all formats. It uses the libarchive library that macOS includes, so you do not install anything.

If an archive holds several items, Archives extracts them into a new folder next to the archive. The folder has the name of the archive without its extension. If an archive holds a single folder, Archives puts that folder next to the archive, with no new folder around it. A single file also goes next to the archive, unless "New folder for a single file" is on in Settings.

Quarantine is the macOS flag that makes Gatekeeper examine a downloaded file. If an archive is quarantined, Archives also quarantines each item that it extracts from it. An entry (one item in an archive) can try to write outside the destination folder through `..` or a symlink. If an entry does this, the extraction stops.

A `.gz` file ends with a CRC, a checksum of its data. libarchive does not compare the data with this CRC, but ArchiveKit does. If they do not match, the extraction fails, as it does with `gunzip`.

ArchiveKit does not compare the CRC of a `.tar.gz` file. When `cat` joins `.gz` files, it makes one `.gz` file with several members (compressed parts). ArchiveKit also does not compare the CRC of a `.gz` file like this. The CRC at the end of such a file applies only to its last member. Thus a damaged file of these two types can extract without an error, as it does with `tar`.

If you drop several archives together, Archives extracts them at the same time. The number of extractions at one time is at most the number of cores in the Mac, minus one. Each archive extracts in a separate helper process, which is the executable of the app itself, started to extract. If a helper process stops making progress, Archives ends it.

The umask is the mask that sets the default permissions of new files in a process. libarchive sets the umask of its process to 0 and then back. Because libarchive runs in the helper process, the umask of the app never changes.

## Building

To build Archives, you need macOS 27 and Xcode 27. Open `Archives.xcodeproj` in Xcode. Then build the `Archives` scheme.

ArchiveKit has its own tests. To run them, run this command in the root folder of the repository:

```bash
swift test --package-path ArchiveKit
```

By default, the tests run in the test process. To run all of them through a helper process, as the app does, set `ARCHIVEKIT_TESTS_IN_HELPER`:

```bash
ARCHIVEKIT_TESTS_IN_HELPER=1 swift test --package-path ArchiveKit
```

The benchmarks are in `ArchiveKit/Benchmarks`, which is a separate Swift package. They measure how ArchiveKit extracts archives of each shape and format, in the benchmark process and in a helper process. For comparison, they also measure libarchive alone and `tar`. To run them, run this command in the `ArchiveKit/Benchmarks` folder:

```bash
swift package benchmark
```

CI (the GitHub Actions workflows of this repository) compares the benchmarks of each change with those of the commit before it. If a count of allocations, ARC operations (retains and releases), or system calls becomes worse, CI fails. [ArchiveKit/Benchmarks/README.md](ArchiveKit/Benchmarks/README.md) tells you how to compare the benchmarks before and after a change. It also tells you how to find where the time goes.

## Adding New File Formats

You can add a format that libarchive reads. You need the extensions of the format and its content type (the uniform type identifier that macOS uses for a file type). Then do the two steps below.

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

### 2. Update `Info.plist`

Add a document type entry for the format to `Info.plist`. The tests of the app make sure that `Info.plist` opens the content types of the formats in `ArchiveFormat.all`, and no other content types. They also compare the extensions.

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

If macOS does not define the content type, also add a `UTImportedTypeDeclarations` entry:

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
