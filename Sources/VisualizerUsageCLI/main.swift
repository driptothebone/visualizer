import Foundation
import ClaudeVisualizerCore

/// The `visualizer` command-line tool's process shell. The whole CLI lives in
/// Core (`VisualizerCLI`), which asks the running app over its private control
/// socket, so the regression suite drives it without spawning this process.
///
/// The bundled file keeps its old name (`Contents/Resources/visualizer-api`),
/// but the read-only HTTP API it once spoke to is retired (#192): under any
/// name it is the full `visualizer` CLI.
exit(VisualizerCLI.main(Array(CommandLine.arguments.dropFirst())))
