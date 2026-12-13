# ArchiveKit

ArchiveKit is the Swift package that extracts archives for Archives. It extracts the formats in `ArchiveFormat.all` with the libarchive library that macOS includes.

## How It Extracts

An entry (one item in an archive) can try to write outside the destination folder through `..` or a symlink. If an entry does this, the extraction stops. Quarantine is the macOS flag that makes Gatekeeper examine a downloaded file. If an archive is quarantined, ArchiveKit gives each item that it extracts the quarantine of the archive.

A `.gz` file ends with a CRC, a checksum of its data. libarchive does not compare the data with this CRC, but ArchiveKit does. If they do not match, the extraction fails, as it does with `gunzip`.

ArchiveKit does not compare the CRC of a `.tar.gz` file. When `cat` joins `.gz` files, it makes one `.gz` file with several members (compressed parts). ArchiveKit also does not compare the CRC of a `.gz` file like this. The CRC at the end of such a file applies only to its last member. Thus a damaged file of these two types can extract without an error, as it does with `tar`.

`ExtractionProcess` extracts each archive in a helper process. Archives is its own helper: it starts its executable again to extract. The helper tells the app each entry before it writes the entry. It also tells the app that it is alive, at most every quarter second. If the extraction is cancelled, the app tells the helper to stop. If the helper has not stopped after half a second, the app ends it. If the app hears nothing from the helper for 30 seconds, it ends the helper as stalled. If the archive is quarantined and a helper ends before it finishes, the app quarantines what the helper told it about.

The umask is the mask that sets the default permissions of new files in a process. libarchive sets the umask of its process to 0 and then back. Because libarchive runs in the helper process, the umask of the app never changes.

## Tests

To run the tests, run this command in the root folder of the repository:

```bash
swift test --package-path ArchiveKit
```

By default, the tests run in the test process. To run all of them through a helper process, as the app does, set `ARCHIVEKIT_TESTS_IN_HELPER`:

```bash
ARCHIVEKIT_TESTS_IN_HELPER=1 swift test --package-path ArchiveKit
```

CI runs the tests both ways. The tests that time the helper give it a clock that they move themselves, so these tests do not wait for time to pass. Some tests are properties: Hegel makes inputs for them, such as damaged archives and hostile paths. CI gives each property the same inputs on every run. To try more inputs, set `HEGEL_TEST_CASES`:

```bash
HEGEL_TEST_CASES=10000 swift test --package-path ArchiveKit
```

## Benchmarks

The benchmarks are in `ArchiveKit/Benchmarks`, which is a separate Swift package. They measure how ArchiveKit extracts archives of each shape and format, in the benchmark process and in a helper process. For comparison, they also measure libarchive alone and `tar`. To run them, run this command in the `ArchiveKit/Benchmarks` folder:

```bash
swift package benchmark
```

CI (the GitHub Actions workflows of this repository) compares the benchmarks of each change with those of the commit before it. If a count of allocations, ARC operations (retains and releases), or system calls becomes worse, CI fails. [Benchmarks/README.md](Benchmarks/README.md) tells you how to compare the benchmarks before and after a change. It also tells you how to find where the time goes.
