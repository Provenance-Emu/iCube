// Common/UI/Settings/SwiftUI/CpuEngine+Resolved.swift
// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

extension CpuEngine {
  /// The native recompiler follows the running binary's architecture, including under translation.
  static var nativeJit: CpuEngine? {
    #if arch(arm64)
    return .jitARM64
    #elseif arch(x86_64)
    return .jit64
    #else
    return nil
    #endif
  }

  static func choices(acquiredJit: Bool, native: CpuEngine? = nativeJit) -> [CpuEngine] {
    var engines: [CpuEngine] = [.interpreter, .cachedInterpreter, .cachedInterpreterIR]
    if acquiredJit, let native { engines.append(native) }
    return engines
  }

  /// Resolve imported preferences for this process only. Never rewrite an explicit interpreter.
  static func resolved(stored: CpuEngine, acquiredJit: Bool, native: CpuEngine? = nativeJit) -> CpuEngine {
    switch stored {
    case .jitARM64, .jit64: return acquiredJit ? (native ?? .cachedInterpreter) : .cachedInterpreter
    case .interpreter, .cachedInterpreter, .cachedInterpreterIR: return stored
    }
  }

  /// Compact label for pause-menu badges.
  var shortName: String {
    switch self {
    case .interpreter: return "INT"
    case .cachedInterpreter: return "CIR"
    case .cachedInterpreterIR: return "CIR-IR"
    case .jit64, .jitARM64: return "JIT"
    }
  }
}
