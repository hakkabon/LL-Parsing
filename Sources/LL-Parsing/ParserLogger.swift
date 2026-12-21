//
//  GrammarLogger.swift
//  LL-Parsing
//
//  Created by Ulf Akerstedt-Inoue on 2025/09/21.
//  Copyright © 2025 hakkabon software. All rights reserved.
//

#if canImport(OSLog)
import OSLog
#endif

/// Keeps diagnostics optional and the parsing product portable to platforms
/// where Apple's unified logging module is unavailable.
enum LLParserLog {
    #if canImport(OSLog)
    private static let log = OSLog(subsystem: "com.grammar.hakkabon", category: "LL(1)")
    private static let logger = Logger(log)

    static func trace(_ message: @autoclosure () -> String) {
        // Keep terminal/production descriptions out of the parser hot loop
        // unless this category's debug logging is actually enabled. Logger's
        // own gate is too late if we render the autoclosure before calling it.
        writeIfEnabled(log.isEnabled(type: .debug), message: message) { rendered in
            logger.trace("\(rendered, privacy: .public)")
        }
    }

    static func warning(_ message: @autoclosure () -> String) {
        let rendered = message()
        logger.warning("\(rendered, privacy: .public)")
    }
    #else
    static func trace(_ message: @autoclosure () -> String) {}
    static func warning(_ message: @autoclosure () -> String) {}
    #endif

    /// The shared lazy gate is independent of host logging configuration, so
    /// tests can verify both disabled and enabled delivery deterministically.
    static func writeIfEnabled(_ enabled: Bool, message: () -> String, write: (String) -> Void) {
        guard enabled else { return }
        write(message())
    }

}
