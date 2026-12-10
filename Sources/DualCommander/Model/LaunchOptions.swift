import Foundation

/// Command-line overrides, used for scripted checks of the app on throwaway folders:
/// `DualCommander --left /tmp/a --right /tmp/b`. They win over any restored session.
struct LaunchOptions: Equatable {
    var leftPath: String?
    var rightPath: String?

    init(leftPath: String? = nil, rightPath: String? = nil) {
        self.leftPath = leftPath
        self.rightPath = rightPath
    }

    init(arguments: [String]) {
        var it = arguments.dropFirst().makeIterator()
        while let arg = it.next() {
            switch arg {
            case "--left": leftPath = it.next().flatMap(Self.absolute)
            case "--right": rightPath = it.next().flatMap(Self.absolute)
            default: continue
            }
        }
    }

    /// Only absolute paths are taken; anything else is ignored.
    private static func absolute(_ s: String) -> String? { s.hasPrefix("/") ? PathUtil.normalize(s) : nil }

    static let current = LaunchOptions(arguments: ProcessInfo.processInfo.arguments)
}
