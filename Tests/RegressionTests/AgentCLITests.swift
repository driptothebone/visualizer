import Foundation
import ClaudeVisualizerCore

/// The agent-cli lane's checks: named access keys, the listeners that accept
/// them, the local control channel, the `visualizer` CLI and the app wiring.
/// Each area lives in its own file and registers here, so the areas can grow
/// independently.
func runAgentCLITests() {
    let temporaryEntries = AgentCLITemporaryEntries()
    runAgentCLIKeyTests()
    runAgentCLIListenerTests()
    runAgentCLIControlTests()
    runAgentCLICommandTests()
    runAgentCLIAppTests()
    runAgentCLIUITests()
    runAgentCLIHostTests()
    temporaryEntries.expectNoneLeft()
    print("Agent CLI checks passed")
}
