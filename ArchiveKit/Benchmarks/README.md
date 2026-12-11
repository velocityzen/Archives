# Benchmarks

Performance benchmarks for ArchiveKit, built on [ordo-one/benchmark](https://github.com/ordo-one/benchmark). They live in their own package so ArchiveKit never depends on the benchmark package.

Every benchmark records the following, **per extraction**:

- wall clock time, and CPU time split into user and system
- instructions and system calls
- malloc count and bytes, and bytes not freed
- object allocations, retains and releases
- peak resident memory

An extraction is mostly system calls, so the system call count and system time say as much about where its time goes as user time does.

Each sample extracts one archive into a new, empty folder. Making that folder and removing what was extracted aren't measured. Archives are written with libarchive the first time a benchmark needs them, and kept in the temporary folder, in `ArchiveKitBenchmarks-corpus-<version>`, for later runs. A shape always writes the same archive.

## Suites

| Target | Covers |
| --- | --- |
| `ShapeBenchmarks` | Each shape of tree from a tar, in this process: 100 and 1,000 small files, one 64 MiB file, 64 nested folders, files under paths past PATH_MAX, hard links, empty folders, and a quarantined archive |
| `FormatBenchmarks` | The same tree in tar, tar.gz, tar.bz2, tar.xz, zip and 7z, and one 16 MiB file as .gz and .bz2 |
| `ProcessBenchmarks` | Extracting in a helper process, as the app does, for one file, 1,000 files, 1,000 quarantined files and one 64 MiB file |

Entries marked `(baseline)` do the same job another way. The gap between a baseline and the benchmark next to it is what an optimization can win back.

- `libarchive (baseline)` extracts with libarchive alone. It runs the loop libarchive's own `archive_read_extract` runs, with the options ArchiveKit gives its writer. ArchiveKit's own work is left out: checking each entry's path, making hard links itself, quarantining, and finishing folders.
- `libarchive without checks (baseline)` gives the writer only times and modes. It doesn't check for symlinks on the way to each entry, or for macOS metadata. The gap between the two libarchive baselines is what libarchive's checks cost.
- `libarchive and setxattr (baseline)` quarantines what libarchive wrote by setting the attribute on each full path. That's the simplest way to do it, though it can't reach a path past PATH_MAX.
- `in process (baseline)` is ArchiveKit in the benchmark's own process. The gap to `helper` is what starting a helper and hearing from it costs.
- `tar (baseline)` runs macOS's `tar`, bsdtar, which is libarchive in a process of its own.

RAR isn't benchmarked, because libarchive can't write it.

## Running

Requires Swift 6.4 or later and macOS 27. Malloc statistics come from the benchmark package's malloc interposer, so there is nothing to install.

Run everything from this directory:

```bash
swift package benchmark
```

Run one suite, or the benchmarks whose names match a regular expression. The expression must match the whole name without its `(n: …)` or `(format: …)` tags, so a filter selects every size or format of a benchmark:

```bash
swift package benchmark --target ShapeBenchmarks
```

```bash
swift package benchmark --filter "files.*"
```

List the benchmarks without running them:

```bash
swift package benchmark list
```

## Comparing before and after a change

Record a baseline, make the change, then compare the new code against it:

```bash
swift package --allow-writing-to-package-directory benchmark baseline update main
```

```bash
swift package benchmark baseline compare main
```

Baselines are saved in `.benchmarkBaselines/`, which is not committed: they are only comparable on the machine that recorded them.

Malloc, object-allocation, ARC and system call counts are the same on every run of the same extraction, so they are the numbers to watch first. Times move with the machine's load and its disk, so close other work before comparing them.

Times include the benchmark package's own overhead: its malloc and ARC hooks, and its threads. Extracting 1,000 files took about 35% longer here than the same libarchive loop in a plain C program. Compare a benchmark with the baseline next to it, which pays the same overhead, not with times measured some other way.

`baseline check` fails only when one of those five counts gets worse at the median. An allocation, retain or release count fails when it grows by more than 2%. System calls fail when they grow by more than 50, because the benchmark's own threads make some calls for as long as an extraction runs. Times and the other metrics are reported by `compare`, but never fail a check. The tolerances are `checkedTolerance` and `syscallAllowance` in [BenchmarkSupport.swift](Sources/BenchmarkSupport/BenchmarkSupport.swift).

Some counts aren't checked: those of extracting in a helper, and those of running `tar`. Their counts in this process move with how many reads the helper's messages arrive in.

```bash
swift package benchmark baseline check main
```

## Continuous integration

The [Benchmarks workflow](../../.github/workflows/benchmarks.yml) runs on every pull request, against its base branch, and on every push to `main`, against the commit it was pushed on top of. The job summary lists every metric's change. The job fails when an allocation, ARC or system call count regresses, and the job log shows every count that crossed its threshold. An improvement passes.

`baseline check base head` builds nothing: it compares two recorded baselines and takes its thresholds from the base one. So a change to the thresholds or the tolerance applies from the commit after it, and the commit that makes it is still checked against the old ones.

## Finding where allocations come from

Print the call stacks behind each benchmark's allocations, most frequent first:

```bash
swift package benchmark --target ShapeBenchmarks --filter "files" --allocation-stacks
```

## Profiling

Each suite is an ordinary executable that runs all of its benchmarks when launched on its own, so it can be profiled in Instruments or debugged in lldb:

```bash
swift build -c release --product ShapeBenchmarks
```

To see where an extraction's time goes, record a time profile of one suite with its benchmarks filtered, and read the heaviest frames:

```bash
xcrun xctrace record --template "Time Profiler" --output shapes.trace --launch -- "$(swift build -c release --show-bin-path)/ShapeBenchmarks" --filter "files"
```
