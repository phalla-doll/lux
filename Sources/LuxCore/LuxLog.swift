import os

/// Loggers shared by Lux and LuxHiDPIHelper. Read them with:
/// `log show --predicate 'subsystem == "com.phalla.lux"' --last 1h`
public enum LuxLog {
    private static let subsystem = "com.phalla.lux"

    public static let ddc = Logger(subsystem: subsystem, category: "ddc")
    public static let display = Logger(subsystem: subsystem, category: "display")
    public static let helper = Logger(subsystem: subsystem, category: "helper")
    public static let input = Logger(subsystem: subsystem, category: "input")
}
