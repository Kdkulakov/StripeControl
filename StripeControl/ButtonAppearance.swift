import AppKit

struct ButtonColor: Codable, Equatable {
    var red: UInt8
    var green: UInt8
    var blue: UInt8

    static let graphite = ButtonColor(red: 48, green: 48, blue: 48)

    init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init?(color: NSColor) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        func channel(_ value: CGFloat) -> UInt8 {
            UInt8((min(max(value, 0), 1) * 255).rounded())
        }
        self.init(red: channel(rgb.redComponent), green: channel(rgb.greenComponent), blue: channel(rgb.blueComponent))
    }

    var background: NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }

    var foreground: NSColor {
        func linear(_ channel: UInt8) -> Double {
            let value = Double(channel) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        return luminance > 0.179 ? .black : .white
    }
}

enum ButtonIcon: String, Codable, CaseIterable {
    case app
    case folder
    case document = "doc.text"
    case browser = "globe"
    case search = "magnifyingglass"
    case keyboard
    case command
    case terminal
    case link
    case play = "play.fill"
    case audio = "speaker.wave.2"
    case camera
    case star = "star.fill"
    case bolt = "bolt.fill"
    case checkmark
    case gear

    var title: String {
        switch self {
        case .app: "Application"
        case .folder: "Folder"
        case .document: "Document"
        case .browser: "Globe"
        case .search: "Search"
        case .keyboard: "Keyboard"
        case .command: "Command"
        case .terminal: "Terminal"
        case .link: "Link"
        case .play: "Play"
        case .audio: "Audio"
        case .camera: "Camera"
        case .star: "Star"
        case .bolt: "Bolt"
        case .checkmark: "Checkmark"
        case .gear: "Gear"
        }
    }
}
