// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import Foundation

public enum VideoFilter: String, CaseIterable, Sendable, Codable {
    case none
    case ntscComposite = "ntsc-composite"
    case ntscSVideo = "ntsc-svideo"
    case ntscRGB = "ntsc-rgb"
    case ntscMono = "ntsc-mono"
    case hq2x
    case hq3x
    case scale2x
    case scale3x

    enum GPUFilter: Equatable {
        case scale2x
        case scale3x
        case hq2x
        case hq3x

        var scale: Int {
            switch self {
            case .scale2x, .hq2x: return 2
            case .scale3x, .hq3x: return 3
            }
        }
    }

    public var displayName: String {
        switch self {
        case .none: return "None"
        case .ntscComposite: return "NTSC Composite"
        case .ntscSVideo: return "NTSC S-Video"
        case .ntscRGB: return "NTSC RGB"
        case .ntscMono: return "NTSC Monochrome"
        case .hq2x: return "hq2x"
        case .hq3x: return "hq3x"
        case .scale2x: return "Scale2x"
        case .scale3x: return "Scale3x"
        }
    }

    var gpuFilter: GPUFilter? {
        switch self {
        case .scale2x: return .scale2x
        case .scale3x: return .scale3x
        case .hq2x: return .hq2x
        case .hq3x: return .hq3x
        case .none, .ntscComposite, .ntscSVideo, .ntscRGB, .ntscMono: return nil
        }
    }

    public var helperFilter: VideoFilter {
        gpuFilter == nil ? self : .none
    }

    public var publishedSize: (width: Int, height: Int) {
        switch self {
        case .none, .hq2x, .hq3x, .scale2x, .scale3x: return (256, 240)
        case .ntscComposite, .ntscSVideo, .ntscRGB, .ntscMono: return (602, 240)
        }
    }

    public var outputSize: (width: Int, height: Int) {
        switch self {
        case .none: return (256, 240)
        case .hq2x, .scale2x: return (512, 480)
        case .ntscComposite, .ntscSVideo, .ntscRGB, .ntscMono: return (602, 480)
        case .hq3x, .scale3x: return (768, 720)
        }
    }
}
