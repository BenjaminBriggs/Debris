import Foundation

/// Server-rendered inline SVG charts — the dashboard's zero-JS graphical
/// display. Colors are CSS custom properties defined in styles.css so the
/// palette lives in one place; hover detail rides on native <title>. No inline
/// `style` attributes are emitted (CSP is `style-src 'self'`).
enum SVGChart {
    struct Bar {
        let label: String
        let count: Int
    }

    /// Vertical bar chart (metrics histograms, reports-by-version). Labels are
    /// drawn sparsely; every bar gets a native tooltip. `markClass` tints the
    /// bars ("", "good", "danger") via the CSS `.mark` variants.
    static func columns(
        _ bars: [Bar], width: Double = 720, height: Double = 180, markClass: String = ""
    ) -> String {
        guard bars.isEmpty == false else {
            return #"<p class="empty">No data yet</p>"#
        }
        let maxCount = max(bars.map(\.count).max() ?? 1, 1)
        let plotTop = 18.0
        let plotBottom = height - 22
        let plotHeight = plotBottom - plotTop
        let slot = width / Double(bars.count)
        let barWidth = max(slot - 4, 1)
        let mark = markClass.isEmpty ? "mark" : "mark \(markClass)"

        var marks = ""
        let labelStride = max(bars.count / 8, 1)
        for (index, bar) in bars.enumerated() {
            let x = Double(index) * slot + 2
            let barHeight = max(plotHeight * Double(bar.count) / Double(maxCount), bar.count > 0 ? 2 : 0)
            let y = plotBottom - barHeight
            let radius = min(4, barWidth / 2, barHeight)
            if bar.count > 0 {
                marks += """
                <path class="\(mark)" d="M\(f(x)),\(f(plotBottom)) V\(f(y + radius)) \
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
    /// breakdowns (kind, app version, OS version). Height is carried on the
    /// `height` viewBox dimension, not an inline style.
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

        // A fixed intrinsic height keeps the aspect ratio right without an
        // inline style; the CSS caps the width.
        return """
        <svg viewBox="0 0 \(f(width)) \(f(height))" width="\(f(width))" height="\(f(height))" \
        role="img" aria-label="Breakdown chart" class="chart">
        \(marks)
        </svg>
        """
    }

    /// Smoothed area + trend line for a daily series (reports/diagnostics per
    /// day). `id` disambiguates the arrow marker when several areas share a
    /// page. Values that matter are captioned as text next to the chart in the
    /// template, per the "never encode only in geometry" rule.
    static func area(
        _ series: [Int], id: String, width: Double = 1140, height: Double = 150
    ) -> String {
        guard series.isEmpty == false, series.contains(where: { $0 > 0 }) else {
            return #"<p class="empty">No data yet</p>"#
        }
        let maxValue = max(series.max() ?? 1, 1)
        let padX = 16.0
        let top = 12.0
        let baseline = height - 18
        let plotW = width - padX * 2
        let plotH = baseline - top
        let stepX = series.count > 1 ? plotW / Double(series.count - 1) : 0

        func point(_ index: Int) -> (Double, Double) {
            let x = padX + Double(index) * stepX
            let y = baseline - plotH * Double(series[index]) / Double(maxValue)
            return (x, y)
        }

        var line = ""
        for index in series.indices {
            let (x, y) = point(index)
            line += index == 0 ? "M\(f(x)),\(f(y)) " : "L\(f(x)),\(f(y)) "
        }
        let (lastX, _) = point(series.count - 1)
        let (firstX, _) = point(0)
        let areaPath = line + "L\(f(lastX)),\(f(baseline)) L\(f(firstX)),\(f(baseline)) Z"
        let markerID = "arw-\(escapeAttr(id))"

        return """
        <svg viewBox="0 0 \(f(width)) \(f(height))" role="img" \
        aria-label="Daily trend, peak \(maxValue)" class="chart">
        <defs><marker id="\(markerID)" viewBox="0 0 12 12" markerWidth="24" markerHeight="24" \
        refX="8.5" refY="6" orient="auto" markerUnits="userSpaceOnUse">\
        <path d="M1,1 L11,6 L1,11 L4,6 Z" class="mark danger"/></marker></defs>
        <line class="grid" x1="\(f(padX))" y1="\(f(baseline))" x2="\(f(width - padX))" y2="\(f(baseline))"/>
        <path class="area" d="\(areaPath)"/>
        <path class="trend" d="\(line)" marker-end="url(#\(markerID))"/>
        </svg>
        """
    }

    /// Tiny inline trend line for table rows and cards — no axes, grid, or
    /// labels; the adjacent text label (climbing/steady/falling) carries the
    /// meaning, per the "never encode only in geometry" rule. Empty when the
    /// series has no signal (the template shows an em dash instead).
    static func sparkline(_ series: [Int], width: Double = 96, height: Double = 24) -> String {
        guard series.count > 1, series.contains(where: { $0 > 0 }) else { return "" }
        let maxValue = max(series.max() ?? 1, 1)
        let pad = 2.0
        let plotW = width - pad * 2
        let plotH = height - pad * 2
        let stepX = plotW / Double(series.count - 1)

        var line = ""
        for index in series.indices {
            let x = pad + Double(index) * stepX
            let y = pad + plotH * (1 - Double(series[index]) / Double(maxValue))
            line += index == 0 ? "M\(f(x)),\(f(y)) " : "L\(f(x)),\(f(y)) "
        }
        return """
        <svg viewBox="0 0 \(f(width)) \(f(height))" width="\(f(width))" height="\(f(height))" \
        role="img" aria-label="Daily trend, peak \(maxValue)" class="chart sparkline">\
        <path class="spark" d="\(line)"/></svg>
        """
    }

    /// Donut of categorical shares (OS version, app version) with an inline
    /// legend. Slices beyond the fifth fold into a neutral "rest" wedge. Emits
    /// the whole `.donut-wrap` (svg + legend) so the template needs one
    /// `#unsafeHTML`; every share is printed as text in the legend.
    static func donut(_ bars: [Bar], centerLabel: String = "") -> String {
        let total = bars.reduce(0) { $0 + $1.count }
        guard total > 0 else { return #"<p class="empty">No data yet</p>"# }

        // Keep the top four, fold the remainder into "Other".
        var slices = Array(bars.prefix(4))
        let rest = bars.dropFirst(4).reduce(0) { $0 + $1.count }
        if rest > 0 { slices.append(Bar(label: "Other", count: rest)) }

        let size = 108.0
        let cx = size / 2, cy = size / 2
        let radius = size / 2 - 2
        let hole = radius * 0.52
        var arcs = ""
        var legend = ""
        var angle = -90.0  // 12 o'clock
        for (index, slice) in slices.enumerated() {
            let fraction = Double(slice.count) / Double(total)
            let sweep = fraction * 360
            let end = angle + sweep
            let cls = index < 4 ? "s\(index + 1)" : "s-rest"
            // A single full-circle slice can't be drawn as an arc; use a circle.
            if slices.count == 1 {
                arcs += #"<circle cx="\#(f(cx))" cy="\#(f(cy))" r="\#(f(radius))" class="\#(cls)"/>"#
            } else {
                let (x0, y0) = polar(cx, cy, radius, angle)
                let (x1, y1) = polar(cx, cy, radius, end)
                let large = sweep > 180 ? 1 : 0
                arcs += """
                <path class="\(cls)" d="M\(f(cx)),\(f(cy)) L\(f(x0)),\(f(y0)) \
                A\(f(radius)),\(f(radius)) 0 \(large) 1 \(f(x1)),\(f(y1)) Z">\
                <title>\(escape(slice.label)): \(pct(fraction))</title></path>
                """
            }
            let dotName = index < 4 ? cls : "s-rest"
            legend += """
            <div class="row"><span class="dot \(dotName)"></span>\
            <span class="name">\(escape(slice.label))</span>\
            <span class="pct">\(pct(fraction))</span></div>
            """
            angle = end
        }
        let center = centerLabel.isEmpty ? "" :
            #"<text x="\#(f(cx))" y="\#(f(cy + 4))" text-anchor="middle" class="value">\#(escape(centerLabel))</text>"#

        return """
        <div class="donut-wrap">
        <svg viewBox="0 0 \(f(size)) \(f(size))" width="\(f(size))" height="\(f(size))" \
        role="img" aria-label="Share breakdown" class="chart">
        \(arcs)<circle cx="\(f(cx))" cy="\(f(cy))" r="\(f(hole))" class="hole"/>\(center)
        </svg>
        <div class="donut-legend">\(legend)</div>
        </div>
        """
    }

    // MARK: - Helpers

    private static func polar(_ cx: Double, _ cy: Double, _ r: Double, _ degrees: Double) -> (Double, Double) {
        let radians = degrees * .pi / 180
        return (cx + r * cos(radians), cy + r * sin(radians))
    }

    private static func pct(_ fraction: Double) -> String {
        String(format: "%.0f%%", fraction * 100)
    }

    private static func f(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    private static func truncate(_ string: String, max: Int = 34) -> String {
        string.count <= max ? string : String(string.prefix(max - 1)) + "…"
    }

    /// Restrict a caller-supplied id to characters safe in an SVG id/attribute.
    private static func escapeAttr(_ string: String) -> String {
        String(string.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        })
    }

    static func escape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
