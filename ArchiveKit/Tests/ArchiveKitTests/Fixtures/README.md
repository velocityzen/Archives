# Fixtures

These archives come from libarchive's own test suite, at v3.7.4, the version macOS ships:
`libarchive/test/test_read_format_*`, decoded from the `.uu` files they're kept as there. They
are libarchive's, under its BSD 2-clause license, in `Sources/CArchive/COPYING`.

They hold what nothing on a Mac writes: RAR 4 and 5, 7-Zip with every codec and filter, archives
encrypted in each way a format allows, and archives made to break a reader. FixtureTests checks
the ones with known contents, and that every one extracts as macOS's `tar` extracts it.

`test_read_format_rar5_bad_window_sz_in_mltarc_file.rar` is left out of that comparison: macOS's
`tar` never finishes it, skipping each of the entries with no name libarchive reads from it,
of which there's always another. ArchiveKit stops at the first it can't read, and
FixtureTests checks that it fails as unreadable.
