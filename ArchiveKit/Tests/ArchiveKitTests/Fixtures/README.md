# Fixtures

This folder holds the archives that FixtureTests extracts. These archives come from the test suite of libarchive v3.7.4, which is the version that macOS includes. They are the `libarchive/test/test_read_format_*` files, decoded from the `.uu` files that libarchive keeps them in. The archives belong to libarchive. Their license is the BSD 2-clause license of libarchive, in `ArchiveKit/Sources/CArchive/COPYING`.

The archives contain data that no tool on a Mac writes:

- RAR 4 and RAR 5 archives
- 7-Zip archives with each codec and filter
- Archives encrypted in each way that their format permits
- Archives made to break a reader

FixtureTests makes sure that the archives with known contents extract to those contents. It also makes sure that ArchiveKit extracts each archive as macOS `tar` extracts it.

FixtureTests does not compare `test_read_format_rar5_bad_window_sz_in_mltarc_file.rar` with `tar`, because macOS `tar` never finishes it. From this archive, libarchive reads entries with no name, without end, and `tar` skips each of them. ArchiveKit stops at the first entry that it cannot read. FixtureTests makes sure that this extraction fails as unreadable.
