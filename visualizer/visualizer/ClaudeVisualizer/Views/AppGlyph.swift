import SwiftUI
import TicToolsTheme
import AppKit
import ClaudeVisualizerCore

/// Header brand slot (popover + dashboard), per theme (owner spec 2026-10-01):
/// Retro draws the small awake pixel blob, Standard the SF Symbol `brain.fill`
/// in the purple accent. Never the blob-in-CRT dock icon. The theme comes from
/// the surface root (`themeRoot`), like the wordmark beside it, so
/// switching the theme swaps the glyph live.
struct AppGlyph: View {
    @Environment(\.visualTheme) private var theme

    var body: some View {
        glyph
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var glyph: some View {
        switch MenuBarIconStyle.headerGlyph(retroTheme: theme.isRetro) {
        case .asset(let name):
            // 18 pt = the artwork's 18/36 px renders at 1:1, so every sprite
            // pixel stays square; nearest-neighbour keeps it crisp on any scale.
            Image(name)
                .resizable()
                .interpolation(.none)
                .frame(width: 18, height: 18)
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Color.purple)
        }
    }
}

/// The menu-bar icon (#6, spec 2026-10-01): the pixel blob in Retro, the SF
/// Symbol brain in Standard. The template flag is set explicitly: a
/// MenuBarExtra label draws a template image in the menu bar's own colour
/// (light or dark bar) and a non-template image exactly as drawn.
@MainActor
enum MenuBarBlobImage {
    private static var cache: [String: NSImage] = [:]

    static func image(artwork: MenuBarIconStyle.Artwork,
                      state: MenuBarIconStyle.ArtworkState,
                      treatment: MenuBarIconStyle.Treatment) -> NSImage {
        switch artwork {
        case .pixelBlob: return blob(state: state, treatment: treatment)
        case .brainSymbol: return brain(state: state, treatment: treatment)
        }
    }

    private static func blob(state: MenuBarIconStyle.ArtworkState,
                             treatment: MenuBarIconStyle.Treatment) -> NSImage {
        let name = MenuBarIconStyle.assetName(state: state, treatment: treatment)
        if let cached = cache[name] { return cached }
        let size = NSSize(width: 18, height: 18)
        let image = (NSImage(named: name)?.copy() as? NSImage) ?? NSImage(size: size)
        image.size = size
        image.isTemplate = treatment == .monochromeTemplate
        cache[name] = image
        return image
    }

    private static func brain(state: MenuBarIconStyle.ArtworkState,
                              treatment: MenuBarIconStyle.Treatment) -> NSImage {
        let name = MenuBarIconStyle.symbolName(state: state)
        let key = "\(name)|\(treatment == .coloured ? "colour" : "template")"
        if let cached = cache[key] { return cached }
        var config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        if treatment == .coloured {
            config = config.applying(NSImage.SymbolConfiguration(paletteColors: [.systemPurple]))
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) ?? NSImage(size: NSSize(width: 18, height: 18))
        image.isTemplate = treatment == .monochromeTemplate
        cache[key] = image
        return image
    }
}
