import ArchiveKit
import Darwin

// The helper ProcessBenchmarks extracts in: what the app does first when it's started to extract.
exit(ExtractionProcess.serve(CommandLine.arguments) ?? EX_USAGE)
