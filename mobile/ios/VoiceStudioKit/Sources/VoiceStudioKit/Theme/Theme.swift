import Foundation

public enum Appearance: String, CaseIterable, Codable, Sendable { case light, dark }
public enum ThemeMode: String, CaseIterable, Codable, Sendable { case light, dark, system }
public struct ThemePreferences: Codable, Sendable, Equatable {
    public var mode: ThemeMode = .dark
    public var lightPalette = "default"
    public var darkPalette = "default"
    public init() {}
    // Tolerant decoding: a missing key or an unknown mode from another app
    // version keeps the default instead of discarding every saved choice.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? c.decodeIfPresent(ThemeMode.self, forKey: .mode)) ?? .dark
        lightPalette = (try? c.decodeIfPresent(String.self, forKey: .lightPalette)) ?? "default"
        darkPalette = (try? c.decodeIfPresent(String.self, forKey: .darkPalette)) ?? "default"
    }
    public func appearance(system: Appearance) -> Appearance {
        mode == .system ? system : (mode == .light ? .light : .dark)
    }
    public func palette(system: Appearance) -> String { appearance(system: system) == .light ? lightPalette : darkPalette }
}
public struct Theme: Sendable {
    public let colors: [String: VSTokens.RGBA]
    public let appearance: Appearance
    public init(palette: String = "default", appearance: Appearance = .dark) {
        self.appearance = appearance
        let fallback = VSTokens.palettes.first { $0.id == "default" }!
        let selected = VSTokens.palettes.first { $0.id == palette } ?? fallback
        var resolved = (appearance == .dark ? selected.dark : selected.light) ?? (appearance == .dark ? fallback.dark : fallback.light)!
        // Batvia's default dark theme. Preserve the other upstream palettes and semantic status colors.
        if palette == "default", appearance == .dark {
            let gold = VSTokens.RGBA(0.89, 0.75, 0.43, 1)
            let ink = VSTokens.RGBA(0.055, 0.065, 0.095, 1)
            for role in ["accent", "focus", "messageAction"] { resolved[role] = gold }
            for role in ["accentForeground", "messageActionForeground"] { resolved[role] = ink }
            resolved["messageActionHover"] = VSTokens.RGBA(0.96, 0.83, 0.55, 1)
            resolved["canvas"] = ink
            for role in ["chrome", "toolbar", "sidebar"] { resolved[role] = VSTokens.RGBA(0.075, 0.085, 0.115, 1) }
            resolved["surface"] = VSTokens.RGBA(0.10, 0.125, 0.17, 1)
            resolved["surfaceRaised"] = VSTokens.RGBA(0.14, 0.16, 0.21, 1)
            resolved["surfaceOverlay"] = resolved["surfaceRaised"]
        }
        colors = resolved
    }
    public subscript(role: String) -> VSTokens.RGBA { colors[role] ?? colors["text"]! }
    public static func paletteLabel(_ palette: VSTokens.Palette, l10n: L10n) -> String {
        palette.id == "default" ? l10n.t("themeAppearance.default") : palette.label
    }
    public static var titleTypeSize: Double { VSTokens.textEditor.lineHeight }
    public static var compactInset: Double { min(16, VSTokens.spacingInset) }
    public static var controlTypeSize: Double { max(17, VSTokens.textUi.size) }
}
