//
//  ConfigurationError.swift
//  LightsOut
//
//

import Foundation
import CoreGraphics

struct DisplayError: Error, Identifiable {
    let id = UUID()
    var msg: String
    var requiresReset: Bool = true
}
