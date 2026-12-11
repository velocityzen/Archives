# Fixtures

These archives come from libarchive's own test suite, at v3.7.4, the version macOS ships:
`libarchive/test/test_read_format_*`, decoded from the `.uu` files they're kept as there. They
are libarchive's, under its BSD 2-clause license, in `Sources/CArchive/COPYING`.

They hold what nothing on a Mac writes: RAR 4 and 5, 7-Zip with every codec and filter, archives
encrypted in each way a format allows, and archives made to break a reader. FixtureTests checks
the ones with known contents, and that every one extracts as macOS's `tar` extracts it.

`test_read_format_rar5_bad_window_sz_in_mltarc_file.rar` is left out: the libarchive in macOS
27.2 loops on it without end, `tar` and ArchiveKit alike, and nothing can stop it from outside
the process.
