Archives now extracts every format by itself, extracts several archives at once, and shows updates in its window. This version needs macOS 27 or later.

## ✨ New

- Archives extracts 7-Zip and RAR archives without 7zz or unrar. It extracts every format with the libarchive that comes with macOS.
- The formats are zip, 7z, RAR 4 and 5, tar alone or with gzip, bzip2 or xz, and single .gz and .bz2 files.
- Several archives extract at the same time, each in a process of its own.
- Each archive shows its progress with a bar.
- Files extracted from a downloaded archive get the archive's quarantine, so macOS treats them as downloaded files.
- A click on the empty window opens a panel where you can choose archives to extract.
- Updates show at the bottom of the main window. Click the update to read its notes and to install it. Its × cancels a check or a download.
- Settings has an Updates section, with "Check for updates automatically" and "Download updates automatically".
- The Help menu, the About window and Settings link to support and to the privacy policy.
- Archives has a new icon. The empty window shows the box from the icon.
- You can install Archives with Homebrew: `brew install --cask velocityzen/tap/archives`.

## 🔧 Changes

- An archive that holds one folder or one file puts it beside the archive, with no extra folder around it.
- To keep a single file in a folder of its own, turn on "New folder for a single file" in Settings.
- "Delete archive" is now "Move archive to Trash". With it on, an extracted archive goes to the Trash, so you can get it back.
- The window opens where you last left it. For archives opened from Finder, it moves to the top right of the screen.
- For archives that you drop on the window or choose in it, the window stays where it is.
- The header above the list is shorter, and it lines up with the rows below it.
- The window grows with the list of archives, up to 20 rows, and each change of its size is animated.
- With "Quit app" off, the window goes back to "Drop archives to extract" 3 seconds after its archives are extracted.
- If one of several archives failed, the list stays with its errors, and "Drop archives to extract" shows above it.
- An archive that fails alone shows its name and its whole error.
- A failed extraction leaves nothing beside the archive.
- An archive that you open again after it is done or failed extracts again.
- Quitting while archives extract asks first. What is already extracted stays, and the archives are kept.
- Archives checks for updates by itself, and it no longer asks about it on its second launch.

## 🐛 Fixes

- Settings shows "Quit app" as on for a new install, as the app behaves.
- Archives no longer quits while it extracts an archive that you opened during its wait to quit.
- A .gz that holds another .gz now extracts once, as gunzip does. Before, Archives decompressed both.
- A .gz with extra bytes after its end no longer fails as damaged.
- A damaged .gz or 7z archive, whose data does not match its checksum, now fails as unreadable. Before, it extracted as a success.
- An archive with folders nested thousands deep no longer crashes Archives.
- A large archive is no longer stopped as stalled while it finishes.
- An extraction no longer hangs on a .gz read from a FIFO, or on a helper process that stops responding.
- Folders named in several spellings, such as "Docs" and "docs", no longer fail an extraction or get the wrong permissions.
- A failed extraction from a downloaded archive keeps the quarantine on the files that it extracted.
- Hard links in folders that you can enter but not read are now made, as macOS's tar makes them.
- An archive with a folder at the path of an earlier symlink now extracts, as macOS's tar extracts it.
- A hard link in an archive can no longer replace a file that the same archive extracted.
- Archives now finds the format of a file whose name has some non-Latin characters just before the extension.
