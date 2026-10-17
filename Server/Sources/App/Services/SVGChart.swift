import Foundation

/// Server-rendered inline SVG charts — the dashboard's zero-JS graphical
/// display. Colors are CSS custom properties defined in styles.css so the
/// palette lives in one place; hover detail rides on native <title>. No inline
/// `style` attributes are emitted (CSP is `style-src 'self'`).
enum SVGChart {
    struct Bar {
        let label: String
        let count: Int
        /// Overrides the rendered count text (e.g. a k-suppression floor's
        /// "<5") while `count` still drives the geometry.
        var displayCount: String? = nil
        /// Per-bar tint class ("kind-crash", "s5", …) — the design colors
        /// categorical bars by what they are, not uniformly.
        var barClass: String? = nil
    }

    /// Vertical bar chart (metrics histograms). The SVG holds only the bars and
    /// stretches to the card; the peak and the sparse axis labels are HTML
    /// around it, so text stays one size at any card width (inside a stretched
    /// viewBox it scaled with the card — 7px in a half-width card, 16px in a
    /// full-width one). Every bar gets a native tooltip. `markClass` tints the
    /// bars ("", "good", "danger") via the CSS `.mark` variants.
    static func columns(
        _ bars: [Bar], width: Double = 720, height: Double = 180, markClass: String = ""
    ) -> String {
        guard bars.isEmpty == false else {
            return #"<p class="empty">No data yet</p>"#
        }
        let maxCount = max(bars.map(\.count).max() ?? 1, 1)
        let plotTop = 1.0
        let plotBottom = height - 1
        let plotHeight = plotBottom - plotTop
        let slot = width / Double(bars.count)
        let barWidth = max(slot * 0.86, 1)
        let mark = markClass.isEmpty ? "mark" : "mark \(markClass)"

        var marks = ""
        var labels = ""
        let labelStride = max(bars.count / 8, 1)
        for (index, bar) in bars.enumerated() {
            let x = Double(index) * slot + (slot - barWidth) / 2
            let barHeight = max(plotHeight * Double(bar.count) / Double(maxCount), bar.count > 0 ? 2 : 0)
            let y = plotBottom - barHeight
            let radius = min(4, barWidth / 2, barHeight)
            let barMark = bar.barClass.map { "mark \($0)" } ?? mark
            if bar.count > 0 {
                marks += """
                <path class="\(barMark)" d="M\(f(x)),\(f(plotBottom)) V\(f(y + radius)) \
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
            // One equal-width slot per bar keeps HTML labels under their bars.
            labels += index % labelStride == 0
                ? "<span>\(escape(bar.label))</span>"
                : "<span></span>"
        }

        return """
        <div class="colchart">\
        <div class="col-peak">\(SVGChart.grouped(maxCount))</div>\
        <svg viewBox="0 0 \(f(width)) \(f(height))" role="img" \
        aria-label="Bar chart, peak \(maxCount)" preserveAspectRatio="none" class="chart col-plot">
        <line class="grid" x1="0" y1="\(f(plotTop))" x2="\(f(width))" y2="\(f(plotTop))"/>
        <line class="grid" x1="0" y1="\(f(plotBottom))" x2="\(f(width))" y2="\(f(plotBottom))"/>
        \(marks)
        </svg>\
        <div class="col-axis">\(labels)</div>\
        </div>
        """
    }

    /// Horizontal bars for categorical breakdowns (kind, app/OS version). Built
    /// as HTML `<progress>` bars rather than a scaled SVG so text stays a fixed
    /// size regardless of card width and the bar length is data-driven via the
    /// `value`/`max` attributes (no inline styles — CSP-safe).
    static func rows(_ bars: [Bar]) -> String {
        guard bars.isEmpty == false else {
            return #"<p class="empty">No data yet</p>"#
        }
        let maxCount = max(bars.map(\.count).max() ?? 1, 1)
        var rows = ""
        for bar in bars {
            let meterClass = bar.barClass.map { "bar-meter \($0)" } ?? "bar-meter"
            rows += """
            <div class="bar-row">\
            <div class="bar-head"><span class="bar-name">\(escape(bar.label))</span>\
            <span class="bar-count">\(escape(bar.displayCount ?? grouped(bar.count)))</span></div>\
            <progress class="\(meterClass)" value="\(bar.count)" max="\(maxCount)"></progress>\
            </div>
            """
        }
        return "<div class=\"bars\">\(rows)</div>"
    }

    /// The daily "debris field" (diagnostics per day; the last day is today).
    /// Each day is a column of fragments, each fragment standing for `unit`
    /// reports — a round number picked so the busiest day needs at most
    /// `maxRows`. A remainder is a shorter shard on top, tilted like the
    /// wordmark's debris, so a column's height stays proportional to its
    /// count. Today is still filling, so its fragments are outlined rather
    /// than solid (a line chart plunged at its end). Exact counts ride on each
    /// column's <title>; the key under the chart says what a fragment is worth.
    static func fragments(_ days: [Bar], maxRows: Int = 8) -> String {
        guard days.contains(where: { $0.count > 0 }) else {
            return #"<p class="empty">No data yet</p>"#
        }
        let peak = days.map(\.count).max() ?? 1
        let unit = fragmentUnit(peak: peak, maxRows: maxRows)
        let rows = (peak + unit - 1) / unit
        let size = 20.0, gap = 4.0, pitch = size + gap, slot = 38.0
        let headroom = 6.0
        let width = slot * Double(days.count)
        let height = headroom + Double(rows) * pitch - gap
        // Fixed, varied tilts so shards scatter the same way on every render.
        let tilts = [-11.0, 7.0, -4.0, 12.0, -8.0, 5.0, -13.0, 9.0]

        var columns = ""
        for (index, day) in days.enumerated() {
            let isToday = index == days.count - 1
            let fragment = isToday ? "frag partial" : "frag"
            let x = Double(index) * slot + (slot - size) / 2
            let whole = day.count / unit
            let remainder = day.count % unit
            var shapes = ""
            for row in 0..<whole {
                let y = height - Double(row) * pitch - size
                shapes += #"<rect class="\#(fragment)" x="\#(f(x))" y="\#(f(y))" width="\#(f(size))" height="\#(f(size))" rx="3"/>"#
            }
            if remainder > 0 {
                let shard = max(size * Double(remainder) / Double(unit), 4)
                let y = height - Double(whole) * pitch - shard
                let tilt = tilts[index % tilts.count]
                shapes += """
                <rect class="\(fragment)" x="\(f(x))" y="\(f(y))" width="\(f(size))" height="\(f(shard))" rx="2" \
                transform="rotate(\(f(tilt)) \(f(x + size / 2)) \(f(y + shard / 2)))"/>
                """
            }
            if day.count == 0 {
                shapes = #"<rect class="frag-zero" x="\#(f(x))" y="\#(f(height - 2))" width="\#(f(size))" height="2" rx="1"/>"#
            }
            let label = isToday ? "today so far" : day.label
            columns += "<g><title>\(escape(label)): \(grouped(day.count))</title>\(shapes)</g>"
        }

        let key = unit == 1 ? "1 report" : "\(grouped(unit)) reports"
        return """
        <div class="debris">\
        <svg viewBox="0 0 \(f(width)) \(f(height))" role="img" \
        aria-label="Reports per day, peak \(peak)" class="chart debris-plot">\(columns)</svg>\
        <div class="debris-axis"><span>\(escape(days.first?.label ?? ""))</span>\
        <span class="debris-key"><i></i>\(key)</span><span>Today</span></div>\
        </div>
        """
    }

    /// The smallest round number of reports per fragment that keeps the
    /// busiest day within `maxRows` fragments: 1–5, then 10, 15, 20, 25, 30,
    /// 40, 50, 75, 100, 150, …
    static func fragmentUnit(peak: Int, maxRows: Int) -> Int {
        for step in [1, 2, 3, 4, 5] where (peak + step - 1) / step <= maxRows {
            return step
        }
        var scale = 10.0
        while true {
            for mantissa in [1, 1.5, 2, 2.5, 3, 4, 5, 7.5] {
                let step = Int(mantissa * scale)
                if (peak + step - 1) / step <= maxRows { return step }
            }
            scale *= 10
        }
    }

    /// Tiny inline trend line for table rows and cards — no axes, grid, or
    /// labels; the adjacent text label (climbing/steady/falling) carries the
    /// meaning, per the "never encode only in geometry" rule. Empty when the
    /// series has no signal (the template shows an em dash instead).
    ///
    /// `tone` tints the line by direction (climbing/steady/falling — the design
    /// colors trends by what they mean); `id` disambiguates the arrowhead
    /// marker when several sparklines share a page, and the arrow is only drawn
    /// when one is supplied. As in `area`, the last point is today's partial
    /// bucket: a faint dashed tail, with the arrow on the last complete day.
    static func sparkline(
        _ series: [Int], width: Double = 96, height: Double = 24,
        id: String = "", tone: String = ""
    ) -> String {
        guard series.count > 1, series.contains(where: { $0 > 0 }) else { return "" }
        let maxValue = max(series.max() ?? 1, 1)
        let pad = 2.0
        // Leave headroom for the arrowhead on the right when one is drawn.
        let plotW = width - pad * 2 - (id.isEmpty ? 0 : 8)
        let plotH = height - pad * 2
        let stepX = plotW / Double(series.count - 1)

        func point(_ index: Int) -> (Double, Double) {
            (pad + Double(index) * stepX, pad + plotH * (1 - Double(series[index]) / Double(maxValue)))
        }
        let completeCount = series.count > 2 ? series.count - 1 : series.count
        var line = ""
        for index in 0..<completeCount {
            let (x, y) = point(index)
            line += index == 0 ? "M\(f(x)),\(f(y)) " : "L\(f(x)),\(f(y)) "
        }
        let sparkClass = tone.isEmpty ? "spark" : "spark \(tone)"
        var partial = ""
        if completeCount < series.count {
            let (fromX, fromY) = point(completeCount - 1)
            let (toX, toY) = point(completeCount)
            partial = #"<path class="\#(sparkClass) partial" d="M\#(f(fromX)),\#(f(fromY)) L\#(f(toX)),\#(f(toY))"/>"#
        }
        var defs = ""
        var markerRef = ""
        if id.isEmpty == false {
            let markerID = "spk-\(escapeAttr(id))"
            defs = """
            <defs><marker id="\(markerID)" viewBox="0 0 12 12" markerWidth="11" markerHeight="11" \
            refX="8.5" refY="6" orient="auto" markerUnits="userSpaceOnUse">\
            <path d="M1,1 L11,6 L1,11 L4,6 Z" class="spark-head \(tone)"/></marker></defs>
            """
            markerRef = #" marker-end="url(#\#(markerID))""#
        }
        return """
        <svg viewBox="0 0 \(f(width)) \(f(height))" width="\(f(width))" height="\(f(height))" \
        role="img" aria-label="Daily trend, peak \(maxValue)" class="chart sparkline">\
        \(defs)\(partial)<path class="\(sparkClass)" d="\(line)"\(markerRef)/></svg>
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

    /// Thousands-separated integer, e.g. 3421 → "3,421". Internal because the
    /// dashboard controllers format display counts with the same rule.
    static func grouped(_ value: Int) -> String {
        let sign = value < 0 ? "-" : ""
        let digits = Array(String(abs(value)))
        var out = ""
        for (index, digit) in digits.enumerated() {
            if index > 0 && (digits.count - index) % 3 == 0 { out += "," }
            out.append(digit)
        }
        return sign + out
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
