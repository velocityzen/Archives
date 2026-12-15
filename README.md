<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Archives">
</p>

# Archives

Archives is a macOS app that extracts archives. It extracts every format with the libarchive library that macOS includes, so you do not install anything.

## Install

Archives runs on macOS 27 or later. You can install it with Homebrew or from the GitHub releases page.

To install Archives with [Homebrew](https://brew.sh), run this command in Terminal:

```bash
brew install --cask velocityzen/tap/archives
```

To install Archives from the releases page:

1. Download `Archives.dmg` from the [latest release](https://github.com/velocityzen/Archives/releases/latest).
2. Open `Archives.dmg`.
3. Drag Archives to the Applications folder.
4. Open Archives from the Applications folder.

## Updates

Archives looks for updates on its own. When it finds a new version, it shows the version in a pill (a small, rounded label) at the bottom of its window. For example, the pill says "Update Available: 0.2.0". Click the pill to read the release notes and to install the update. To look for an update now, choose Archives > Check for Updates….

In Settings, you can turn off "Check for updates automatically" and "Download updates automatically".

Because Archives updates itself, `brew upgrade` does not update it. To update Archives with Homebrew anyway, run this command in Terminal:

```bash
brew upgrade --cask --greedy archives
```

## Supported Formats

Archives extracts these formats:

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

## Extracting Archives

To extract archives, do one of these steps:

- Drop the archives on the window of Archives.
- Click the empty window to choose the archives.
- In Finder, open the archives with Archives.

To extract an archive with a double-click, make Archives the default app for its format:

1. In Finder, select an archive of that format.
2. Choose File > Get Info.
3. Under "Open with", choose Archives.
4. Click Change All.

If an archive holds several items, Archives extracts them into a new folder next to the archive. The folder has the name of the archive without its extension. If an archive holds a single folder, Archives puts that folder next to the archive, with no new folder around it. A single file also goes next to the archive, unless "New folder for a single file" is on in Settings.

If you drop several archives together, Archives extracts them at the same time. The number of extractions at one time is at most the number of cores in the Mac, minus one.

When all the archives extract with no errors, Archives quits after 3 seconds. To keep it open, turn off "Quit app" in Settings. Archives does not quit while Settings is open or while it shows an update.

To move each archive to the Trash after it extracts with no errors, turn on "Move archive to Trash" in Settings.

Quarantine is the macOS flag that makes Gatekeeper examine a downloaded file. If an archive is quarantined, Archives also quarantines each item that it extracts from it.

An entry (one item in an archive) can try to write outside the destination folder. It can do this with `..` in its path, or through a symlink (a link to another path). If an entry does this, the extraction stops.

## Support

To ask a question or report a problem, use the [support form](https://2dubs.com/support?app=Archives). You can also open the form from the Help menu of Archives. Archives follows the [privacy policy on 2dubs.com](https://2dubs.com/privacy-policy).

## Building

To build Archives, you need macOS 27 and Xcode 27. Open `Archives.xcodeproj` in Xcode. Then build the `Archives` scheme.

ArchiveKit is the Swift package in `ArchiveKit/` that extracts the archives. [ArchiveKit/README.md](ArchiveKit/README.md) tells you how ArchiveKit extracts. It also tells you how to test ArchiveKit and how to measure its performance.

## Adding New File Formats

You can add a format that libarchive reads. You need the extensions of the format and its content type (the uniform type identifier that macOS uses for a file type). Then do these two steps.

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

## License

Archives uses the MIT license.
