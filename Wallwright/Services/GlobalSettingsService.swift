//
//  GlobalSettingsService.swift
//  Wallwright
//
//  Created by Haren on 2023/9/2.
//

import AVFoundation
import Cocoa
import Combine
import SwiftUI
import ServiceManagement
import Carbon.HIToolbox
import os

enum GSPlayback: String, CaseIterable, Identifiable, Codable {
    var id: Self { self }
    case keepRunning, mute, pause, stop
}

/// Maps to `AVLayerVideoGravity` (`VideoWallpaperView.makeNSView`) and the equivalent
/// `CALayerContentsGravity` (`StaticImageWallpaperView.makeNSView`) — kept as this app's own enum
/// rather than storing either raw string directly so a future macOS SDK change to either type's
/// cases can't silently corrupt a saved settings file. The two computed properties below each
/// return the correct native static member for their own type (`.resizeAspectFill` etc. on each),
/// not a shared raw string — the two types likely don't share the same underlying string values
/// (`CALayerContentsGravity`'s are short, `AVLayerVideoGravity`'s are `AVLayerVideoGravity`-
/// prefixed, going by every other paired Apple API of this kind), that's just never relied on
/// here. Both produce the same visual behavior for their respective view type.
enum GSVideoFit: String, CaseIterable, Identifiable, Codable {
    var id: Self { self }
    case fill, fit, stretch

    var label: String {
        switch self {
        case .fill: return "Fill"
        case .fit: return "Fit"
        case .stretch: return "Stretch"
        }
    }

    var videoGravity: AVLayerVideoGravity {
        switch self {
        case .fill: return .resizeAspectFill
        case .fit: return .resizeAspect
        case .stretch: return .resize
        }
    }

    var contentsGravity: CALayerContentsGravity {
        switch self {
        case .fill: return .resizeAspectFill
        case .fit: return .resizeAspect
        case .stretch: return .resize
        }
    }
}

/// Where the clock actually sits on screen is purely drag-and-drop now (see `clockDraggable`/
/// `clockCustomOrigins`) — this only controls how its lines align to each other within that
/// draggable block (ragged-left, centered, or ragged-right), the same way a text editor's
/// alignment buttons would, not where the block itself lives on the desktop.
enum GSClockTextAlignment: String, CaseIterable, Identifiable, Codable {
    var id: Self { self }
    case left, center, right

    var label: String {
        switch self {
        case .left: return "Left"
        case .center: return "Center"
        case .right: return "Right"
        }
    }
}

/// Named "Format" rather than "Font" in the UI — every case but `summit` really is just a font
/// swap for the day line, but `summit` selects a whole different layout (greeting + time-of-day
/// word + divider lines, ported from the Summit Rainmeter skin — see `ClockOverlayView`'s Summit
/// rendering path), not something a single font substitution could express.
enum GSClockFormat: String, CaseIterable, Identifiable, Codable {
    var id: Self { self }
    case system, anurati, quicksand, electroharmonix, summit

    var label: String {
        switch self {
        case .system: return "System"
        case .anurati: return "Anurati"
        case .quicksand: return "Quicksand"
        case .electroharmonix: return "Electroharmonix"
        case .summit: return "Summit"
        }
    }

    /// nil means "use the system font" — resolved with a weight/size at the call site. Summit's
    /// body text (everything but the day glyph) uses Hero Bold, bundled alongside Electroharmonix
    /// from the same Rainmeter skin.
    var postscriptName: String? {
        switch self {
        case .system: return nil
        case .anurati: return "Anurati-Regular"
        case .quicksand: return "Quicksand-Bold"
        case .electroharmonix: return "Electroharmonix-Regular"
        case .summit: return "Hero-Bold"
        }
    }
}

/// A plain RGBA color, Codable independent of SwiftUI/AppKit's own (non-Codable) `Color`/`NSColor`
/// — backs the user-built custom gradient's two stops (see `GSClockColor.custom` and
/// `GlobalSettings.clockCustomGradientStart`/`End`), which need arbitrary colors a fixed enum case
/// can't hold.
struct GSColor: Codable, Equatable, Hashable {
    var red: Double
    var green: Double
    var blue: Double
    var opacity: Double

    static let black = GSColor(red: 0, green: 0, blue: 0, opacity: 1)

    var color: Color { Color(red: red, green: green, blue: blue, opacity: opacity) }
    var nsColor: NSColor { NSColor(color) }

    init(red: Double, green: Double, blue: Double, opacity: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.opacity = opacity
    }

    init(_ color: Color) {
        let ns = (NSColor(color).usingColorSpace(.deviceRGB)) ?? NSColor(color)
        red = ns.redComponent
        green = ns.greenComponent
        blue = ns.blueComponent
        opacity = ns.alphaComponent
    }
}

/// A user-saved two-stop gradient for one specific wallpaper, overriding `GSClockColor.custom`'s
/// own live wallpaper-matched extraction for just that wallpaper. See
/// `GlobalSettings.clockCustomGradientOverrides`.
struct GSWallpaperGradientOverride: Codable, Equatable {
    var start: GSColor
    var end: GSColor
    var horizontal: Bool = false
}

/// One wallpaper's whole clock setup, position included. Every wallpaper gets one the first
/// time it's shown, so none ever inherits whatever the previous wallpaper left behind. Show/hide
/// and drag mode stay global: they're app controls, not part of a wallpaper's look.
struct GSWallpaperClockPreset: Codable, Equatable {
    var dayFont: GSClockFormat
    var dayFontSize: Double
    var dateFontSize: Double
    var timeFontSize: Double
    var color: GSClockColor
    var textAlignment: GSClockTextAlignment
    var showSeconds: Bool
    var use24HourTime: Bool
    var summitLineLength: Double
    var opacity: Double
    /// Per screen, same shape as `GlobalSettings.clockCustomOrigins`. Nil means centered.
    var origins: [String: CGPoint]?

    init(from settings: GlobalSettings) {
        dayFont = settings.clockDayFont
        dayFontSize = settings.clockDayFontSize
        dateFontSize = settings.clockDateFontSize
        timeFontSize = settings.clockTimeFontSize
        color = settings.clockColor
        textAlignment = settings.clockTextAlignment
        showSeconds = settings.clockShowSeconds
        use24HourTime = settings.clockUse24HourTime
        summitLineLength = settings.clockSummitLineLength
        opacity = settings.clockOpacity
        origins = settings.clockCustomOrigins
    }

    func apply(to settings: inout GlobalSettings) {
        settings.clockDayFont = dayFont
        settings.clockDayFontSize = dayFontSize
        settings.clockDateFontSize = dateFontSize
        settings.clockTimeFontSize = timeFontSize
        settings.clockColor = color
        settings.clockTextAlignment = textAlignment
        settings.clockShowSeconds = showSeconds
        settings.clockUse24HourTime = use24HourTime
        settings.clockSummitLineLength = summitLineLength
        settings.clockOpacity = opacity
        settings.clockCustomOrigins = origins
    }
}

enum GSClockColor: String, CaseIterable, Identifiable, Codable {
    var id: Self { self }
    // All 4 black/white combinations (both directions, both orientations) plus the user-built
    // gradient come first in `allCases` — `ClockColorPicker` shows gradients before solids, since
    // that's the more distinctive/less-common choice worth surfacing first.
    case gradientBlackToWhiteVertical, gradientWhiteToBlackVertical
    case gradientBlackToWhiteHorizontal, gradientWhiteToBlackHorizontal
    /// A two-stop gradient that follows the active wallpaper by default — a saved per-wallpaper
    /// tweak (`GlobalSettings.clockCustomGradientOverrides`) wins when one exists, otherwise it's
    /// the live WCAG-guarded extraction (`GlobalSettings.wcagGuardedDynamicGradient`), otherwise
    /// (no extraction yet at all, a brief launch-time gap) the plain manually-set
    /// `clockCustomGradientStart`/`End`/`Horizontal` fields. None of those colors live on this
    /// case itself (a String-backed enum can't hold arbitrary associated data while staying
    /// simply Codable and backward-compatible with settings files saved before this existed) —
    /// see `GlobalSettings.resolvedClockGradient`, which resolves all of this.
    case custom
    // Mostly neutrals plus a handful of high-contrast accents — not a full rainbow, but enough
    // that most people find something close to what they want.
    case white, black, gray, red, orange, yellow, green, mint, cyan, blue, purple, pink

    /// Solid color for the swatch preview and (for non-gradient cases) the actual text fill.
    /// Gradient cases (including `.custom`) resolve to a plain gray here — only used as a
    /// fallback since they're drawn via `gradientColors`/`resolvedClockGradient` instead.
    var color: Color {
        switch self {
        case .white: return .white
        case .black: return .black
        case .gray: return .gray
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .mint: return .mint
        case .cyan: return .cyan
        case .blue: return .blue
        case .purple: return .purple
        case .pink: return .pink
        case .gradientBlackToWhiteVertical, .gradientWhiteToBlackVertical,
             .gradientBlackToWhiteHorizontal, .gradientWhiteToBlackHorizontal, .custom:
            return .gray
        }
    }

    var nsColor: NSColor { NSColor(color) }

    /// Non-nil for the fixed gradient cases — (start, end) colors for the swatch preview and the
    /// actual text fill. `.custom` deliberately excluded: its colors live on `GlobalSettings`, not
    /// this case, so resolving it needs `GlobalSettings.resolvedClockGradient` instead.
    var gradientColors: (NSColor, NSColor)? {
        switch self {
        case .gradientBlackToWhiteVertical, .gradientBlackToWhiteHorizontal: return (.black, .white)
        case .gradientWhiteToBlackVertical, .gradientWhiteToBlackHorizontal: return (.white, .black)
        default: return nil
        }
    }

    var isGradient: Bool { self == .custom || gradientColors != nil }

    /// Non-nil (and matches `gradientColors`) only for the gradient cases — whether the swatch
    /// preview and actual text fill run left-to-right or top-to-bottom.
    var gradientIsHorizontal: Bool {
        switch self {
        case .gradientBlackToWhiteHorizontal, .gradientWhiteToBlackHorizontal: return true
        default: return false
        }
    }
}

enum GSAppearance: String, CaseIterable, Identifiable, Codable {
    var id: Self { self }
    case light, dark, followSystem
}

struct GlobalSettings: Codable, Equatable {

    // MARK: Playback
    var otherApplicationFocused = GSPlayback.keepRunning
    // Defaults to `.pause`, unlike the other four policies here — confirmed live (2026-08-09) that
    // with everything left at `.keepRunning`, the video decoder keeps running at full rate the
    // entire time the screen is locked or another app is genuinely fullscreen, even though nothing
    // on any display can possibly show it. Unlike `otherApplicationFocused` (the wallpaper can
    // still be visible around a non-fullscreen window) or `laptopOnBattery` (a real, subjective
    // battery-vs-experience tradeoff), there's no legitimate reason to prefer `.keepRunning` here —
    // this is also the mechanism that catches lock screen/screensaver, via window occlusion (see
    // FullscreenAppMonitor).
    var otherApplicationFullscreen = GSPlayback.pause
    var otherApplicationPlayingAudio = GSPlayback.keepRunning
    // Defaults to `.pause` — same reasoning as `otherApplicationFullscreen` above: a display that's
    // provably asleep cannot show anything to anyone, on any screen, so decoding through it is pure
    // waste with no offsetting benefit.
    var displayAsleep = GSPlayback.pause
    var laptopOnBattery = GSPlayback.keepRunning
    // Defaults to `.pause`, same reasoning as `otherApplicationFullscreen`/`displayAsleep` above —
    // thermal throttling or a near-empty battery are both states where nothing on any display
    // benefits from continued decode. See `PowerConditionMonitor`.
    var lowPowerConditions = GSPlayback.pause

    // MARK: Automatic Setup
    var autoStart = false

    // MARK: Inbox
    /// The ntfy.sh topic name `NtfyInboxTransport` subscribes to — deliberately empty by default,
    /// not a real value, even though this app ships with source public on GitHub: a topic is only
    /// a "loose secret," and a default value here would be committed to source and visible to
    /// anyone browsing the repo, letting them push links into any user's inbox who never bothered
    /// to set their own. Each user picks (and should keep private) their own long, hard-to-guess
    /// topic string.
    var inboxNtfyTopic = ""

    // MARK: macOS
    var adjustMenuBarTint = true

    // MARK: Wallpaper Display
    /// Read once, at `AVPlayerView` creation (`VideoWallpaperView.makeNSView`) — changing this
    /// triggers `AppDelegate.rebuildWallpaperWindows()` (see this service's `$settings` subscription
    /// below) rather than threading a live value through `updateNSView`, the same tradeoff this
    /// codebase already makes for other settings that affect how the wallpaper window itself is
    /// built, not just how it behaves.
    var videoFit = GSVideoFit.fill

    // MARK: Appearance
    var appearance = GSAppearance.followSystem
    /// Whether the main library and Settings windows use real desktop-blurring vibrancy
    /// (`WindowGlassBackground`) or a standard opaque `NSColor.windowBackgroundColor` fill. On by
    /// default to match the look introduced this session; off falls back to the plain look these
    /// windows always had before, for anyone who'd rather not pay the (window-frontmost-only, via
    /// `.followsWindowActiveState`) compositing cost of continuously blurring an actively-playing
    /// video wallpaper behind the window.
    var windowVibrancy = true
    var showClockOverlay = false
    var clockDayFont = GSClockFormat.anurati
    /// Defaults to following the wallpaper rather than a fixed solid color — only matters the
    /// first time someone who's never touched this setting turns the clock overlay on at all
    /// (`showClockOverlay` itself still defaults to off). Anyone who already has a saved
    /// `clockColor` value keeps it exactly as-is: this only changes what a *missing* key decodes
    /// to (see `init(from decoder:)` below), never an existing choice.
    var clockColor = GSClockColor.custom
    /// The vestigial manual fallback for `.custom` — only ever actually drawn in the brief gap
    /// before the first `PaletteExporter` extraction completes at launch, since `.custom`
    /// otherwise always resolves through the live wallpaper match or a saved per-wallpaper
    /// override instead (see `resolvedClockGradient`). Kept rather than removed: still a real,
    /// reachable (if narrow) code path, and removing it would just be a stored property with
    /// nothing left reading it in the common case, not nothing reading it at all.
    var clockCustomGradientStart = GSColor.black
    var clockCustomGradientEnd = GSColor.black
    var clockCustomGradientHorizontal = false
    /// Multiplies every alpha the clock overlay draws with (text, shadow, Summit's divider
    /// lines) — 1.0 is today's existing look, unchanged. Purely a draw-time value, so it doesn't
    /// affect `ClockOverlayWindow`'s size/position math and never needs a window rebuild, just a
    /// redraw (already covered by `ClockOverlayView`'s existing "redraw on any settings change"
    /// subscription).
    var clockOpacity: Double = 1.0
    var clockTextAlignment = GSClockTextAlignment.center
    /// Independent point sizes per line — each dialed in separately rather than derived from a
    /// single master size.
    var clockDayFontSize: Double = 80
    var clockDateFontSize: Double = 18
    var clockTimeFontSize: Double = 18
    var clockShowSeconds = false
    var clockUse24HourTime = false
    /// Summit format only — the top/bottom divider lines' length. Previously derived from
    /// `clockDateFontSize` (so it could never grow past whatever that was set to); broken out
    /// into its own independent slider.
    var clockSummitLineLength: Double = 30
    /// Whether the clock overlay currently accepts mouse events so it can be dragged — off by
    /// default so it stays click-through like the rest of the desktop.
    var clockDraggable = false
    /// Per-screen drag position (screenId → window origin in screen coordinates). This is now the
    /// *only* thing that decides where the clock sits on screen — until the user drags it at
    /// least once on a given screen, it just defaults to that screen's center.
    var clockCustomOrigins: [String: CGPoint]? = nil
    /// Per-wallpaper hand-tweaks to `.custom`'s live wallpaper match, keyed by `WEWallpaper.id`.
    /// A wallpaper with no entry here just uses its own live `PaletteExporter.current`
    /// extraction — this only matters once the user actually adjusts and saves a tweak for a
    /// specific wallpaper via `ClockColorPicker`'s Custom editor.
    var clockCustomGradientOverrides: [String: GSWallpaperGradientOverride]? = nil
    /// Each wallpaper's clock profile, keyed by `WEWallpaper.id`.
    var clockWallpaperPresets: [String: GSWallpaperClockPreset]? = nil
    /// What a wallpaper without a profile starts from (always with `.custom` color). Captured
    /// once, so later edits to one wallpaper don't change what new ones start with.
    var clockDefaultProfile: GSWallpaperClockPreset? = nil

    /// `true` for every gradient case, including `.custom` — `GSClockColor.isGradient` already
    /// covers this; kept here too so callers reading through `GlobalSettings` don't need to reach
    /// into `clockColor` separately.
    var resolvedClockIsGradient: Bool { clockColor.isGradient }

    /// Resolves `clockColor` to its actual gradient endpoints/direction. `.custom` follows the
    /// active wallpaper by default: a saved per-wallpaper tweak
    /// (`clockCustomGradientOverrides`) wins when one exists for the exact wallpaper the current
    /// `PaletteExporter.current` extraction is for (a stale override for some *other* wallpaper,
    /// still present in the dictionary but not relevant right now, must never leak through);
    /// otherwise it's the live WCAG-guarded extraction; otherwise (no extraction yet at all, a
    /// brief gap right at launch) the plain manually-set `clockCustomGradientStart`/`End`/
    /// `Horizontal` fields. Every other gradient case resolves exactly as
    /// `GSClockColor.gradientColors` already did. Nil for solid colors.
    var resolvedClockGradient: (start: NSColor, end: NSColor, horizontal: Bool)? {
        if clockColor == .custom {
            guard let palette = PaletteExporter.current else {
                return (clockCustomGradientStart.nsColor, clockCustomGradientEnd.nsColor, clockCustomGradientHorizontal)
            }
            if let override = clockCustomGradientOverrides?[palette.wallpaperId] {
                return (override.start.nsColor, override.end.nsColor, override.horizontal)
            }
            return Self.wcagGuardedDynamicGradient(for: palette)
        }
        guard let (start, end) = clockColor.gradientColors else { return nil }
        return (start, end, clockColor.gradientIsHorizontal)
    }

    /// A flat `(accent, vibrant)` pairing has no contrast guarantee at all — a dark wallpaper
    /// whose extracted accent/vibrant are both dark tones (navy + maroon, say) would render dark
    /// text on a dark background. Anchoring one gradient stop to a near-white/near-black neutral
    /// and clamping the extracted stop to a safe brightness range keeps every pairing readable
    /// while still carrying each wallpaper's actual hue through that stop. The "neutral" stop
    /// itself carries a faint trace of the same hue (low saturation, held at a safe brightness)
    /// rather than being flat gray — confirmed live across several wallpapers that without this,
    /// every dark wallpaper (most of this app's own library) produced the exact same literal
    /// white, reading as disconnected from the actual image rather than wallpaper-matched.
    /// Horizontal, not vertical — every line this overlay draws (day/date/time, each gradient
    /// painted within just that one line's own box) is short and wide, so a vertical gradient's
    /// transition is compressed into each glyph's own small height and barely reads, while
    /// horizontal stretches the full color range across the line's much greater width. The
    /// colored stop is always `accent` (the wallpaper's second-most-common distinct color, by
    /// definition — not `vibrant`, the most *saturated* one regardless of frequency) in both
    /// branches, per explicit spec: one stop is the wallpaper's own 2nd-most-common color, the
    /// other is whichever neutral (white/black) is the opposite of whatever's most present.
    /// Shared between `resolvedClockGradient` (the actual render) and `ClockColorPicker`'s swatch
    /// preview, so the two can't drift apart.
    static func wcagGuardedDynamicGradient(for palette: PaletteExporter.ResolvedColors) -> (start: NSColor, end: NSColor, horizontal: Bool) {
        let extracted = palette.accent
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        extracted.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        // Per spec, the neutral is the opposite of whichever color is MOST PRESENT — the
        // dominant bucket's own lightness, not `palette.isDark` (the whole image's *average*
        // luminance, used for the exported ricing JSON instead — a different, valid question).
        // A wallpaper whose dominant tone is a light gray, scattered with enough small dark
        // detail to pull the overall average below the dark threshold, should still get a black
        // neutral (dominant is light), not white (average reads dark) — the two can disagree.
        var dr: CGFloat = 0, dg: CGFloat = 0, db: CGFloat = 0, da: CGFloat = 0
        palette.dominant.getRed(&dr, green: &dg, blue: &db, alpha: &da)
        let dominantIsDark = (0.299 * dr + 0.587 * dg + 0.114 * db) < 0.5
        if dominantIsDark {
            let neutral = NSColor(hue: hue, saturation: 0.08, brightness: 0.98, alpha: 1)
            let boosted = NSColor(hue: hue, saturation: min(saturation * 1.15, 0.85), brightness: max(brightness, 0.80), alpha: 1)
            return (neutral, boosted, true)
        } else {
            let neutral = NSColor(hue: hue, saturation: 0.12, brightness: 0.10, alpha: 1)
            let deepened = NSColor(hue: hue, saturation: max(saturation, 0.60), brightness: min(brightness * 0.40, 0.32), alpha: 1)
            return (neutral, deepened, true)
        }
    }

    // MARK: Misc
    /// The `steamcmd` login name used for Workshop downloads — a one-time setup step happens
    /// outside the app (installing steamcmd and logging in once in Terminal, which caches
    /// credentials locally and handles Steam Guard interactively), and this is just which cached
    /// account the app should tell steamcmd to reuse afterward. See SteamWorkshopService.
    var steamUsername: String? = nil

    /// On (default): every Steam Workshop search here is unconditionally scoped to Age Rating
    /// "Everyone" and Category "Wallpaper" — no Mature/Questionable results, no Preset/Asset
    /// clutter. Off: those two filters are simply not sent, same as any other optional Workshop
    /// filter this app doesn't apply by default. See `WorkshopTag.requiredCategoryTag`/
    /// `.requiredAgeRatingTag`'s own doc comments for why they exist; this setting is what makes
    /// "mandatory" actually mean "mandatory while this is on," not an unconditional hardcode.
    var steamWorkshopSafeMode = true

    // MARK: Hotkeys
    @ClearableHotkey var pauseHotkey: Hotkey? = Self.defaultPauseHotkey
    @ClearableHotkey var muteHotkey: Hotkey? = Self.defaultMuteHotkey
    @ClearableHotkey var clockHotkey: Hotkey? = Self.defaultClockHotkey
    @ClearableHotkey var playlistNextHotkey: Hotkey? = Self.defaultPlaylistNextHotkey
    @ClearableHotkey var playlistPreviousHotkey: Hotkey? = Self.defaultPlaylistPreviousHotkey
    /// Opens the library's search from any app. See `QuickSwitcher`.
    @ClearableHotkey var quickSwitcherHotkey: Hotkey? = Self.defaultQuickSwitcherHotkey

    private static let defaultQuickSwitcherHotkey = Hotkey(keyCode: UInt16(kVK_ANSI_K), modifiers: NSEvent.ModifierFlags([.command, .control]).rawValue, characters: "K")
    private static let defaultPauseHotkey = Hotkey(keyCode: UInt16(kVK_ANSI_P), modifiers: NSEvent.ModifierFlags([.command, .control]).rawValue, characters: "P")
    private static let defaultMuteHotkey = Hotkey(keyCode: UInt16(kVK_ANSI_W), modifiers: NSEvent.ModifierFlags([.command, .control]).rawValue, characters: "W")
    private static let defaultClockHotkey = Hotkey(keyCode: UInt16(kVK_ANSI_C), modifiers: NSEvent.ModifierFlags([.command, .control]).rawValue, characters: "C")
    // ⌃⌘S was the original default here, but that combo is already "Show Filter Results" (see
    // ReservedShortcuts.swift) — shipping a default that collides with a fixed app shortcut meant
    // every fresh install started with a conflict warning already showing. ⌃⌘N doesn't clash with
    // anything in ReservedShortcuts.all or the other configurable hotkeys' defaults above.
    private static let defaultPlaylistNextHotkey = Hotkey(keyCode: UInt16(kVK_ANSI_N), modifiers: NSEvent.ModifierFlags([.command, .control]).rawValue, characters: "N")
    private static let defaultPlaylistPreviousHotkey = Hotkey(keyCode: UInt16(kVK_ANSI_N), modifiers: NSEvent.ModifierFlags([.command, .control, .shift]).rawValue, characters: "N")

    init() {}

    /// Hand-written instead of synthesized: the synthesized decoder uses `decode` (required, not
    /// `decodeIfPresent`) even for properties with a default value, so it throws on ANY missing
    /// key — meaning adding a single new setting field made every older saved settings file fail
    /// to decode at all, silently resetting the *entire* struct back to defaults. Confirmed live
    /// (2026-07-26) as the actual cause behind every "it reset everything" report this session.
    /// Every field below is wrapped in `try?` rather than a plain `try`: that covers both a
    /// missing key (decodeIfPresent already returns nil for that) AND a key that's present but
    /// no longer valid — e.g. removing a GSClockColor case after someone had it selected would
    /// otherwise throw on a value that exists but doesn't match any remaining case, which is a
    /// different failure mode than "missing" and wasn't covered by decodeIfPresent alone. Either
    /// way, a bad/missing field now only ever affects that one field, not the whole struct.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        otherApplicationFocused = (try? c.decodeIfPresent(GSPlayback.self, forKey: .otherApplicationFocused)) ?? nil ?? .keepRunning
        // `.pause`, not `.keepRunning` — matches the property's own new default (see its doc
        // comment). Someone who saved settings before this change never made an active choice for
        // this field either way, so there's nothing to preserve by keeping the old implicit value.
        otherApplicationFullscreen = (try? c.decodeIfPresent(GSPlayback.self, forKey: .otherApplicationFullscreen)) ?? nil ?? .pause
        otherApplicationPlayingAudio = (try? c.decodeIfPresent(GSPlayback.self, forKey: .otherApplicationPlayingAudio)) ?? nil ?? .keepRunning
        displayAsleep = (try? c.decodeIfPresent(GSPlayback.self, forKey: .displayAsleep)) ?? nil ?? .pause
        laptopOnBattery = (try? c.decodeIfPresent(GSPlayback.self, forKey: .laptopOnBattery)) ?? nil ?? .keepRunning
        lowPowerConditions = (try? c.decodeIfPresent(GSPlayback.self, forKey: .lowPowerConditions)) ?? nil ?? .pause
        autoStart = (try? c.decodeIfPresent(Bool.self, forKey: .autoStart)) ?? nil ?? false
        inboxNtfyTopic = (try? c.decodeIfPresent(String.self, forKey: .inboxNtfyTopic)) ?? nil ?? ""
        adjustMenuBarTint = (try? c.decodeIfPresent(Bool.self, forKey: .adjustMenuBarTint)) ?? nil ?? true
        videoFit = (try? c.decodeIfPresent(GSVideoFit.self, forKey: .videoFit)) ?? nil ?? .fill
        appearance = (try? c.decodeIfPresent(GSAppearance.self, forKey: .appearance)) ?? nil ?? .followSystem
        windowVibrancy = (try? c.decodeIfPresent(Bool.self, forKey: .windowVibrancy)) ?? nil ?? true
        showClockOverlay = (try? c.decodeIfPresent(Bool.self, forKey: .showClockOverlay)) ?? nil ?? false
        clockDayFont = (try? c.decodeIfPresent(GSClockFormat.self, forKey: .clockDayFont)) ?? nil ?? .anurati
        clockColor = (try? c.decodeIfPresent(GSClockColor.self, forKey: .clockColor)) ?? nil ?? .custom
        clockCustomGradientStart = (try? c.decodeIfPresent(GSColor.self, forKey: .clockCustomGradientStart)) ?? nil ?? .black
        clockCustomGradientEnd = (try? c.decodeIfPresent(GSColor.self, forKey: .clockCustomGradientEnd)) ?? nil ?? .black
        clockCustomGradientHorizontal = (try? c.decodeIfPresent(Bool.self, forKey: .clockCustomGradientHorizontal)) ?? nil ?? false
        clockOpacity = (try? c.decodeIfPresent(Double.self, forKey: .clockOpacity)) ?? nil ?? 1.0
        clockTextAlignment = (try? c.decodeIfPresent(GSClockTextAlignment.self, forKey: .clockTextAlignment)) ?? nil ?? .center
        clockDayFontSize = (try? c.decodeIfPresent(Double.self, forKey: .clockDayFontSize)) ?? nil ?? 80
        clockDateFontSize = (try? c.decodeIfPresent(Double.self, forKey: .clockDateFontSize)) ?? nil ?? 18
        clockTimeFontSize = (try? c.decodeIfPresent(Double.self, forKey: .clockTimeFontSize)) ?? nil ?? 18
        clockShowSeconds = (try? c.decodeIfPresent(Bool.self, forKey: .clockShowSeconds)) ?? nil ?? false
        clockUse24HourTime = (try? c.decodeIfPresent(Bool.self, forKey: .clockUse24HourTime)) ?? nil ?? false
        clockSummitLineLength = (try? c.decodeIfPresent(Double.self, forKey: .clockSummitLineLength)) ?? nil ?? 30
        clockDraggable = (try? c.decodeIfPresent(Bool.self, forKey: .clockDraggable)) ?? nil ?? false
        clockCustomOrigins = (try? c.decodeIfPresent([String: CGPoint].self, forKey: .clockCustomOrigins)) ?? nil
        clockCustomGradientOverrides = (try? c.decodeIfPresent([String: GSWallpaperGradientOverride].self, forKey: .clockCustomGradientOverrides)) ?? nil
        clockWallpaperPresets = (try? c.decodeIfPresent([String: GSWallpaperClockPreset].self, forKey: .clockWallpaperPresets)) ?? nil
        clockDefaultProfile = (try? c.decodeIfPresent(GSWallpaperClockPreset.self, forKey: .clockDefaultProfile)) ?? nil
        steamUsername = (try? c.decodeIfPresent(String.self, forKey: .steamUsername)) ?? nil
        steamWorkshopSafeMode = (try? c.decodeIfPresent(Bool.self, forKey: .steamWorkshopSafeMode)) ?? nil ?? true
        pauseHotkey = c.hotkey(forKey: .pauseHotkey, otherwise: Self.defaultPauseHotkey)
        muteHotkey = c.hotkey(forKey: .muteHotkey, otherwise: Self.defaultMuteHotkey)
        clockHotkey = c.hotkey(forKey: .clockHotkey, otherwise: Self.defaultClockHotkey)
        playlistNextHotkey = c.hotkey(forKey: .playlistNextHotkey, otherwise: Self.defaultPlaylistNextHotkey)
        playlistPreviousHotkey = c.hotkey(forKey: .playlistPreviousHotkey, otherwise: Self.defaultPlaylistPreviousHotkey)
        quickSwitcherHotkey = c.hotkey(forKey: .quickSwitcherHotkey, otherwise: Self.defaultQuickSwitcherHotkey)
    }
}

class GlobalSettingsViewModel: ObservableObject {
    @Published var settings: GlobalSettings
    {
        // `save()` no longer runs here directly — see `settingsSaveCancellable`'s doc comment in
        // `init` for why. `validate()` stays synchronous: it's cheap (no disk I/O) and some of what
        // it does (`NSApp.appearance`) should track the live value immediately, not lag behind a
        // debounce.
        didSet {
            validate()
            saveActiveClockProfile()
        }
    }

    /// Debounces the actual disk write for `settings` — see its own doc comment where it's wired
    /// up in `init`.
    var settingsSaveCancellable: Cancellable?
    
    @Published var selection = 0
    
    @Published var isFirstLaunch = UserDefaults.standard.value(forKey: "IsFirstLaunch") as? Bool ?? true
    
    var didFinishLaunchingNotificationCancellable: Cancellable?
    var didActivateApplicationNotificationCancellable: Cancellable?
    var didCurrentWallpaperChangeCancellable: Cancellable?
    var didAddToLoginItemCancellable: Cancellable?
    var didChangeAdjustMenuBarTintCancellable: Cancellable?
    var didChangeVideoFitCancellable: Cancellable?
    var didChangeShowClockOverlayCancellable: Cancellable?
    var didOtherAudioChangeCancellable: Cancellable?
    var otherAudioPolicyCancellable: Cancellable?
    var otherAudioVolumeCancellable: Cancellable?
    var didBatteryStatusChangeCancellable: Cancellable?
    var didPowerConditionChangeCancellable: Cancellable?
    var didFullscreenChangeCancellable: Cancellable?
    var didDisplaySleepChangeCancellable: Cancellable?
    var didChangeHotkeysCancellable: Cancellable?

    /// Tracked directly here rather than via a dedicated monitor class — `NSWorkspace`'s own
    /// screensDidSleep/didWake notifications are already the real, first-party signal, so there's
    /// nothing to poll or approximate the way BatteryMonitor/FullscreenAppMonitor have to.
    private var isDisplayAsleep = false

    /// The wallpaper whose clock profile is currently loaded into `settings` — the one edits are
    /// saved to. Set only by `activateClockProfile`, so saving and loading can't disagree.
    private var activeClockWallpaperId: String?

    /// Settings live in their own file rather than `UserDefaults` — `UserDefaults.synchronize()`
    /// has been a documented no-op for years, so a write can still be sitting unflushed in
    /// cfprefsd's own async queue if the app dies abruptly (force-quit, crash, `kill`/`pkill`
    /// instead of Quit) right after. Confirmed live: toggling a setting then `kill -9`-ing the
    /// process lost the change even with an explicit `synchronize()` call. A direct atomic file
    /// write completes synchronously — by the time `save()` returns, it's actually on disk.
    /// Deliberately NOT inside `wallpapersDirectory` — that folder is scanned wholesale for
    /// wallpaper packages (ContentViewModel's `wallpapers`), and a stray file sitting in it
    /// gets treated as a corrupt wallpaper entry and shown in the library as a fake "Error" card
    /// (confirmed live: that's exactly what happened when this file lived there).
    private static var settingsFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Wallwright Settings")
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appending(path: "GlobalSettings.json")
    }

    /// Reads the last-saved settings — from the file if present, falling back to the old
    /// `UserDefaults`-backed store for anyone updating from a build before this migration.
    static func loadPersisted() -> GlobalSettings? {
        if let data = try? Data(contentsOf: settingsFileURL),
           let settings = try? JSONDecoder().decode(GlobalSettings.self, from: data) {
            return settings
        }
        if let data = UserDefaults.standard.data(forKey: "GlobalSettings"),
           let settings = try? JSONDecoder().decode(GlobalSettings.self, from: data) {
            return settings
        }
        return nil
    }

    init() {
        self.settings = Self.loadPersisted() ?? GlobalSettings()

        // Add observers
        self.didFinishLaunchingNotificationCancellable =
        NotificationCenter.default.publisher(for: NSApplication.didFinishLaunchingNotification)
            .sink { [weak self] _ in self?.didFinishLaunchingNotification() }
    }
    
    deinit {
        didActivateApplicationNotificationCancellable?.cancel()
        didFinishLaunchingNotificationCancellable?.cancel()
        didCurrentWallpaperChangeCancellable?.cancel()
        didAddToLoginItemCancellable?.cancel()
        didChangeAdjustMenuBarTintCancellable?.cancel()
        didChangeShowClockOverlayCancellable?.cancel()
        didOtherAudioChangeCancellable?.cancel()
        otherAudioPolicyCancellable?.cancel()
        otherAudioVolumeCancellable?.cancel()
        didBatteryStatusChangeCancellable?.cancel()
        didPowerConditionChangeCancellable?.cancel()
        didFullscreenChangeCancellable?.cancel()
        didDisplaySleepChangeCancellable?.cancel()
        didChangeHotkeysCancellable?.cancel()
        settingsSaveCancellable?.cancel()
    }
    
    func didFinishLaunchingNotification() {
        self.didActivateApplicationNotificationCancellable =
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .sink { [weak self] _ in self?.activateApplicationDidChange() }
        
        // Subscribed to the whole per-screen `wallpapers` dictionary (there's no publisher for
        // just "the main screen's entry"), so this fires on ANY screen's wallpaper changing, not
        // just the main one. `lastMainWallpaper` filters that down to only the cases where the
        // main screen's own wallpaper actually differs — confirmed live (2026-08-07) that, on a
        // multi-display setup, changing a *different* screen's wallpaper was redundantly
        // re-running `didCurrentWallpaperChange`'s image branch (a "slow, 1-2s" IPC call) for a
        // main-screen wallpaper that hadn't changed at all.
        var lastMainWallpaper: WEWallpaper?
        self.didCurrentWallpaperChangeCancellable =
        AppDelegate.shared.wallpaperViewModel.$wallpapers
            .sink { [weak self] wallpapers in
                let mainId = WallpaperViewModel.mainScreenId()
                guard let wp = wallpapers[mainId] else { return }
                guard lastMainWallpaper == nil
                    || !wp.wallpaperDirectory.isSameWallpaperDirectory(as: lastMainWallpaper!.wallpaperDirectory)
                    || !wp.project.hasSameContent(as: lastMainWallpaper!.project)
                else { return }
                // Before the new clock look is loaded. Not for an edit to the same wallpaper.
                if let last = lastMainWallpaper, !wp.wallpaperDirectory.isSameWallpaperDirectory(as: last.wallpaperDirectory) {
                    AppDelegate.shared.holdClockWindows(for: wp.wallpaperDirectory)
                }
                lastMainWallpaper = wp
                self?.didCurrentWallpaperChange(wp)
            }

        self.didAddToLoginItemCancellable =
        self.$settings
            .removeDuplicates { $0.autoStart == $1.autoStart }
            .map { $0.autoStart }
            // `@Published` emits the current value immediately on subscribe, which otherwise ran
            // this on every single launch, not just an actual toggle, including launches from
            // wherever Xcode or `xcodebuild test` happens to put the built app that run, silently
            // re-registering the SMAppService login item to point at that ephemeral build path
            // instead of leaving an already-correct registration alone. Confirmed live
            // (2026-10-03) via `sfltool dumpbtm`: a login item pointing at a /private/tmp scratch
            // build path, left behind by a test run. Same pattern as this file's other
            // `dropFirst()` sinks further down, which already guard against this exact class of bug.
            .dropFirst()
            .sink { [weak self] in self?.didAddToLoginItem($0) }
        
        self.didChangeAdjustMenuBarTintCancellable =
        self.$settings
            .removeDuplicates { $0.adjustMenuBarTint == $1.adjustMenuBarTint }
            .map { $0.adjustMenuBarTint }
            .sink { [weak self] in self?.didChangeAdjustMenuBarTint($0) }

        // `videoFit` is only ever read once, at `AVPlayerView` creation — `dropFirst()` skips the
        // value this sink receives immediately on subscribe (same reasoning already documented at
        // `didAddToLoginItemCancellable`'s own subscription), so this never rebuilds every wallpaper
        // window as a side effect of simply starting up.
        self.didChangeVideoFitCancellable =
        self.$settings
            .removeDuplicates { $0.videoFit == $1.videoFit }
            .dropFirst()
            // `@Published` fires before it stores the new value, and the rebuilt windows read the
            // stored one, so without this they get the previous choice.
            .receive(on: DispatchQueue.main)
            .sink { _ in AppDelegate.shared.rebuildWallpaperWindows() }

        self.didChangeShowClockOverlayCancellable =
        self.$settings
            // Only fields that change the window's own hierarchy/geometry belong in
            // `ClockLayout`: `ClockOverlayView.init` already subscribes to `$settings` directly
            // and sets `needsDisplay = true` on *any* change (see its own comment), so a purely
            // visual field (color, opacity, gradient, alignment, seconds, 24h) already redraws
            // live in place. Including those too used to make every one of them ALSO close and
            // recreate the whole `NSWindow` hierarchy across every display, confirmed reachable
            // from something as ordinary as dragging the opacity slider or picking a custom
            // gradient color, both visibly flickering. `clockShowSeconds` specifically already
            // has its own dedicated `clockShowSecondsCancellable` in `ClockOverlayView` to
            // restart just its timer, so it needs neither a redraw trigger nor a rebuild.
            // `clockCustomOrigins` is deliberately left out too: it's written continuously while
            // dragging, and rebuilding then would fight the live drag and make the overlay
            // unusable to move. The window already reflects its own new position live.
            .removeDuplicates { AppDelegate.ClockLayout($0) == AppDelegate.ClockLayout($1) }
            // The Size slider fires a settings mutation on every pixel of drag — without this,
            // dragging it triggers dozens of rapid close+recreate cycles on the clock windows,
            // which can race (a new window created before an older one finishes closing) and
            // leave stale windows on screen at old positions. Debouncing collapses a burst of
            // rapid changes into a single rebuild once the value settles.
            .debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .sink { _ in AppDelegate.shared.rebuildClockWindowsIfLayoutChanged() }

        // `settings` used to call `save()` — a full `JSONEncoder` pass + atomic file write +
        // `UserDefaults` write, all synchronous on the main thread — directly from its own
        // `didSet`, on every single mutation. Several Settings sliders (clock opacity/size/spacing
        // in ClockSettings.swift) bind straight to fields inside this struct, and a SwiftUI
        // `Slider` updates its binding continuously through a drag, not just on release — so
        // dragging one fired that full disk write dozens of times per second. Debounced the exact
        // same way the clock-window-rebuild subscription just above already is: collapse a rapid
        // burst into a single write once the value settles. `applicationWillTerminate` (see
        // AppDelegate) flushes any still-pending write synchronously on a normal quit, so this only
        // trades a normal quit's write timing by up to 300ms — a hard kill already couldn't be
        // covered by any app-level code regardless of how `save()` is triggered.
        self.settingsSaveCancellable = self.$settings
            .dropFirst()
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.save() }

        // `.keepRunning` (the default — most users never touch this picker) means nothing ever
        // consumes `OtherAudioMonitor.isOtherAppPlaying`, so there's no reason to run its 2s
        // CoreAudio/AppleScript poll at all in that case. Started/stopped here in response to the
        // policy's actual value, not unconditionally at launch. Also stopped while the global
        // wallpaper volume is silenced (0): confirmed live (2026-10-11) that even with a "pause"/
        // "mute" policy active, this polled every 2s regardless of whether there's any audible
        // wallpaper sound for that policy to actually protect — a muted user got the exact same
        // CoreAudio/AppleScript cost as an unmuted one for nothing.
        updateOtherAudioMonitoring()
        self.otherAudioPolicyCancellable = $settings
            .map(\.otherApplicationPlayingAudio)
            .removeDuplicates()
            .dropFirst() // updateOtherAudioMonitoring() above already covers the initial value
            .sink { [weak self] _ in
                // `@Published` calls this before it stores the new rule, so stopping here undoes
                // whatever the old rule did (unmute or resume). Monitoring then starts again once
                // the new rule is stored.
                OtherAudioMonitor.shared.stop()
                DispatchQueue.main.async { self?.updateOtherAudioMonitoring() }
            }
        self.otherAudioVolumeCancellable = AppDelegate.shared.wallpaperViewModel.$playVolume
            .map { $0 > 0 }
            .removeDuplicates()
            .dropFirst() // updateOtherAudioMonitoring() above already covers the initial value
            // Runs once the new volume is stored; the publisher fires before that.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateOtherAudioMonitoring() }
        self.didOtherAudioChangeCancellable =
        NotificationCenter.default.publisher(for: OtherAudioMonitor.didChangeNotification)
            .sink { [weak self] _ in self?.otherAudioPlayingDidChange() }

        // "Laptop on battery" was a picker that saved a value nobody ever read — confirmed by
        // grep, no code path consumed `settings.laptopOnBattery` before this. Wired up the same
        // way as the other GSPlayback policies above.
        BatteryMonitor.shared.startIfNeeded()
        self.didBatteryStatusChangeCancellable =
        NotificationCenter.default.publisher(for: BatteryMonitor.powerSourceDidChange)
            .sink { [weak self] _ in self?.batteryStatusDidChange() }
        // BatteryMonitor's initial isOnBattery is computed synchronously at init, but the
        // notification above only fires on a later *transition* — without this, launching the
        // app while already unplugged would never apply the policy until the user plugs in and
        // unplugs again.
        batteryStatusDidChange()

        // Same shape as the battery wiring just above — thermal/low-battery/near-zero-brightness
        // via one combined signal (see `PowerConditionMonitor`).
        PowerConditionMonitor.shared.startIfNeeded()
        self.didPowerConditionChangeCancellable =
        NotificationCenter.default.publisher(for: PowerConditionMonitor.didChangeNotification)
            .sink { [weak self] _ in self?.powerConditionDidChange() }
        powerConditionDidChange()

        // "Other Application Fullscreen" and "Display asleep" — same story as laptopOnBattery:
        // both pickers, both saving a value nothing consumed. Wired the same way.
        FullscreenAppMonitor.shared.startIfNeeded()
        self.didFullscreenChangeCancellable =
        NotificationCenter.default.publisher(for: FullscreenAppMonitor.didChangeNotification)
            .sink { [weak self] _ in self?.otherApplicationFullscreenDidChange() }

        self.didDisplaySleepChangeCancellable =
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification))
            .sink { [weak self] notification in
                self?.displaySleepDidChange(isAsleep: notification.name == NSWorkspace.screensDidSleepNotification)
            }

        GlobalHotkeyManager.shared.updatePauseHotkey(settings.pauseHotkey)
        GlobalHotkeyManager.shared.updateMuteHotkey(settings.muteHotkey)
        GlobalHotkeyManager.shared.updateClockHotkey(settings.clockHotkey)
        GlobalHotkeyManager.shared.updatePlaylistNextHotkey(settings.playlistNextHotkey)
        GlobalHotkeyManager.shared.updatePlaylistPreviousHotkey(settings.playlistPreviousHotkey)
        GlobalHotkeyManager.shared.updateQuickSwitcherHotkey(settings.quickSwitcherHotkey)
        self.didChangeHotkeysCancellable =
        self.$settings
            .removeDuplicates {
                $0.pauseHotkey == $1.pauseHotkey && $0.muteHotkey == $1.muteHotkey && $0.clockHotkey == $1.clockHotkey
                && $0.playlistNextHotkey == $1.playlistNextHotkey && $0.playlistPreviousHotkey == $1.playlistPreviousHotkey
                && $0.quickSwitcherHotkey == $1.quickSwitcherHotkey
            }
            .sink { settings in
                GlobalHotkeyManager.shared.updatePauseHotkey(settings.pauseHotkey)
                GlobalHotkeyManager.shared.updateMuteHotkey(settings.muteHotkey)
                GlobalHotkeyManager.shared.updateClockHotkey(settings.clockHotkey)
                GlobalHotkeyManager.shared.updatePlaylistNextHotkey(settings.playlistNextHotkey)
                GlobalHotkeyManager.shared.updatePlaylistPreviousHotkey(settings.playlistPreviousHotkey)
                GlobalHotkeyManager.shared.updateQuickSwitcherHotkey(settings.quickSwitcherHotkey)
            }

        self.validate()
    }

    /// True if any currently-active reason means the wallpaper should stay paused: a manual user
    /// pause, or another GSPlayback policy whose own trigger condition is still true. Every
    /// auto-resume call site checks this instead of just `isPausedByUser` — confirmed live
    /// (2026-07-26) that without it, one policy's resume can silently undo another policy's
    /// pause: launching while on battery correctly paused via the battery policy, but Wallwright
    /// becoming the frontmost app at launch also matches "Other Application Focused"'s own
    /// resume trigger (when that's set to Pause too), and it had no way to know the battery
    /// policy still wanted playback paused.
    private var shouldWallpaperStayPaused: Bool {
        if AppDelegate.shared.wallpaperViewModel.isPausedByUser { return true }
        if BatteryMonitor.shared.isOnBattery && settings.laptopOnBattery == .pause { return true }
        if PowerConditionMonitor.shared.shouldPause && settings.lowPowerConditions == .pause { return true }
        if FullscreenAppMonitor.shared.isOtherAppFullscreen && settings.otherApplicationFullscreen == .pause { return true }
        if isDisplayAsleep && settings.displayAsleep == .pause { return true }
        // Both real, reachable pause triggers (`activateApplicationDidChange`/
        // `otherAudioPlayingDidChange`) were missing here — `shouldWallpaperStayStopped` below
        // already checks its own `.stop` equivalent of the first one; this was the same
        // confirmed-live coordination gap this whole property exists to close (see its own doc
        // comment), just for two policy combinations that slipped through.
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.bundleIdentifier != Bundle.main.bundleIdentifier,
           frontmost.bundleIdentifier != "com.apple.finder",
           settings.otherApplicationFocused == .pause { return true }
        if OtherAudioMonitor.shared.isOtherAppPlaying && settings.otherApplicationPlayingAudio == .pause { return true }
        return false
    }

    /// The `.stop` mirror of `shouldWallpaperStayPaused` above — same shape, same triggers, just
    /// checking `.stop` instead of `.pause`. Multiple `.stop` policies can be active at once (e.g.
    /// on battery AND the display asleep); a resume-from-stop call site must not rebuild the
    /// decoder (or show the window again) while any OTHER `.stop` trigger is still in effect, same
    /// coordination problem `shouldWallpaperStayPaused` already solves for `.pause`.
    private var shouldWallpaperStayStopped: Bool {
        if BatteryMonitor.shared.isOnBattery && settings.laptopOnBattery == .stop { return true }
        if PowerConditionMonitor.shared.shouldPause && settings.lowPowerConditions == .stop { return true }
        if FullscreenAppMonitor.shared.isOtherAppFullscreen && settings.otherApplicationFullscreen == .stop { return true }
        if isDisplayAsleep && settings.displayAsleep == .stop { return true }
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.bundleIdentifier != Bundle.main.bundleIdentifier,
           frontmost.bundleIdentifier != "com.apple.finder",
           settings.otherApplicationFocused == .stop { return true }
        return false
    }

    /// A short, human-readable reason the wallpaper is *currently* paused for a policy reason —
    /// nil when playing, and nil when paused manually (the Pause/Resume button itself already
    /// makes that self-explanatory; this is specifically for the "why did this pause on its own"
    /// case, which used to just show a generic paused state with no explanation). Checked in the
    /// same priority order as `shouldWallpaperStayPaused` above.
    var activePauseReasonText: String? {
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.bundleIdentifier != Bundle.main.bundleIdentifier,
           frontmost.bundleIdentifier != "com.apple.finder" {
            if settings.otherApplicationFocused == .pause { return String(localized: "Paused — another app is focused") }
            if settings.otherApplicationFocused == .stop { return String(localized: "Stopped — another app is focused") }
        }
        if BatteryMonitor.shared.isOnBattery {
            if settings.laptopOnBattery == .pause { return String(localized: "Paused — on battery") }
            if settings.laptopOnBattery == .stop { return String(localized: "Stopped — on battery") }
        }
        if PowerConditionMonitor.shared.shouldPause {
            if settings.lowPowerConditions == .pause { return String(localized: "Paused — power-saving") }
            if settings.lowPowerConditions == .stop { return String(localized: "Stopped — power-saving") }
        }
        if FullscreenAppMonitor.shared.isOtherAppFullscreen {
            if settings.otherApplicationFullscreen == .pause { return String(localized: "Paused — another app is covering the screen") }
            if settings.otherApplicationFullscreen == .stop { return String(localized: "Stopped — another app is covering the screen") }
        }
        if isDisplayAsleep {
            if settings.displayAsleep == .pause { return String(localized: "Paused — display asleep") }
            if settings.displayAsleep == .stop { return String(localized: "Stopped — display asleep") }
        }
        return nil
    }

    /// Applies the "Other Application Playing Audio" policy — mirrors
    /// activateApplicationDidChange/globalSettingsWhenApplicationDidBecomeActive's shape, but
    /// reacting to OtherAudioMonitor's best-effort "is some other app the system's Now Playing
    /// source right now" signal instead of app focus.
    func otherAudioPlayingDidChange() {
        if OtherAudioMonitor.shared.isOtherAppPlaying {
            switch settings.otherApplicationPlayingAudio {
            case .mute:
                AppDelegate.shared.mute()
            case .pause:
                AppDelegate.shared.pause()
            case .keepRunning, .stop:
                break
            }
        } else {
            switch settings.otherApplicationPlayingAudio {
            case .mute:
                guard !AppDelegate.shared.wallpaperViewModel.isMutedByUser else { break }
                AppDelegate.shared.unmute()
            case .pause:
                guard !shouldWallpaperStayPaused else { break }
                AppDelegate.shared.resume()
            case .keepRunning, .stop:
                break
            }
        }
    }

    /// Starts/stops `OtherAudioMonitor`'s poll to match whether the policy actually needs it —
    /// `.keepRunning` never consumes `isOtherAppPlaying` at all (see the two switches above), so
    /// polling then would just be wasted CoreAudio/AppleScript work with nothing acting on the
    /// result. The wallpaper's own volume matters too: see `needsOtherAudioMonitoring`.
    private func updateOtherAudioMonitoring() {
        let wallpaper = AppDelegate.shared.wallpaperViewModel
        if Self.needsOtherAudioMonitoring(
            rule: settings.otherApplicationPlayingAudio, volume: wallpaper.playVolume,
            otherAppPlaying: OtherAudioMonitor.shared.isOtherAppPlaying, mutedByUser: wallpaper.isMutedByUser
        ) {
            OtherAudioMonitor.shared.startIfNeeded()
        } else {
            OtherAudioMonitor.shared.stop()
        }
    }

    /// A silent wallpaper needs no monitoring, with one exception: while the Mute rule is what
    /// silenced it. Stopping then would unmute it, and the next check would mute it again.
    static func needsOtherAudioMonitoring(
        rule: GSPlayback, volume: Float, otherAppPlaying: Bool, mutedByUser: Bool
    ) -> Bool {
        guard rule != .keepRunning else { return false }
        return volume > 0 || (rule == .mute && otherAppPlaying && !mutedByUser)
    }

    /// Applies the "Laptop on battery" policy — same shape as the other GSPlayback reactions
    /// above (guards on `shouldWallpaperStayPaused` so this never overrides a pause the user set
    /// on purpose, and never auto-resumes into that state either).
    func batteryStatusDidChange() {
        if BatteryMonitor.shared.isOnBattery {
            switch settings.laptopOnBattery {
            case .pause:
                AppDelegate.shared.pause()
            case .stop:
                AppDelegate.shared.wallpaperViewModel.isStopped = true
                AppDelegate.shared.pause()
                for window in AppDelegate.shared.wallpaperWindows.values { window.orderOut(nil) }
            case .keepRunning, .mute:
                break
            }
        } else {
            switch settings.laptopOnBattery {
            case .pause:
                guard !shouldWallpaperStayPaused else { break }
                AppDelegate.shared.resume()
            case .stop:
                guard !shouldWallpaperStayStopped else { break }
                AppDelegate.shared.wallpaperViewModel.isStopped = false
                for window in AppDelegate.shared.wallpaperWindows.values { window.orderFront(nil) }
                guard !shouldWallpaperStayPaused else { break }
                AppDelegate.shared.resume()
            case .keepRunning, .mute:
                break
            }
        }
    }

    /// Applies the "Low Power Conditions" policy (thermal throttling or critically low battery —
    /// see `PowerConditionMonitor`) — same shape as `batteryStatusDidChange` above.
    func powerConditionDidChange() {
        if PowerConditionMonitor.shared.shouldPause {
            switch settings.lowPowerConditions {
            case .pause:
                AppDelegate.shared.pause()
            case .stop:
                AppDelegate.shared.wallpaperViewModel.isStopped = true
                AppDelegate.shared.pause()
                for window in AppDelegate.shared.wallpaperWindows.values { window.orderOut(nil) }
            case .keepRunning, .mute:
                break
            }
        } else {
            switch settings.lowPowerConditions {
            case .pause:
                guard !shouldWallpaperStayPaused else { break }
                AppDelegate.shared.resume()
            case .stop:
                guard !shouldWallpaperStayStopped else { break }
                AppDelegate.shared.wallpaperViewModel.isStopped = false
                for window in AppDelegate.shared.wallpaperWindows.values { window.orderFront(nil) }
                guard !shouldWallpaperStayPaused else { break }
                AppDelegate.shared.resume()
            case .keepRunning, .mute:
                break
            }
        }
    }

    /// Applies the "Other Application Fullscreen" policy — same shape as the reactions above.
    func otherApplicationFullscreenDidChange() {
        WWLog.playback.notice("otherApplicationFullscreenDidChange() — isOtherAppFullscreen=\(FullscreenAppMonitor.shared.isOtherAppFullscreen), policy=\(String(describing: self.settings.otherApplicationFullscreen), privacy: .public)")
        if FullscreenAppMonitor.shared.isOtherAppFullscreen {
            switch settings.otherApplicationFullscreen {
            case .pause:
                AppDelegate.shared.pause()
            case .stop:
                AppDelegate.shared.wallpaperViewModel.isStopped = true
                AppDelegate.shared.pause()
                for window in AppDelegate.shared.wallpaperWindows.values { window.orderOut(nil) }
            case .keepRunning, .mute:
                break
            }
        } else {
            switch settings.otherApplicationFullscreen {
            case .pause:
                guard !shouldWallpaperStayPaused else { break }
                AppDelegate.shared.resume()
            case .stop:
                guard !shouldWallpaperStayStopped else { break }
                AppDelegate.shared.wallpaperViewModel.isStopped = false
                for window in AppDelegate.shared.wallpaperWindows.values { window.orderFront(nil) }
                guard !shouldWallpaperStayPaused else {
                    WWLog.playback.notice("otherApplicationFullscreenDidChange() — windows ordered front but shouldWallpaperStayPaused, NOT resuming")
                    break
                }
                WWLog.playback.notice("otherApplicationFullscreenDidChange() — calling AppDelegate.resume()")
                AppDelegate.shared.resume()
            case .keepRunning, .mute:
                break
            }
        }
    }

    /// Applies the "Display asleep" policy — same shape as the reactions above. Distinct from
    /// `VideoWallpaperViewModel`'s own unconditional pause-on-full-system-sleep (which exists
    /// regardless of this setting, since there's no reason to keep decoding video nobody's Mac is
    /// even awake to render); this is the user-configurable layer for just the display sleeping.
    func displaySleepDidChange(isAsleep: Bool) {
        isDisplayAsleep = isAsleep
        if isAsleep {
            switch settings.displayAsleep {
            case .pause:
                AppDelegate.shared.pause()
            case .stop:
                AppDelegate.shared.wallpaperViewModel.isStopped = true
                AppDelegate.shared.pause()
                for window in AppDelegate.shared.wallpaperWindows.values { window.orderOut(nil) }
            case .keepRunning, .mute:
                break
            }
        } else {
            switch settings.displayAsleep {
            case .pause:
                guard !shouldWallpaperStayPaused else { break }
                AppDelegate.shared.resume()
            case .stop:
                guard !shouldWallpaperStayStopped else { break }
                AppDelegate.shared.wallpaperViewModel.isStopped = false
                for window in AppDelegate.shared.wallpaperWindows.values { window.orderFront(nil) }
                guard !shouldWallpaperStayPaused else { break }
                AppDelegate.shared.resume()
            case .keepRunning, .mute:
                break
            }
        }
    }

    func didAddToLoginItem(_ added: Bool) {
        let appService = SMAppService.mainApp
        do {
            if added {
                try appService.register()
            } else {
                try appService.unregister()
            }
        } catch {
            WWLog.settings.error("\(error)")
        }
    }
    
    func didChangeAdjustMenuBarTint(_ newValue: Bool) {
        // `NSScreen.main` is nil during transient states (display sleep/wake, reconfiguration) —
        // force-unwrapping it here was a real crash vector, not just a theoretical one, since this
        // runs in direct response to a settings change the user can trigger at any time.
        guard let mainScreen = NSScreen.main else { return }
        // This fires synchronously on the main thread (this setting's `.sink` has no
        // `.receive(on:)`), and `setDesktopImageURL` is a slow, blocking IPC call to the Dock —
        // same class of bug as the wallpaper-switch lag fixed elsewhere; dispatched off-main here
        // for the same reason.
        DesktopUpdates.refresh {
            if newValue != true {
                if let wallpaper = UserDefaults.standard.url(forKey: "OSWallpaper") {
                    do {
                        try NSWorkspace.shared.setDesktopImageURL(wallpaper, for: mainScreen)
                    } catch {
                        WWLog.settings.error("didChangeAdjustMenuBarTint: failed to restore original wallpaper: \(error)")
                    }
                }
            } else {
                // Was independently reconstructing the "static placeholder" filename here
                // (`staticWP_<hashValue>.tiff`) instead of reusing `setPlacehoderWallpaper` — that
                // hash-based name stopped matching the file `setPlacehoderWallpaper`'s video branch
                // actually writes (`staticWP_current.tiff`, fixed deliberately since `.hashValue`
                // isn't stable across launches) as soon as that fix landed, so this always pointed
                // macOS at a file that was never created. Confirmed live (2026-08-07): the failure
                // ("The file doesn't exist") left the menu bar's tint sampling with nothing valid to
                // read, visible as a washed-out white gradient under the menu bar. Also never
                // handled the image-wallpaper case at all (only ever looked for a video-only TIFF).
                // Delegating to the one already-correct implementation fixes both at once.
                AppDelegate.shared.setPlacehoderWallpaper(with: AppDelegate.shared.wallpaperViewModel.currentWallpaper)
            }
        }
    }
    
    /// Drops the clock profile and custom gradient saved for a folder. Callable from any thread:
    /// importers run both on and off the main one.
    static func forgetClockSettings(forWallpaperAt directory: URL) {
        let id = directory.standardizedFileURL.path
        let forget = { AppDelegate.shared.globalSettingsViewModel.forgetClockSettings(forWallpaperId: id) }
        if Thread.isMainThread { forget() } else { DispatchQueue.main.async(execute: forget) }
    }

    private func forgetClockSettings(forWallpaperId id: String) {
        // The deleted wallpaper may still be the active one. Without this, `didSet` would save
        // the live settings straight back under its id.
        if activeClockWallpaperId == id { activeClockWallpaperId = nil }
        guard settings.clockWallpaperPresets?[id] != nil || settings.clockCustomGradientOverrides?[id] != nil else { return }
        var next = settings
        next.clockWallpaperPresets?[id] = nil
        next.clockCustomGradientOverrides?[id] = nil
        settings = next
    }

    /// Loads `wallpaper`'s clock profile, creating it first if it has none.
    func activateClockProfile(for wallpaper: WEWallpaper) {
        var next = settings
        let fallback = next.clockDefaultProfile ?? GSWallpaperClockPreset(from: next)
        next.clockDefaultProfile = fallback
        var profile: GSWallpaperClockPreset
        if let saved = next.clockWallpaperPresets?[wallpaper.id] {
            profile = saved
        } else {
            profile = fallback
            profile.color = .custom
        }
        let moved = next.clockCustomOrigins != profile.origins
        profile.apply(to: &next)
        next.clockWallpaperPresets = (next.clockWallpaperPresets ?? [:]).merging([wallpaper.id: profile]) { $1 }

        activeClockWallpaperId = nil
        settings = next
        activeClockWallpaperId = wallpaper.id
        // The clock-window rebuild subscription ignores position (it changes on every drag
        // step), so a profile with a different position has to move the windows itself.
        if moved { AppDelegate.shared.rebuildClockWindows() }
    }

    /// Whether new wallpapers would already start like the clock on screen. Color is ignored:
    /// they always start on `.custom`.
    var isClockLayoutTheStartingOne: Bool {
        guard let fallback = settings.clockDefaultProfile else { return false }
        var current = GSWallpaperClockPreset(from: settings)
        current.color = fallback.color
        return current == fallback
    }

    /// Makes the clock on screen the starting point for wallpapers that have no profile yet.
    func useClockLayoutForNewWallpapers() {
        settings.clockDefaultProfile = GSWallpaperClockPreset(from: settings)
    }

    /// Runs on every `settings` change, with no delay, so no edit can be lost to a quick
    /// wallpaper switch or quit. The disk write itself is still debounced.
    private func saveActiveClockProfile() {
        guard let id = activeClockWallpaperId else { return }
        let profile = GSWallpaperClockPreset(from: settings)
        guard settings.clockWallpaperPresets?[id] != profile else { return }
        var presets = settings.clockWallpaperPresets ?? [:]
        presets[id] = profile
        settings.clockWallpaperPresets = presets
    }

    func didCurrentWallpaperChange(_ newValue: WEWallpaper) {
        guard newValue.project != .invalid else { return }
        activateClockProfile(for: newValue)
        PaletteExporter.export(for: newValue)

        if newValue.project.type == "video" {
            // `AerialsInjector.inject()` governs the desktop picture (and lock/idle screen) for a
            // video wallpaper via its own "aerials" choice in WallpaperAgent's Store plist, always
            // followed by a `killall WallpaperAgent` restart. `NSWorkspace`'s own separate
            // `desktopImageURL` registration — what actually drives the menu bar's translucent tint
            // — is a different channel entirely, but that restart unconditionally clears whatever
            // it was pointing at, REGARDLESS of whether `setDesktopImageURL` was called before or
            // after `inject()` started (confirmed live 2026-10-06 by testing both orders directly:
            // calling it first, the tint still reverted to macOS's own default after the restart;
            // calling it manually well after the restart had already settled, it stuck and the menu
            // bar correctly reflected the video's own colors). So this has to run strictly AFTER
            // `inject()` returns, not before — the exact reverse of this method's own non-video
            // branch below, where the ordering requirement runs the other way (there,
            // `AerialsInjector.remove()`'s restart has to settle before the desktop image write, so
            // that write isn't the thing getting reverted).
            //
            // Before this, nothing ever called `setPlacehoderWallpaper` for a video wallpaper at
            // all, so the tint was left pointing at whatever the last *non-video* wallpaper set (or
            // macOS's own default if none ever has this session) for as long as the video wallpaper
            // stayed active — confirmed live as a soft gradient from Apple's own default aerial
            // bleeding through the menu bar while a completely unrelated video played.
            DesktopUpdates.applySwitch {
                let videoURL = newValue.wallpaperDirectory.appending(path: newValue.project.file)
                AerialsInjector.shared.inject(videoURL: videoURL, name: newValue.project.title)
                LockScreenExtensionBridge.shared.publish(wallpaper: newValue)
                AppDelegate.shared.setPlacehoderWallpaper(with: newValue)
                WallpaperChangeHook.run(for: newValue)
            }
        } else {
            // Reverted: registering a synthetic looping video (built from the wallpaper's own
            // preview image) as the aerial for non-video wallpapers, so lock/idle would show
            // *something* of the current wallpaper instead of Apple's default. Verified correct
            // at every level this app can inspect — real screen resolution, proper aspect-fill
            // crop, honest frame rate matching the manifest's declared format — but still looked
            // wrong on the actual lock screen, which means the discrepancy is inside macOS's own
            // undocumented aerial rendering pipeline, with no further visibility available from
            // here. Not worth continued guessing at that; back to the simple, known-correct
            // behavior of just not claiming a lock/idle representation for these wallpapers.
            // Both dispatched together, in this exact order, on one background queue — not as two
            // independent `.async` calls. `AerialsInjector.remove()` restarts WallpaperAgent
            // (`killall WallpaperAgent`) whenever an aerial was actually registered (e.g. from a
            // video wallpaper earlier in the session — the registration persists across switches
            // until explicitly removed), and that restart resets the visible desktop picture to
            // whatever WallpaperAgent's own state is on respawn. Two independent `.async` calls to
            // `DispatchQueue.global` (a *concurrent* queue) raced against each other — confirmed
            // live: the restart could land after `setPlacehoderWallpaper`'s `setDesktopImageURL`
            // call, silently reverting the desktop to macOS's default. Running both inside one
            // closure guarantees the aerial cleanup (and its restart, if any) fully settles before
            // we write the desktop image, so that write is always the last thing that happens.
            DesktopUpdates.applySwitch {
                AerialsInjector.shared.remove()
                LockScreenExtensionBridge.shared.remove()
                AppDelegate.shared.setPlacehoderWallpaper(with: newValue)
                WallpaperChangeHook.run(for: newValue)
            }
        }
    }
    
    func reset() {
        settings = Self.loadPersisted() ?? GlobalSettings()
    }

    func save() {
        guard let data = try? JSONEncoder().encode(settings) else {
            WWLog.settings.error("Failed to encode settings — not writing to disk or UserDefaults")
            return
        }
        try? data.write(to: Self.settingsFileURL, options: .atomic)
        // Also mirrored to UserDefaults for anything else that might still read the old key —
        // the file above is the actual durable source of truth now.
        UserDefaults.standard.set(data, forKey: "GlobalSettings")
    }
    
    private func validate() {
        switch settings.appearance {
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        case .followSystem:
            NSApp.appearance = nil
        }
    }
    
    func activateApplicationDidChange() {
        guard let frontmostApplication = NSWorkspace.shared.frontmostApplication else { return }

        switch frontmostApplication.bundleIdentifier {
        case "com.apple.finder", Bundle.main.bundleIdentifier:
            globalSettingsWhenApplicationDidBecomeActive()
        default:
            switch self.settings.otherApplicationFocused {
            case .mute:
                AppDelegate.shared.mute()
            case .pause:
                AppDelegate.shared.pause()
            case .stop:
                AppDelegate.shared.wallpaperViewModel.isStopped = true
                AppDelegate.shared.pause()
                for window in AppDelegate.shared.wallpaperWindows.values { window.orderOut(nil) }
            case .keepRunning:
                break
            }
        }
    }

    func globalSettingsWhenApplicationDidBecomeActive() {
        switch self.settings.otherApplicationFocused {
        case .mute:
            guard !AppDelegate.shared.wallpaperViewModel.isMutedByUser else { break }
            AppDelegate.shared.unmute()
        case .pause:
            guard !shouldWallpaperStayPaused else { break }
            AppDelegate.shared.resume()
        case .stop:
            guard !shouldWallpaperStayStopped else { break }
            AppDelegate.shared.wallpaperViewModel.isStopped = false
            for window in AppDelegate.shared.wallpaperWindows.values { window.orderFront(nil) }
            guard !shouldWallpaperStayPaused else { break }
            AppDelegate.shared.resume()
        case .keepRunning:
            break
        }
    }
    
}
