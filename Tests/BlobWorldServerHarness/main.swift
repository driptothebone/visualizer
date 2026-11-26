import Foundation
import Network
import Darwin

guard CommandLine.arguments.count == 4,
      let port = UInt16(CommandLine.arguments[1]) else {
    FileHandle.standardError.write(Data("usage: harness <port> <web-root> <state-path>\n".utf8))
    exit(EXIT_FAILURE)
}

let webRoot = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let statePath = URL(fileURLWithPath: CommandLine.arguments[3])
let server: BlobWorldHTTPServer

do {
    server = try BlobWorldHTTPServer(
        port: port,
        webRoot: webRoot,
        statePath: statePath
    )
} catch {
    FileHandle.standardError.write(Data("Blob World test harness failed to construct: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let signalQueue = DispatchQueue(label: "com.local.visualizer.blob-world-test-signals")
let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
let terminateSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
func stopCleanly() {
    server.stop()
    exit(EXIT_SUCCESS)
}
interruptSource.setEventHandler(handler: stopCleanly)
terminateSource.setEventHandler(handler: stopCleanly)
interruptSource.resume()
terminateSource.resume()

server.start(
    onReady: {
        FileHandle.standardOutput.write(Data("READY http://127.0.0.1:\(port)\n".utf8))
    },
    onFailure: { error in
        FileHandle.standardError.write(Data("Blob World listener failed: \(error)\n".utf8))
        exit(EXIT_FAILURE)
    }
)

dispatchMain()
