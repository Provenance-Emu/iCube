// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Metal
import PVSlangRuntime

extension FilterChain {
  convenience init(iCubeDevice device: MTLDevice) throws {
    try self.init(device: device)
    applyICubeDiagnostics()
  }

  func applyICubeDiagnostics(defaults: UserDefaults = .standard) {
    var options = Diagnostics()
    options.useSourceAtUnboundFirstPassBindingZero = defaults.object(forKey: "shader_compat_pass0_source_b0") as? Bool ?? true
    options.usePreviousOutputAtUnboundBindingZero = defaults.object(forKey: "shader_compat_prev_output_b0") as? Bool ?? true
    #if DEBUG
    options.forceBGRA8 = defaults.bool(forKey: "shader_debug_force_bgra8")
    options.forcePreviousOutputAtBindingZero = defaults.bool(forKey: "shader_debug_force_prev_output_binding0")
    options.mapSourceSemantics = defaults.bool(forKey: "shader_debug_map_source_semantics")
    options.forceFirstBindingChecker = defaults.bool(forKey: "shader_debug_binding0_checker")
    options.forceAllCheckers = defaults.bool(forKey: "shader_debug_force_all_checker")
    options.logOnce = defaults.object(forKey: "shader_debug_log_once") as? Bool ?? true
    #else
    options.logOnce = false
    #endif
    diagnostics = options
  }
}
