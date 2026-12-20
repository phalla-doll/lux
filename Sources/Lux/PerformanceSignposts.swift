import os

/// Centralized `os_signpost` intervals for Instruments profiling (Points of Interest / os_signpost).
enum LuxSignpost {
    private static let logger = Logger(subsystem: "com.phalla.lux", category: "performance")
    static let signposter = OSSignposter(logger: logger)
}
