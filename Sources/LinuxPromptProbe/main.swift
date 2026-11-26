import ClaudeVisualizerCore
import Foundation

// Test helper for CollectorLinuxTests (Linux only): runs the CLI's real hidden
// prompt (`VisualizerCLISecrets.readHidden`) so a test can drive it through a
// pseudo-terminal. It reports only the SHAPE of the result on standard output
// (never the text), and keeps no data.

switch VisualizerCLISecrets.readHidden(prompt: "probe> ") {
case nil:
    print("result: none")
case let text? where text.isEmpty:
    print("result: empty")
case let text?:
    print("result: \(text.count) characters")
}
