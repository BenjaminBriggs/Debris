import Foundation

/// Server-rendered inline SVG charts — the dashboard's zero-JS graphical
/// display. Colors are CSS custom properties defined in styles.css so light
/// and dark mode swap in one place; hover detail rides on native <title>.
enum SVGChart {
    struct Bar {
        let label: String
        let count: Int
    }

    /// Vertical bar chart (e.g. crashes per day). Labels are drawn sparsely;
    /// every bar gets a native tooltip. Bars use a 2px gap and rounded data
    /// ends anchored to the baseline.
    static func columns(_ bars: [Bar], width: Double = 720, height: Double = 180) -> String {
        guard bars.isEmpty == false else {
            return #"<p class="empty">No data yet</p>"#
        }
        let maxCount = max(bars.map(\.count).max() ?? 1, 1)
        let plotTop = 18.0
        let plotBottom = height - 22
        let plotHeight = plotBottom - plotTop
        let slot = width / Double(bars.count)
        let barWidth = max(slot - 2, 1)

        var marks = ""
        let labelStride = max(bars.count / 8, 1)
        for (index, bar) in bars.enumerated() {
            let x = Double(index) * slot + 1
            let barHeight = max(plotHeight * Double(bar.count) / Double(maxCount), bar.count > 0 ? 2 : 0)
            let y = plotBottom - barHeight
            let radius = min(4, barWidth / 2, barHeight)
            if bar.count > 0 {
                marks += """
                <path class="mark" d="M\(f(x)),\(f(plotBottom)) V\(f(y + radius)) \
                Q\(f(x)),\(f(y)) \(f(x + radius)),\(f(y)) H\(f(x + barWidth - radius)) \
                Q\(f(x + barWidth)),\(f(y)) \(f(x + barWidth)),\(f(y + radius)) V\(f(plotBottom)) Z">\
                <title>\(escape(bar.label)): \(bar.count)</title></path>
                """
            } else {
                marks += """
                <rect class="mark-zero" x="\(f(x))" y="\(f(plotBottom - 1))" \
                width="\(f(barWidth))" height="1"><title>\(escape(bar.label)): 0</title></rect>
                """
            }
            if index % labelStride == 0 {
                // Edge labels anchor inward so they don't clip the viewBox.
                let anchor = index == 0 ? "start" : (index > bars.count - labelStride ? "end" : "middle")
                let labelX = index == 0 ? x : x + barWidth / 2
                marks += """
                <text class="axis" x="\(f(labelX))" y="\(f(height - 6))" \
                text-anchor="\(anchor)">\(escape(bar.label))</text>
                """
            }
        }

        return """
        <svg viewBox="0 0 \(f(width)) \(f(height))" role="img" \
        aria-label="Bar chart, peak \(maxCount)" preserveAspectRatio="none" class="chart">
        <line class="grid" x1="0" y1="\(f(plotTop))" x2="\(f(width))" y2="\(f(plotTop))"/>
        <line class="grid" x1="0" y1="\(f(plotBottom))" x2="\(f(width))" y2="\(f(plotBottom))"/>
        <text class="axis" x="0" y="\(f(plotTop - 6))">\(maxCount)</text>
        \(marks)
        </svg>
        """
    }

    /// Horizontal bars with direct labels and counts, for categorical
    /// breakdowns (kind, app version, OS version).
    static func rows(_ bars: [Bar], width: Double = 720) -> String {
        guard bars.isEmpty == false else {
            return #"<p class="empty">No data yet</p>"#
        }
        let maxCount = max(bars.map(\.count).max() ?? 1, 1)
        let rowHeight = 26.0
        let labelWidth = 220.0
        let countWidth = 60.0
        let barArea = width - labelWidth - countWidth
        let height = rowHeight * Double(bars.count)

        var marks = ""
        for (index, bar) in bars.enumerated() {
            let y = Double(index) * rowHeight
            let barLength = max(barArea * Double(bar.count) / Double(maxCount), 2)
            let radius = min(4.0, barLength / 2)
            marks += """
            <text class="label" x="\(f(labelWidth - 8))" y="\(f(y + 17))" \
            text-anchor="end">\(escape(truncate(bar.label)))</text>
            <path class="mark" d="M\(f(labelWidth)),\(f(y + 4)) H\(f(labelWidth + barLength - radius)) \
            Q\(f(labelWidth + barLength)),\(f(y + 4)) \(f(labelWidth + barLength)),\(f(y + 4 + radius)) \
            V\(f(y + 22 - radius)) Q\(f(labelWidth + barLength)),\(f(y + 22)) \
            \(f(labelWidth + barLength - radius)),\(f(y + 22)) H\(f(labelWidth)) Z">\
            <title>\(escape(bar.label)): \(bar.count)</title></path>
            <text class="value" x="\(f(labelWidth + barLength + 8))" y="\(f(y + 17))">\(bar.count)</text>
            """
        }

        return """
        <svg viewBox="0 0 \(f(width)) \(f(height))" role="img" \
        aria-label="Breakdown chart" class="chart" style="height: \(f(height))px">
        \(marks)
        </svg>
        """
    }

    private static func f(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    private static func truncate(_ string: String, max: Int = 34) -> String {
        string.count <= max ? string : String(string.prefix(max - 1)) + "…"
    }

    static func escape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
