import SwiftUI

/// How a chat's replies are set, after the app the chat belongs to, so each reads the way it does in its own app.
/// Only Apple's own fonts (nothing licensed is bundled), and text styles throughout, so Dynamic Type keeps working.
/// - Claude (every account): the system serif (New York) with roomier lines, as the Claude app sets Claude's replies.
/// - Codex: the plain system sans with open lines, as in the ChatGPT and Codex apps.
/// - Every assistant but Aster: as Claude.
/// - Forge, and Aster in Assistants: as ForgeUI's MarkdownText sets them: the system sans at 16 pt on iPhone with a
///   quarter of its size between lines, semibold headings, code three points smaller.
/// It covers the reply's paragraphs, headings, lists and quotes; code stays monospaced. Your own messages, tool rows,
/// the composer and the rest of the screen stay in the system font.
enum ChatTypography {
    case claude, codex, forge

    init(app: String) {
        self = isClaudeApp(app) ? .claude : app == "forge" ? .forge : .codex
    }

    var design: Font.Design { self == .claude ? .serif : .default }

    private var bodyStyle: Font.TextStyle {
        guard self == .forge else { return .body }
        // Forge sets replies at 16 pt on iPhone (callout); on the Mac at 13.8 pt, which is Catalyst's scaled body.
        #if targetEnvironment(macCatalyst)
        return .body
        #else
        return .callout
        #endif
    }

    var body: Font { .system(bodyStyle, design: design) }

    /// Inline code and code blocks: monospaced in every app.
    var code: Font {
        guard self == .forge else { return .system(.callout, design: .monospaced) }
        #if targetEnvironment(macCatalyst)
        return .system(.subheadline, design: .monospaced)
        #else
        return .system(.footnote, design: .monospaced)
        #endif
    }

    func heading(_ level: Int) -> Font {
        if self == .forge {
            // Forge: the first level three points up, the rest one point up, all semibold.
            return .system(level <= 1 ? .title3 : .headline, design: design, weight: .semibold)
        }
        switch level {
        case ...1: return .system(.title3, design: design, weight: .bold)
        case 2: return .system(.headline, design: design)
        default: return .system(.subheadline, design: design, weight: .bold)
        }
    }

    /// Extra space between a paragraph's lines at the default text size (MarkdownView grows it with Dynamic Type).
    var leading: CGFloat {
        switch self {
        case .claude: 6
        case .codex: 5
        case .forge: 4      // 16 × 0.25
        }
    }

    /// The same for list items (Forge sets its lists a touch tighter: 16 × 0.2).
    var listLeading: CGFloat { self == .forge ? 3 : leading }

    /// Space between a reply's paragraphs, list items and code blocks at the default text size. It grows with
    /// Dynamic Type as the line spacing does, so paragraphs stay apart at the largest sizes.
    var blockSpacing: CGFloat { self == .forge ? 10 : 12 }
}

extension EnvironmentValues {
    /// The chat's typeface, set by the chat screen from its app; MarkdownView reads it.
    @Entry var chatTypography: ChatTypography = .codex
}
