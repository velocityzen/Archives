import ArchiveKit
import Darwin

// Extracts as ExtractionProcess asks, for ArchiveKit's tests.
exit(ExtractionProcess.serve(CommandLine.arguments) ?? EX_USAGE)
