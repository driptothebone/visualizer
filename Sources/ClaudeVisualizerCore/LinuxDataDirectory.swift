#if os(Linux)
import Foundation

/// The Linux collector's data folder (docs/LINUX-COLLECTOR-PLAN.md, P2):
/// `$XDG_DATA_HOME/visualizer`, or `~/.local/share/visualizer` when
/// `XDG_DATA_HOME` is unset, empty or not absolute (the XDG Base Directory
/// rule). The collector keeps its key list, access log, settings,
/// `state.json` and `control.sock` there, and the `visualizer` command-line
/// tool built for Linux dials that socket by default.
///
/// Linux only: on a Mac this file compiles to nothing and the app's own
/// folder (`VisualizerPaths`) is unchanged.
public enum LinuxDataDirectory {
    public static let folderName = "visualizer"
    public static let environmentKey = "XDG_DATA_HOME"

    public static func url(environment: [String: String] = ProcessInfo.processInfo.environment,
                           home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> URL {
        if let base = environment[environmentKey], base.hasPrefix("/") {
            return URL(fileURLWithPath: base, isDirectory: true)
                .appendingPathComponent(folderName, isDirectory: true).standardizedFileURL
        }
        return home.appendingPathComponent(".local/share", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true).standardizedFileURL
    }
}
#endif
