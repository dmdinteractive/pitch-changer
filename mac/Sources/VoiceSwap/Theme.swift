import AppKit
import CoreText
import SwiftUI

/// Palace of Delights look: cream paper, black ink, sage-teal accent, typewriter type,
/// like a hand-labelled technical diagram.
enum Theme {
    static let paper = Color(red: 0xF7 / 255, green: 0xF2 / 255, blue: 0xE3 / 255)
    static let ink = Color.black
    static let teal = Color(red: 0x61 / 255, green: 0x8C / 255, blue: 0x80 / 255)
    static let grey = Color(red: 0x8C / 255, green: 0x83 / 255, blue: 0x79 / 255)

    /// "Courier Prime" if its font files are bundled (mac/Resources/Fonts), otherwise Courier New,
    /// the same fallback the website uses.
    private(set) static var family = "Courier New"

    static func registerFonts() {
        let urls = (Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: "Fonts") ?? [])
        for url in urls { CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) }
        if NSFont(name: "CourierPrime-Regular", size: 12) != nil { family = "Courier Prime" }
    }

    static func type(_ size: CGFloat, bold: Bool = false, italic: Bool = false) -> Font {
        var f = Font.custom(family, size: size)
        if bold { f = f.bold() }
        if italic { f = f.italic() }
        return f
    }
}

/// A heading in a thin ink box, like the website's section titles.
struct BoxedTitle: View {
    let text: String
    var size: CGFloat = 24
    var body: some View {
        Text(text)
            .font(Theme.type(size))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 12).padding(.vertical, 2)
            .overlay(Rectangle().stroke(Theme.ink, lineWidth: 1.5))
    }
}

/// The website's button: ink outline on paper, inverted while pressed.
struct InkButtonStyle: ButtonStyle {
    var filled = false
    func makeBody(configuration: Configuration) -> some View {
        let inverted = filled != configuration.isPressed
        return configuration.label
            .font(Theme.type(15))
            .padding(.horizontal, 16).padding(.vertical, 6)
            .foregroundStyle(inverted ? Theme.paper : Theme.ink)
            .background(inverted ? Theme.ink : Theme.paper)
            .overlay(Rectangle().stroke(Theme.ink, lineWidth: 1.5))
            .contentShape(Rectangle())
    }
}
