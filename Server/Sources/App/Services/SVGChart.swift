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
    /// full-width one). Bars are square-cornered, like the rest of the pixel
    /// brand. Every bar gets a native tooltip. `markClass` tints the bars
    /// ("", "good", "danger") via the CSS `.mark` variants.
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
            let barMark = bar.barClass.map { "mark \($0)" } ?? mark
            if bar.count > 0 {
                marks += """
                <rect class="\(barMark)" x="\(f(x))" y="\(f(y))" width="\(f(barWidth))" height="\(f(barHeight))">\
                <title>\(escape(bar.label)): \(bar.count)</title></rect>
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

    /// A metrics histogram: `columns`, unless every count sits in one bucket.
    /// One full-width bar says nothing a sentence doesn't, so that case is
    /// the count and its bucket ("832, all in 0.25–0.5 s").
    static func histogram(_ bars: [Bar]) -> String {
        let filled = bars.filter { $0.count > 0 }
        guard filled.count == 1, let only = filled.first else { return columns(bars) }
        return """
        <div class="hist-single"><span class="n">\(grouped(only.count))</span>\
        <span class="t">all in \(escape(only.label))</span></div>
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
    /// Each day is a pile of square pixels, each standing for `unit` reports —
    /// a round number picked so the busiest day needs at most `maxRows`. A
    /// remainder is a shorter piece on top, so a pile's height stays
    /// proportional to its count. Today is still filling: its pile is ash
    /// (`partial`), and its top piece is the loose one — slipped half a pixel
    /// sideways, in the accent, the same move as the wordmark's full stop
    /// (`loose`; the slip is horizontal, so the pile's height is unchanged).
    /// Exact counts ride on each column's <title>; the key under the chart
    /// says what a pixel is worth.
    static func fragments(_ days: [Bar], maxRows: Int = 8) -> String {
        guard days.contains(where: { $0.count > 0 }) else {
            return #"<p class="empty">No data yet</p>"#
        }
        let peak = days.map(\.count).max() ?? 1
        let unit = fragmentUnit(peak: peak, maxRows: maxRows)
        let rows = (peak + unit - 1) / unit
        let size = 20.0, gap = 2.0, pitch = size + gap, slot = 38.0
        let headroom = 6.0
        let width = slot * Double(days.count)
        let height = headroom + Double(rows) * pitch - gap

        var columns = ""
        for (index, day) in days.enumerated() {
            let isToday = index == days.count - 1
            let fragment = isToday ? "frag partial" : "frag"
            let x = Double(index) * slot + (slot - size) / 2
            let whole = day.count / unit
            let remainder = day.count % unit
            // (top, height) of each piece, bottom up.
            var pieces: [(top: Double, height: Double)] = (0..<whole).map { row in
                (height - Double(row) * pitch - size, size)
            }
            if remainder > 0 {
                let shard = max(size * Double(remainder) / Double(unit), 4)
                pieces.append((height - Double(whole) * pitch - shard, shard))
            }
            var shapes = ""
            for (offset, piece) in pieces.enumerated() {
                let loose = isToday && offset == pieces.count - 1
                shapes += """
                <rect class="\(loose ? "frag loose" : fragment)" x="\(f(loose ? x + size / 2 : x))" \
                y="\(f(piece.top))" width="\(f(size))" height="\(f(piece.height))"/>
                """
            }
            if day.count == 0 {
                shapes = #"<rect class="frag-zero" x="\#(f(x))" y="\#(f(height - 2))" width="\#(f(size))" height="2"/>"#
            }
            let label = isToday ? "today so far" : day.label
            columns += "<g><title>\(escape(label)): \(grouped(day.count))</title>\(shapes)</g>"
        }

        let key = unit == 1 ? "1 report" : "\(grouped(unit)) reports"
        return """
        <div class="debris">\
        <svg viewBox="0 0 \(f(width)) \(f(height))" role="img" shape-rendering="crispEdges" \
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

    /// Tiny inline trend for table rows and cards — no axes, grid, or labels;
    /// the adjacent text label (climbing/steady/falling) carries the meaning,
    /// per the "never encode only in geometry" rule. Empty when the series has
    /// no signal (the template shows an em dash instead).
    ///
    /// Drawn in solid pixels, the way Micro 5 draws a stroke: one column of
    /// square pixels per day, lit at the day's level (the peak on the top
    /// row, zero on the bottom one). Where neighbours differ by more than a
    /// row, each fills half the step, so the line never breaks — a diagonal
    /// as a pixel font draws one. The SVG is drawn at its own size and never
    /// scaled, so the pixels stay whole; at `pixel: 4` they match the 44px
    /// Micro 5 figures beside them.
    ///
    /// `tone` tints the line by direction (climbing/steady/falling/new). The
    /// last day is today and still filling, as on the debris field: its half
    /// of the step is faint (`spark-today`), and its own pixel is the loose
    /// one, slipped half a pixel sideways in the accent (`spark-head`) — the
    /// SVG is that much wider. No arrowhead: it followed the last day's slope
    /// and could point up beside "falling".
    static func sparkline(
        _ series: [Int], pixel: Int = 3, rows: Int = 8, tone: String = ""
    ) -> String {
        guard series.count > 1, series.contains(where: { $0 > 0 }) else { return "" }
        let peak = max(series.max() ?? 1, 1)
        let levels = series.map { Int((Double($0) / Double(peak) * Double(rows - 1)).rounded()) }
        // A two-point series is all history; from three, the last is today.
        let today = series.count > 2 ? series.count - 1 : nil
        let slip = today == nil ? 0 : pixel / 2
        let width = series.count * pixel + slip
        let height = rows * pixel

        /// Rows `low...high` of the column at `x`, as one block.
        func block(_ x: Int, _ low: Int, _ high: Int) -> String {
            "M\(x) \((rows - 1 - high) * pixel)h\(pixel)v\((high - low + 1) * pixel)h-\(pixel)z"
        }
        var line = "", faint = "", head = ""
        for (index, level) in levels.enumerated() {
            // The rows this day covers: its own, plus its half of any step to
            // a neighbour (the lower day takes rows up to the midpoint, the
            // higher one the rest).
            var low = level, high = level
            for neighbour in [index - 1, index + 1] where levels.indices.contains(neighbour) {
                let other = levels[neighbour]
                let mid = (level + other) / 2
                if other > level { high = max(high, mid) }
                if other < level { low = min(low, mid + 1) }
            }
            let x = index * pixel
            if index == today {
                // Today has one neighbour, so its step runs one way.
                head = block(x + slip, level, level)
                if low < level { faint = block(x, low, level - 1) }
                if high > level { faint = block(x, level + 1, high) }
            } else {
                line += block(x, low, high)
            }
        }
        let sparkClass = tone.isEmpty ? "spark" : "spark \(tone)"
        let todayPaths = today == nil ? "" :
            (faint.isEmpty ? "" : #"<path class="spark-today" d="\#(faint)"/>"#)
            + #"<path class="spark-head" d="\#(head)"/>"#
        return """
        <svg viewBox="0 0 \(width) \(height)" width="\(width)" height="\(height)" \
        role="img" aria-label="Daily trend, peak \(peak)" shape-rendering="crispEdges" \
        class="chart sparkline"><path class="\(sparkClass)" d="\(line)"/>\(todayPaths)</svg>
        """
    }

    /// A waffle of categorical shares (OS version, app version): a 10 × 10
    /// grid of pixels, one per percent, filled column by column from the
    /// bottom left, beside a legend headed by the total. Slices beyond the
    /// fourth fold into a neutral "Other". Cells are allotted by largest
    /// remainder, so the grid always holds exactly 100 and the legend's
    /// percentages are the cell counts (a slice too small for a cell reads
    /// "<1%"). Emits the whole `.waffle-wrap` (svg +
    /// legend) so the template needs one `#unsafeHTML`; every share is
    /// printed as text in the legend.
    static func waffle(_ bars: [Bar], total totalLabel: String = "") -> String {
        let total = bars.reduce(0) { $0 + $1.count }
        guard total > 0 else { return #"<p class="empty">No data yet</p>"# }

        // Keep the top four, fold the remainder into "Other".
        var slices = Array(bars.prefix(4))
        let rest = bars.dropFirst(4).reduce(0) { $0 + $1.count }
        if rest > 0 { slices.append(Bar(label: "Other", count: rest)) }

        let exact = slices.map { Double($0.count) * 100 / Double(total) }
        var cells = exact.map { Int($0) }
        let byRemainder = exact.indices.sorted {
            exact[$0] - Double(cells[$0]) > exact[$1] - Double(cells[$1])
        }
        for index in byRemainder.prefix(100 - cells.reduce(0, +)) { cells[index] += 1 }

        let cell = 11.0, gap = 2.0, pitch = cell + gap
        let side = 10 * pitch - gap
        var groups = ""
        var legend = ""
        var filled = 0
        for (index, slice) in slices.enumerated() {
            let cls = index < 4 ? "s\(index + 1)" : "s-rest"
            var rects = ""
            for _ in 0..<cells[index] {
                let column = filled / 10, row = filled % 10
                rects += #"<rect x="\#(f(Double(column) * pitch))" y="\#(f(Double(9 - row) * pitch))" width="\#(f(cell))" height="\#(f(cell))"/>"#
                filled += 1
            }
            if rects.isEmpty == false {
                groups += #"<g class="\#(cls)"><title>\#(escape(slice.label)): \#(cells[index])%</title>\#(rects)</g>"#
            }
            // A slice too small for a cell still has reports: "<1%", not "0%".
            let share = cells[index] == 0 && slice.count > 0 ? "&lt;1%" : "\(cells[index])%"
            legend += """
            <div class="row"><span class="dot \(cls)"></span>\
            <span class="name">\(escape(slice.label))</span>\
            <span class="pct">\(share)</span></div>
            """
        }
        let head = totalLabel.isEmpty ? "" :
            #"<div class="waffle-total"><span class="label">Total</span><span class="n">\#(escape(totalLabel))</span></div>"#

        return """
        <div class="waffle-wrap">
        <svg viewBox="0 0 \(f(side)) \(f(side))" width="\(f(side))" height="\(f(side))" \
        role="img" aria-label="Share breakdown" shape-rendering="crispEdges" class="chart">\(groups)</svg>
        <div class="waffle-legend">\(head)\(legend)</div>
        </div>
        """
    }

    // MARK: - Helpers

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

    static func escape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
