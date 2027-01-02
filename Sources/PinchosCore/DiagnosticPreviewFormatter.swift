import Foundation

/// A bounded, sanitized projection of retained command output (or any other
/// untrusted diagnostic text) suitable for a native `NSMenuItem.title`.
/// `text` is safe to lay out directly; `isTruncated` tells a caller
/// whether the source was larger than what is shown, so it can decide
/// whether a copy-full-output action is worth offering or whether
/// accessibility text should mention truncation.
public struct DiagnosticPreview: Equatable, Sendable {
    public let text: String
    public let isTruncated: Bool

    public init(text: String, isTruncated: Bool) {
        self.text = text
        self.isTruncated = isTruncated
    }
}

/// Bounds and sanitizes retained command output before it is projected into
/// an AppKit menu title. Pinchos retains bounded stdout/stderr output per
/// stream (independently of this formatter -- see `OutputMemoryBudget`), but
/// "available to diagnostics" must not mean
/// "laid out as one `NSMenuItem` title": opening the lifecycle menu has to
/// cost a bounded amount of formatting/layout work regardless of how large a
/// command's retained output is. The complete retained text is always still
/// reachable through a **Copy Full Output**/**Copy Full Error** action that
/// reads the exact retained string, never this preview. See issue #53 and
/// docs/pinchos/runtime.md for the preview-vs-retained-output
/// contract this formatter implements.
public enum DiagnosticPreviewFormatter {
    /// The pixel-free layout budget for one preview: caps are expressed in
    /// grapheme clusters (what a human perceives as "one character", so
    /// multi-scalar emoji/combining marks are never split), UTF-8 bytes (a
    /// backstop against cluster-dense but byte-heavy text, e.g. long runs of
    /// combining marks or 4-byte scalars), and lines. `collapsesNewlines`
    /// distinguishes a single-line `NSMenuItem.title` context (newlines are
    /// visibly escaped so they can't fake multiple menu rows or hide the
    /// global action section beneath them).
    public struct Limits: Equatable, Sendable {
        public let maxGraphemeClusters: Int
        public let maxUTF8Bytes: Int
        public let maxLines: Int
        public let collapsesNewlines: Bool

        public init(maxGraphemeClusters: Int, maxUTF8Bytes: Int, maxLines: Int, collapsesNewlines: Bool) {
            precondition(maxGraphemeClusters > 0, "maxGraphemeClusters must be positive")
            precondition(maxUTF8Bytes > 0, "maxUTF8Bytes must be positive")
            precondition(maxLines > 0, "maxLines must be positive")
            self.maxGraphemeClusters = maxGraphemeClusters
            self.maxUTF8Bytes = maxUTF8Bytes
            self.maxLines = maxLines
            self.collapsesNewlines = collapsesNewlines
        }

        /// The primary "Value: {output}" menu line. Renders as one visual
        /// row (embedded line breaks are visibly escaped, never real
        /// newlines), short enough that opening the menu never measures/
        /// lays out more than a small, fixed amount of text no matter how
        /// large command output is retained. A handful of source lines are
        /// still allowed through before the line cap itself contributes to
        /// truncation, so short multi-line output (e.g. three lines of
        /// pretty-printed status) is not needlessly reduced to one line;
        /// pathological line counts are still bounded because a value that
        /// exceeds this line cap is marked truncated even though it would
        /// otherwise fit under the byte/cluster caps.
        public static let menuValue = Limits(maxGraphemeClusters: 240, maxUTF8Bytes: 4096, maxLines: 3, collapsesNewlines: true)

        /// The bounded stderr/error line already used across the primary
        /// and action diagnostics sections (previously an ad hoc
        /// `.prefix(200)` at each call site). Callers pass a single
        /// already-selected line (see `lastTrimmedLine`); the one-line cap
        /// here is a defensive backstop, not the primary line-selection
        /// mechanism.
        public static let menuStderr = Limits(maxGraphemeClusters: 200, maxUTF8Bytes: 2048, maxLines: 1, collapsesNewlines: true)

        /// Declarative-action diagnostics (stderr previews, launch-failure
        /// messages) share the stderr budget; they are the same kind of
        /// single bounded diagnostic line.
        public static let actionDiagnostics = menuStderr
    }

    public static let menuValue = Limits.menuValue
    public static let menuStderr = Limits.menuStderr
    public static let actionDiagnostics = Limits.actionDiagnostics

    /// Makes untrusted text safe for a single-line status-item or submenu
    /// title. C0/C1/bidi controls become Control Pictures, including
    /// newlines so they cannot split a native menu. Does not truncate;
    /// callers that need a length cap use `boundedVisibleText`.
    public static func sanitizeVisibleText(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        return sanitizeLine(text[text.startIndex...])
    }

    /// Sanitizes then caps to `maxLength` graphemes. A cheap `prefix`
    /// clip happens first so a 64 KiB retained line is not fully sanitized.
    /// If that clip dropped tail text, the result always ends in `…` even
    /// when sanitize later collapses graphemes (a Control scalar plus a
    /// combining mark becomes one cluster after the control becomes a
    /// Control Picture). If sanitize expands instead (CRLF becoming two
    /// pictures), `truncateTitle` restores the bound.
    public static func boundedVisibleText(_ text: String, maxLength: Int = 60) -> String {
        let clipped = String(text.prefix(maxLength + 1))
        let wasClipped = clipped.count > maxLength
        let sanitized = sanitizeVisibleText(clipped)
        if wasClipped {
            guard maxLength > 1 else { return "\u{2026}" }
            return String(sanitized.prefix(maxLength - 1)) + "\u{2026}"
        }
        return truncateTitle(sanitized, maxLength: maxLength)
    }

    /// Produces a bounded, sanitized preview of `text` under `limits`.
    ///
    /// Pipeline: normalize line endings, cap line count, sanitize each
    /// remaining line's unsafe scalars (NUL, other C0/C1 controls, bidi
    /// format controls) to visible placeholders, join lines (collapsing them onto
    /// one visible line when `limits.collapsesNewlines`), then cap grapheme
    /// clusters and finally UTF-8 bytes -- both cuts happen at grapheme
    /// cluster boundaries so an extended grapheme cluster (flag emoji,
    /// ZWJ sequence, base character plus combining marks) is never split.
    /// A truncation marker carrying the original byte/line counts is
    /// appended whenever any cap was hit.
    public static func preview(_ text: String, limits: Limits) -> DiagnosticPreview {
        guard !text.isEmpty else { return DiagnosticPreview(text: text, isTruncated: false) }

        let totalByteCount = text.utf8.count
        // Only the single-visual-line (menu) contexts collapse a trailing
        // line terminator's otherwise-empty final segment: that mode is
        // already reformatting every line break into a visible separator,
        // so charging one of its (small) line budget/appending a trailing
        // separator for the near-universal "stdout ends in one newline"
        // case would be pure noise.
        let scanned = scanPrefixLines(
            of: text,
            maxLines: limits.maxLines,
            collapsesNewlines: limits.collapsesNewlines
        )
        let totalLineCount = scanned.totalLines

        let lineTruncated = totalLineCount > limits.maxLines
        let joined = sanitizeAndJoin(
            scanned.lines,
            separator: limits.collapsesNewlines ? " \u{240A} " : "\n",
            maxUTF8Bytes: limits.maxUTF8Bytes
        )

        let clusterCapped = capGraphemeClusters(joined, limit: limits.maxGraphemeClusters)
        let byteCapped = capUTF8Bytes(clusterCapped.text, limit: limits.maxUTF8Bytes)

        let isTruncated = lineTruncated || clusterCapped.isTruncated || byteCapped.isTruncated
        guard isTruncated else {
            return DiagnosticPreview(text: byteCapped.text, isTruncated: false)
        }
        return DiagnosticPreview(
            text: byteCapped.text + truncationMarker(totalBytes: totalByteCount, totalLines: totalLineCount),
            isTruncated: true
        )
    }

    /// Splits `text` into lines on `\n`, `\r\n`, and lone `\r` (all three are
    /// legitimate line-ending conventions in untrusted command output).
    /// Walks `unicodeScalars` rather than `Character`s: Swift's grapheme
    /// clustering treats `\r\n` as a single `Character`, which would make a
    /// plain `Character`-level comparison against `"\r"`/`"\n"` miss it
    /// entirely (`String.Index` is shared across both views, so slicing
    /// `text` with scalar-view indices is safe). Shared with `lastTrimmedLine`.
    static func normalizedLines(of text: String) -> [Substring] {
        var lines: [Substring] = []
        var lineStart = text.startIndex
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar == "\n" {
                lines.append(text[lineStart..<index])
                index = scalars.index(after: index)
                lineStart = index
            } else if scalar == "\r" {
                lines.append(text[lineStart..<index])
                index = scalars.index(after: index)
                if index < scalars.endIndex, scalars[index] == "\n" {
                    index = scalars.index(after: index)
                }
                lineStart = index
            } else {
                index = scalars.index(after: index)
            }
        }
        lines.append(text[lineStart..<text.endIndex])
        return lines
    }

    private static func scanPrefixLines(
        of text: String,
        maxLines: Int,
        collapsesNewlines: Bool
    ) -> (lines: [Substring], totalLines: Int) {
        let utf8 = text.utf8
        if let result = utf8.withContiguousStorageIfAvailable({ buffer -> ([Range<Int>], Int, Bool) in
            var ranges: [Range<Int>] = []
            ranges.reserveCapacity(maxLines)
            let count = buffer.count
            var i = 0
            var lineStart = 0
            var lineCount = 1
            while i < count {
                let byte = buffer[i]
                if byte == 0x0A || byte == 0x0D {
                    if ranges.count < maxLines {
                        ranges.append(lineStart..<i)
                    }
                    i += 1
                    if byte == 0x0D, i < count, buffer[i] == 0x0A {
                        i += 1
                    }
                    lineStart = i
                    lineCount += 1
                } else {
                    i += 1
                }
            }
            if ranges.count < maxLines {
                ranges.append(lineStart..<count)
            }
            return (ranges, lineCount, lineStart == count)
        }) {
            var (ranges, lineCount, trailingEmpty) = result
            if collapsesNewlines, lineCount > 1, trailingEmpty {
                lineCount -= 1
                if ranges.count > lineCount {
                    ranges.removeLast()
                }
            }
            var lines: [Substring] = []
            lines.reserveCapacity(ranges.count)
            var cursor = utf8.startIndex
            var cursorOffset = 0
            for range in ranges {
                let start = utf8.index(cursor, offsetBy: range.lowerBound - cursorOffset)
                let end = utf8.index(start, offsetBy: range.upperBound - range.lowerBound)
                lines.append(text[start..<end])
                cursor = end
                cursorOffset = range.upperBound
            }
            return (lines, lineCount)
        }
        var lines = normalizedLines(of: text)
        if collapsesNewlines, lines.count > 1, let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        return (Array(lines.prefix(maxLines)), lines.count)
    }

    private static func sanitizeAndJoin(
        _ lines: [Substring],
        separator: String,
        maxUTF8Bytes: Int
    ) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(min(maxUTF8Bytes + 4, 256))
        var byteCount = 0
        for (index, line) in lines.enumerated() {
            if index > 0 {
                for scalar in separator.unicodeScalars {
                    result.append(scalar)
                    byteCount += scalar.utf8.count
                }
                if byteCount > maxUTF8Bytes {
                    break
                }
            }
            for scalar in line.unicodeScalars {
                let sanitized = sanitizedScalar(scalar)
                result.append(sanitized)
                byteCount += sanitized.utf8.count
                if byteCount > maxUTF8Bytes {
                    return String(result)
                }
            }
        }
        return String(result)
    }

    /// Replaces NUL, other C0/C1 controls, and bidi format controls with a
    /// visible placeholder so they cannot be invisible, misleadingly reorder
    /// surrounding text, or otherwise distort the menu. Tab is included
    /// because an unescaped tab can misalign a single-line menu title just
    /// as effectively as a stray newline. Ordinary printable Unicode
    /// (including combining marks and multi-scalar emoji) passes through
    /// unchanged. Every substitution below is exactly one scalar, so this
    /// appends one scalar per input scalar directly into a shared buffer --
    /// no per-character `String` allocation -- keeping one sanitize pass over
    /// a multi-megabyte retained-output line fast.
    private static func sanitizeLine(_ line: Substring) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(line.unicodeScalars.count)
        for scalar in line.unicodeScalars {
            result.append(sanitizedScalar(scalar))
        }
        return String(result)
    }

    private static func sanitizedScalar(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let value = scalar.value
        switch value {
        case 0x00...0x1F:
            // Control Pictures block (U+2400...U+241F) mirrors the C0 range
            // one-to-one, giving every C0 control (including tab) a
            // distinct, visible glyph instead of a lossy generic
            // placeholder.
            return Unicode.Scalar(0x2400 + value)!
        case 0x7F:
            return "\u{2421}" // SYMBOL FOR DELETE
        case 0x80...0x9F: // C1 controls
            return "\u{FFFD}"
        case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: // bidi format controls
            return "\u{FFFD}"
        default:
            return scalar
        }
    }

    private static func capGraphemeClusters(_ text: String, limit: Int) -> (text: String, isTruncated: Bool) {
        guard text.count > limit else { return (text, false) }
        return (String(text.prefix(limit)), true)
    }

    /// Drops whole grapheme clusters from the end until the remainder fits
    /// within `limit` UTF-8 bytes, so the byte cap can never split a
    /// cluster even when individual clusters are multiple bytes wide.
    private static func capUTF8Bytes(_ text: String, limit: Int) -> (text: String, isTruncated: Bool) {
        guard text.utf8.count > limit else { return (text, false) }
        var byteCount = 0
        var endIndex = text.startIndex
        for character in text {
            let characterByteCount = character.utf8.count
            guard byteCount + characterByteCount <= limit else { break }
            byteCount += characterByteCount
            endIndex = text.index(after: endIndex)
        }
        return (String(text[..<endIndex]), true)
    }

    private static func truncationMarker(totalBytes: Int, totalLines: Int) -> String {
        " \u{2026} (truncated, \(totalBytes) bytes / \(totalLines) line\(totalLines == 1 ? "" : "s") total)"
    }
}
