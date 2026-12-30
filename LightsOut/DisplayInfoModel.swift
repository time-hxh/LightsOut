//
//  DisplayInfoModel.swift
//  BlackoutTest


import SwiftUI
import CoreGraphics

enum DisplayState {
    case mirrored
    case disconnected
    case pending
    case active
    
    func isOff() -> Bool {
        switch self {
        case .mirrored, .disconnected:
            return true
        default:
            return false
        }
    }
}

class DisplayInfo: ObservableObject, Identifiable, Hashable {
    let id: CGDirectDisplayID
    let isBuiltin: Bool
    @Published var name: String
    @Published var isPrimary: Bool
    @Published var state: DisplayState {
        didSet {
            print("Display '\(name)' changed state to '\(state)'")
        }
    }
    var mirroredTo: [DisplayInfo] = []
    var mirrorSource: DisplayInfo?

    init(id: CGDirectDisplayID, name: String, state: DisplayState, isPrimary: Bool, isBuiltin: Bool = false) {
        self.id = id
        self.isBuiltin = isBuiltin
        self.name = name
        self.state = state
        self.isPrimary = isPrimary
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
    
    static func == (lhs: DisplayInfo, rhs: DisplayInfo) -> Bool {
        return lhs.id == rhs.id
    }
}
