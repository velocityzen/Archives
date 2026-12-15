# Benchmarks

This package holds the performance benchmarks for ArchiveKit. They use the [ordo-one/benchmark](https://github.com/ordo-one/benchmark) package. The benchmarks are in a separate package so that ArchiveKit does not depend on the benchmark package.

Each benchmark records these metrics for each extraction:

- Wall clock time, and CPU time divided into user time and system time
- Instructions and system calls
- Malloc count, malloc bytes, and bytes not freed
- Object allocations, retains, and releases
- Peak resident memory

Most of the work of an extraction is system calls. Thus the system call count and the system time tell you as much about where the time goes as the user time does.

Each sample (one measured run) extracts one archive into a new, empty folder. The benchmarks do not measure the time to make that folder or to remove the extracted items.

A shape is the tree of files and folders that an archive holds. A shape always gives the same archive. The benchmarks write each archive with libarchive the first time that they need it. The archive then stays in `ArchiveKitBenchmarks-corpus-<version>` in the temporary folder, for later runs.

## Suites

The benchmarks are in three suites. Each suite is an executable target of this package:

| Target | Covers |
| --- | --- |
| `ShapeBenchmarks` | Each shape in the list below, extracted from a tar archive in the benchmark process |
| `FormatBenchmarks` | The same tree as tar, tar.gz, tar.bz2, tar.xz, zip, and 7z archives, and one 16 MiB file as .gz and .bz2 |
| `ProcessBenchmarks` | Extraction in a helper process, as the app does it, of one file, 1,000 files, 1,000 quarantined files, and one 64 MiB file |

`ShapeBenchmarks` extracts these shapes:

- 100 and 1,000 small files
- One 64 MiB file
- 64 nested folders
- Files with paths longer than `PATH_MAX`
- Hard links
- Empty folders
- A quarantined archive

A benchmark with `(baseline)` in its name is a reference benchmark. It does the same job as the benchmark next to it, in a different way. The difference between the two shows how much an optimization can win back.

- `libarchive (baseline)` extracts with libarchive only. It runs the same loop as `archive_read_extract` in libarchive, with the options that ArchiveKit gives its writer. It leaves out the work that ArchiveKit does itself. ArchiveKit examines the path of each entry, makes hard links with its own code, and quarantines items. At the end, it sets the mode and times of each folder.
- `libarchive without checks (baseline)` gives the writer only the options for times and modes. The writer does not look for symlinks on the path to each entry, or for macOS metadata. The difference between the two libarchive reference benchmarks is the cost of these two steps in libarchive.
- `libarchive and setxattr (baseline)` quarantines the items that libarchive wrote. It sets the quarantine attribute on the full path of each item. This is the simplest method, but it cannot reach a path longer than `PATH_MAX`.
- `in process (baseline)` runs ArchiveKit in the benchmark process. The difference from `helper` is the cost of starting a helper process and reading its messages.
- `tar (baseline)` runs the macOS `tar` command, which is bsdtar. bsdtar is libarchive in a separate process.

There is no RAR benchmark, because libarchive cannot write RAR archives.

## Running

The benchmarks need Swift 6.4 or later and macOS 27. The malloc statistics come from the malloc interposer (a library that intercepts calls to malloc) of the benchmark package. Thus you do not install anything.

Run each command in this file in the `ArchiveKit/Benchmarks` folder. To run all the benchmarks:

```bash
swift package benchmark
```

To run one suite, give its target:

```bash
swift package benchmark --target ShapeBenchmarks
```

To run the benchmarks whose names match a regular expression, give `--filter`. The expression must match the whole name, without its `(n: …)` or `(format: …)` tag. Thus a filter selects all the sizes or formats of a benchmark:

```bash
swift package benchmark --filter "files.*"
```

To list the benchmarks without running them:

```bash
swift package benchmark list
```

## Comparing before and after a change

A baseline is a recorded set of benchmark results. To compare a change with the code before it:

1. Before you change the code, record a baseline named `main`:

   ```bash
   swift package --allow-writing-to-package-directory benchmark baseline update main
   ```

2. Make the change.
3. Compare the new code with the `main` baseline:

   ```bash
   swift package benchmark baseline compare main
   ```

The benchmark package saves baselines in `.benchmarkBaselines/`. `.gitignore` excludes this folder, because a baseline is comparable only on the machine that recorded it.

The counts of mallocs, object allocations, ARC operations (retains and releases), and system calls are the same on each run of the same extraction. Thus look at these counts first. The times change with the load on the machine and with its disk. Before you compare times, stop other work on the machine.

The times include the overhead (extra work) of the benchmark package: its malloc hooks, its ARC hooks, and its threads. In the benchmarks, the extraction of 1,000 files took about 35% longer than the same libarchive loop in a plain C program. Thus compare a benchmark with the reference benchmark next to it, because both have the same overhead. Do not compare it with times that you measured in a different way.

To make sure that no count increased too much since the `main` baseline, run:

```bash
swift package benchmark baseline check main
```

`baseline check` looks only at the medians of five counts: mallocs, object allocations, retains, releases, and system calls. If the count of mallocs, object allocations, retains, or releases increases by more than 2%, it fails. If the system call count increases by more than 50 calls, it also fails. The threshold for system calls is larger, because the threads of the benchmark package make some calls while an extraction runs.

`baseline compare` shows the times and the other metrics, but they never make `baseline check` fail. The thresholds are `checkedTolerance` and `syscallAllowance` in [BenchmarkSupport.swift](Sources/BenchmarkSupport/BenchmarkSupport.swift).

`baseline check` does not compare the counts of two types of benchmark: extraction in a helper process, and `tar`. In these benchmarks, the counts in the benchmark process change with timing. The messages from a helper arrive in a different number of reads on each run. The benchmark process only waits for the `tar` process.

## Continuous integration

The [Benchmarks workflow](../../.github/workflows/benchmarks.yml) runs on each pull request and on each push to `main`. For a pull request, it compares the benchmarks with those of its base branch. For a push, it compares them with those of the commit before the push. The job summary shows the change in each metric.

If a count of allocations, ARC operations, or system calls increases past its threshold, the job fails. The job log then shows each count that went past its threshold. An improvement passes.

`baseline check base head` builds no code. It compares two recorded baselines and takes its thresholds from the `base` baseline. Thus a change to a threshold, for example to `checkedTolerance`, applies from the next commit. The workflow compares the commit that makes the change with the old thresholds.

## Profiling

To print the call stacks that make the allocations in each benchmark, with the most frequent first, run:

```bash
swift package benchmark --target ShapeBenchmarks --filter "files" --allocation-stacks
```

Each suite is an ordinary executable. When you start it on its own, it runs all its benchmarks. Thus you can profile it in Instruments or debug it in lldb. To build a suite, run:

```bash
swift build -c release --product ShapeBenchmarks
```

To see where the time of an extraction goes, record a time profile of the suite that you built. Give `--filter` to select its benchmarks. Then read the heaviest frames, which are the functions that appear most often in the profile:

```bash
xcrun xctrace record --template "Time Profiler" --output shapes.trace --launch -- "$(swift build -c release --show-bin-path)/ShapeBenchmarks" --filter "files"
```
