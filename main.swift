// yoko: a bag in your menu bar that shows your fomo positions, live.
// Read-only. It keeps fomo.family open in a hidden web view with your own login
// and reads the same data the site itself fetches. No trading code anywhere.
//
// Build and run:  bash build.sh

import Cocoa
import WebKit
import SwiftUI
import Combine

// MARK: - Helpers

func num(_ a: Any?) -> Double {
    if let d = a as? Double { return d }
    if let n = a as? NSNumber { return n.doubleValue }
    if let s = a as? String { return Double(s) ?? 0 }
    return 0
}

let stableSymbols: Set<String> = ["USDC", "USDT", "USDG", "PYUSD", "DAI", "USDH"]

let moneyFmt: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .currency
    f.currencyCode = "USD"
    f.locale = Locale(identifier: "en_US")
    f.maximumFractionDigits = 2
    f.minimumFractionDigits = 2
    return f
}()

func money(_ v: Double) -> String {
    return moneyFmt.string(from: NSNumber(value: v)) ?? "$0.00"
}

func pct(_ v: Double) -> String {
    let sign = v >= 0 ? "+" : "−"
    return sign + String(format: "%.2f", abs(v * 100)) + "%"
}

// MARK: - Perf probe (diagnostics, off by default; Option + right-click > Perf log)
// Logs every main-thread hitch longer than 12 ms to ~/.yoko/perf.log, with what ran in it,
// plus a 5 s summary of how busy the main thread was. Nothing leaves the Mac.
final class Perf {
    var on = UserDefaults.standard.bool(forKey: "perfLog")
    private var iterStart: CFAbsoluteTime = 0
    private var tags: [String: Double] = [:]      // ms per source inside the current run loop pass
    private var sum: [String: Double] = [:]       // ms per source since the last summary
    private var busy = 0.0, hitches = 0, worst = 0.0
    private var lines: [String] = []
    let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".yoko/perf.log")
    let df: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()

    func start() {
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [unowned self] _, act in
            let now = CFAbsoluteTimeGetCurrent()
            if act == .afterWaiting {
                self.iterStart = now; self.tags.removeAll(keepingCapacity: true)
            } else if self.iterStart > 0 {
                let d = (now - self.iterStart) * 1000
                self.iterStart = 0
                guard self.on else { return }
                self.busy += d
                if d > 12 {
                    self.hitches += 1; self.worst = max(self.worst, d)
                    let known = self.tags.values.reduce(0, +)
                    let t = self.tags.sorted { $0.value > $1.value }.map { String(format: "%@ %.1f", $0.key, $0.value) }.joined(separator: ", ")
                    self.log(String(format: "%@  HITCH %.1f ms  [%@]  other %.1f", self.df.string(from: Date()), d, t, d - known))
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
        let tm = Timer(timeInterval: 5, repeats: true) { [unowned self] _ in self.summary() }
        RunLoop.main.add(tm, forMode: .common)
    }
    @discardableResult
    func measure<T>(_ tag: String, _ f: () -> T) -> T {
        guard on else { return f() }
        let a = CFAbsoluteTimeGetCurrent(); let r = f()
        let d = (CFAbsoluteTimeGetCurrent() - a) * 1000
        tags[tag, default: 0] += d; sum[tag, default: 0] += d
        return r
    }
    func mark(_ m: String) { if on { log(df.string(from: Date()) + "  -- " + m) } }
    func summary() {
        guard on else { return }
        let t = sum.sorted { $0.value > $1.value }.map { String(format: "%@ %.0f", $0.key, $0.value) }.joined(separator: ", ")
        log(String(format: "%@  5s: main busy %.0f ms (%.1f%%), hitches %d, worst %.0f ms  [%@]", df.string(from: Date()), busy, busy / 50, hitches, worst, t))
        busy = 0; hitches = 0; worst = 0; sum.removeAll(); flush()
    }
    func log(_ l: String) { lines.append(l); if lines.count >= 40 { flush() } }
    func flush() {
        guard !lines.isEmpty, let d = (lines.joined(separator: "\n") + "\n").data(using: .utf8) else { return }
        lines.removeAll()
        if let h = try? FileHandle(forWritingTo: file) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        else { try? d.write(to: file) }
    }
}
let perf = Perf()

// MARK: - Data

struct Holding {
    let key: String          // "address:networkId"
    let address: String
    let network: Int
    let symbol: String
    var amount: Double
    var price: Double
    var change24: Double
    let avgEntry: Double
    let imageURL: URL?
}

struct Pos: Identifiable {
    let id: String
    let address: String
    let network: Int
    let symbol: String
    let value: Double
    let change24: Double
    let pnl: Double?          // from entry
    let imageURL: URL?
    let perpLabel: String?    // "LONG 5x" for perps
    var margin: Double? = nil // perps: margin incl. pnl, shown under the name like in fomo
    var pnlUsd: Double? = nil // perps: unrealized pnl in $
}

final class Store: ObservableObject {
    @Published var total: Double = 0       // positions only, no cash
    @Published var delta24: Double = 0
    @Published var positions: [Pos] = []
    var updated: Date? = nil
    @Published var needsLogin = false
    @Published var level: Int = 0          // -3 ... +3
    @Published var asleep = true
    @Published var openTick = 0
    var move15: Double = 0
}

// MARK: - Colours (variant D)

let upColor = NSColor(srgbRed: 0x6F / 255.0, green: 0xC3 / 255.0, blue: 0xFF / 255.0, alpha: 1)
let downColor = NSColor(srgbRed: 0xFF / 255.0, green: 0x5F / 255.0, blue: 0xA8 / 255.0, alpha: 1)   // raspberry (was amber)
let tearColor = NSColor(srgbRed: 0x9A / 255.0, green: 0xD7 / 255.0, blue: 0xFF / 255.0, alpha: 1)
let fomoNavy = Color(red: 6 / 255, green: 5 / 255, blue: 16 / 255)
let fomoLine = Color(red: 203 / 255, green: 208 / 255, blue: 235 / 255).opacity(0.1)
let dimText = Color(red: 152 / 255, green: 153 / 255, blue: 163 / 255)
let dimmer = Color(red: 71 / 255, green: 75 / 255, blue: 82 / 255)
let moreBlue = Color(red: 141 / 255, green: 147 / 255, blue: 1)

func mix(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
    let x = a.usingColorSpace(.sRGB)!, y = b.usingColorSpace(.sRGB)!
    return NSColor(srgbRed: x.redComponent + (y.redComponent - x.redComponent) * t,
                   green: x.greenComponent + (y.greenComponent - x.greenComponent) * t,
                   blue: x.blueComponent + (y.blueComponent - x.blueComponent) * t, alpha: 1)
}

// same palette as the rest of the bar
let perpUp = Color(nsColor: upColor)
let perpDown = Color(nsColor: downColor)

func tone(_ v: Double) -> Color {
    if v > 0.0005 { return Color(nsColor: upColor) }
    if v < -0.0005 { return Color(nsColor: downColor) }
    return dimText
}

// MARK: - Bag: 7 moods + sleep, animated. Drawn on a 36x36 grid, eyes cut out.

let white95 = NSColor(white: 0.95, alpha: 1)

func bodyColor(level: Int, asleep: Bool) -> NSColor {
    if asleep { return white95 }
    switch level {
    case 3, 2: return upColor
    case 1: return mix(white95, upColor, 0.55)
    case -1: return mix(white95, downColor, 0.55)
    case -2, -3: return downColor
    default: return white95
    }
}

var helloAt: Double = -100
var tickAt: Double = -100
var tickDir: Double = 0
var liveBody: NSColor? = nil
// eyes follow the cursor, the bag lights up when pressed (idea from Noe's "ai with a face")
var lookX: CGFloat = 0, lookY: CGFloat = 0
var pressAt: Double = -100
var calmUntil: Double = 0      // panel layout animation running: skip bag redraws until then
var panelBagCache: NSImage? = nil
func animating() -> Bool { Date().timeIntervalSinceReferenceDate < calmUntil }
struct GeoGroup: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) { content.geometryGroup() } else { content }
    }
}
let glowColor = NSColor(srgbRed: 0.86, green: 1.0, blue: 0.93, alpha: 1)
func pressGlow(_ t: Double) -> CGFloat {
    let u = t - pressAt
    if u < 0 || u > 0.9 { return 0 }
    return u < 0.08 ? CGFloat(u / 0.08) : CGFloat(exp(-(u - 0.08) * 4.2))
}
func updateLook(from center: NSPoint) {
    let m = NSEvent.mouseLocation
    let dx = m.x - center.x, dy = center.y - m.y
    let far = hypot(dx, dy) > 1100
    let tx = far ? 0 : max(-1, min(1, dx / 260)), ty = far ? 0 : max(-1, min(1, dy / 220))
    lookX += (tx - lookX) * 0.14; lookY += (ty - lookY) * 0.14
}

func drawBag(level: Int, asleep: Bool, t: Double, size: CGFloat, body bodyIn: NSColor, template: Bool, menuBar: Bool) -> NSImage {
    let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
        guard let ctx = NSGraphicsContext.current else { return false }
        let k = menuBar ? 0.6 : 1.0   // smaller moves in the menu bar
        var hy: CGFloat = 5, sx: CGFloat = 1, sy: CGFloat = 1, dx: CGFloat = 0, dy: CGFloat = 0, lx: CGFloat = 0
        var open: CGFloat = 1
        let bx = (t + 0.4).truncatingRemainder(dividingBy: 3.2) / 0.16
        let blink: CGFloat = bx < 1 ? CGFloat(1 - sin(Double.pi * bx) * 0.95) : 1
        var eye = "ready"
        var sparks = false, tear = false, sweat = false
        var rot: CGFloat = 0, ly: CGFloat = 0

        if asleep {
            eye = "sleep"; hy = 7.5
            let b = sin(t * 1.3); sy = 1 + 0.025 * CGFloat(b); sx = 1 - 0.015 * CGFloat(b)
        } else {
            switch level {
            case 3:
                eye = "star"
                let ph = (t.truncatingRemainder(dividingBy: 0.7)) / 0.7, h = 4 * ph * (1 - ph)
                dy = CGFloat(-3.5 * h * k); sy = CGFloat(1 + 0.08 * h - 0.08 * max(0, 1 - ph * 6)); sx = CGFloat(1 - 0.05 * h)
                hy = CGFloat(2 - h); sparks = true
            case 2:
                eye = "up"
                let ph = (t.truncatingRemainder(dividingBy: 1.1)) / 1.1, h = 4 * ph * (1 - ph)
                dy = CGFloat(-2.6 * h * k * (ph < 0.8 ? 1 : 0))
                let land = max(0, 1 - ph * 8); sy = CGFloat(1 - 0.06 * land); sx = CGFloat(1 + 0.04 * land)
                hy = CGFloat(2.5 - 1.5 * h)
            case 1:
                eye = "smile"; dx = CGFloat(0.5 * sin(t * 3) * k); hy = 4; sy = CGFloat(1 + 0.015 * sin(t * 6))
            case -1:
                eye = "worry"; open = blink; dy = 0.6; hy = 6.5; sy = CGFloat(1 - 0.015 * sin(t * 1.6))
            case -2:
                eye = "down"; let s = (sin(t * 1.4) + 1) / 2
                sy = CGFloat(1 - 0.05 * s); sx = CGFloat(1 + 0.035 * s); hy = CGFloat(8.5 + s); tear = true
            case -3:
                eye = "shock"; let shaking = t.truncatingRemainder(dividingBy: 1.6) < 0.6
                dx = CGFloat(sin(t * 38) * 0.9 * (shaking ? 1 : 0.2) * k); hy = 9.5; sweat = true
            default:
                open = blink
                let b = sin(t * 2.2); sy = CGFloat(1 + 0.02 * b); sx = CGFloat(1 - 0.012 * b)
                let look: [CGFloat] = [0, 0, -1.3, -1.3, 0, 1.3, 1.3, 0]
                lx = look[Int(t / 0.6) % 8]
            }
        }

        // idle life: every few seconds a small random action, like Golem
        if !asleep && level > -3 {
            let calmK: CGFloat = abs(level) >= 2 ? 0.5 : 1
            let m: CGFloat = (menuBar ? 0.9 : 1) * calmK
            let period = 4.6
            let seg = floor(t / period), u = t - seg * period
            var hsh = UInt64(abs(Int64(seg))) &* 0x9E3779B97F4A7C15; hsh ^= hsh >> 29; hsh = hsh &* 0xBF58476D1CE4E5B9; hsh ^= hsh >> 32
            let act = Int(hsh % 6)
            let side: CGFloat = (hsh >> 8) % 2 == 0 ? 1 : -1
            let ease = CGFloat(min(1, min(u / 0.18, max(0, (1.7 - u) / 0.2))))
            if u < 1.7 {
                switch act {
                case 0: lx += 2.2 * side * ease * m; rot += 5 * side * ease * m        // glance + tilt
                case 1: if u < 0.45 { dy -= CGFloat(3.2 * sin(Double.pi * u / 0.45)) * m }   // little hop
                        else if u < 0.75 { let w = CGFloat(sin((u - 0.45) / 0.3 * Double.pi)); sy -= 0.08 * w * m; sx += 0.06 * w * m }
                case 2: rot += CGFloat(9 * sin(u * 13) * exp(-u * 2.6)) * m                // wiggle
                case 3: if u < 0.14 || (u > 0.3 && u < 0.44) { open = 0.08 }              // double blink
                case 4: ly -= 1.6 * ease * m; hy -= 1.5 * ease * m; sy += 0.04 * ease * m   // looks up
                default: rot += 3 * side * ease * m; dx += 0.8 * side * ease * m        // lean
                }
            }
            // hello when the panel opens
            let h = t - helloAt
            if h >= 0 && h < 0.9 {
                if h < 0.4 { dy -= CGFloat(3.6 * sin(Double.pi * h / 0.4)) }
                rot += CGFloat(10 * sin(h * 16) * exp(-h * 4))
            }
        }
        if !asleep && level == 0 { sy += CGFloat(0.015 * sin(t * 2.2)) }
        // look at the cursor: eyes move, the bag leans a little toward it
        if !asleep && eye != "star" {
            lx += lookX * (menuBar ? 1.6 : 2.0); ly += lookY * (menuBar ? 1.1 : 1.5); rot += lookX * 3.5
        }
        // press: quick squash, then pops back up while it glows
        let pu = t - pressAt
        if pu >= 0 && pu < 0.5 {
            if pu < 0.1 { let w = CGFloat(pu / 0.1); sy -= 0.1 * w; sx += 0.07 * w }
            else { let w = CGFloat(sin((pu - 0.1) / 0.4 * Double.pi) * exp(-(pu - 0.1) * 3)); sy += 0.07 * w; sx -= 0.04 * w; dy -= 1.6 * w }
        }
        let tk = t - tickAt
        if !asleep && tk >= 0 && tk < 0.6 {
            let w = CGFloat(sin(Double.pi * tk / 0.6))
            if tickDir > 0 { dy -= 1.4 * w; sy += 0.03 * w } else { sy -= 0.05 * w; sx += 0.035 * w }
        }

        // 42-unit canvas with room around the bag so hops and tilts never get cut
        let tr = NSAffineTransform()
        tr.scale(by: size / 42.0)
        tr.translateX(by: 3, yBy: 2.2)
        tr.concat()

        // extras behind / around the bag
        let gk = pressGlow(t)
        if gk > 0.01 && !menuBar {
            let c = NSColor(srgbRed: 0.6, green: 0.97, blue: 0.77, alpha: 0.38 * gk)
            if let gr = NSGradient(colors: [c, c.withAlphaComponent(0)]) {
                gr.draw(in: NSBezierPath(ovalIn: NSRect(x: -4, y: 2, width: 44, height: 40)), relativeCenterPosition: .zero)
            }
        }
        if sparks && !menuBar {
            upColor.setStroke()
            for i in 0..<5 {
                let a = (t * 1.6 + Double(i) / 5).truncatingRemainder(dividingBy: 1)
                let ang = Double(i) * 1.256 + t * 0.4, r = 8 + a * 12
                let cx = CGFloat(18 + cos(ang) * r), cy = CGFloat(14 + sin(ang) * r * 0.6 - a * 4), s = CGFloat(1.7 * (1 - a * 0.5))
                let p = NSBezierPath()
                p.move(to: NSPoint(x: cx, y: cy - s)); p.line(to: NSPoint(x: cx, y: cy + s))
                p.move(to: NSPoint(x: cx - s, y: cy)); p.line(to: NSPoint(x: cx + s, y: cy))
                p.lineWidth = 1.6; p.lineCapStyle = .round
                NSColor(cgColor: upColor.cgColor.copy(alpha: CGFloat(min(1, (1 - a) * 1.6))) ?? upColor.cgColor)?.setStroke()
                p.stroke()
            }
        }

        let g = NSAffineTransform()
        g.translateX(by: 18 + dx, yBy: 33.5 + dy)
        g.rotate(byDegrees: rot)
        g.scaleX(by: sx, yBy: sy)
        g.translateX(by: -18, yBy: -33.5)
        NSGraphicsContext.saveGraphicsState()
        g.concat()

        let body = gk > 0.01 && !template ? mix(bodyIn, glowColor, gk * 0.85) : bodyIn
        body.setFill(); body.setStroke()
        let handle = NSBezierPath()
        handle.move(to: NSPoint(x: 12.5, y: 13))
        handle.curve(to: NSPoint(x: 23.5, y: 13), controlPoint1: NSPoint(x: 12.5, y: hy), controlPoint2: NSPoint(x: 23.5, y: hy))
        handle.lineWidth = 3.4; handle.lineCapStyle = .round; handle.stroke()
        NSBezierPath(roundedRect: NSRect(x: 4.5, y: 12, width: 27, height: 21.5), xRadius: 6, yRadius: 6).fill()

        for x0 in [CGFloat(13.5), CGFloat(22.5)] {
            let x = x0 + lx, y: CGFloat = 21 + ly
            ctx.compositingOperation = .destinationOut
            switch eye {
            case "ready":
                let h = 6.8 * open
                NSBezierPath(roundedRect: NSRect(x: x - 1.9, y: y - h / 2, width: 3.8, height: max(0.6, h)), xRadius: 1.9, yRadius: min(1.9, h / 2)).fill()
            case "smile":
                NSBezierPath(roundedRect: NSRect(x: x - 1.9, y: y - 3.6, width: 3.8, height: 6.6), xRadius: 1.9, yRadius: 1.9).fill()
                ctx.compositingOperation = .sourceOver; body.setFill()
                NSBezierPath(ovalIn: NSRect(x: x - 3.4, y: y + 0.8, width: 6.8, height: 5.2)).fill()
            case "up":
                let p = NSBezierPath()
                p.move(to: NSPoint(x: x - 3, y: y + 1.5))
                p.curve(to: NSPoint(x: x + 3, y: y + 1.5), controlPoint1: NSPoint(x: x - 1, y: y - 1.8), controlPoint2: NSPoint(x: x + 1, y: y - 1.8))
                p.lineWidth = 2.2; p.lineCapStyle = .round; p.stroke()
            case "star":
                let p = NSBezierPath()
                p.move(to: NSPoint(x: x, y: y - 3.4)); p.line(to: NSPoint(x: x + 1, y: y - 1)); p.line(to: NSPoint(x: x + 3.4, y: y))
                p.line(to: NSPoint(x: x + 1, y: y + 1)); p.line(to: NSPoint(x: x, y: y + 3.4)); p.line(to: NSPoint(x: x - 1, y: y + 1))
                p.line(to: NSPoint(x: x - 3.4, y: y)); p.line(to: NSPoint(x: x - 1, y: y - 1)); p.close(); p.fill()
            case "worry":
                let h = 6 * open
                NSBezierPath(roundedRect: NSRect(x: x - 1.9, y: y + 0.4 - h / 2, width: 3.8, height: max(0.6, h)), xRadius: 1.9, yRadius: min(1.9, h / 2)).fill()
                let s: CGFloat = x0 < 18 ? 1 : -1
                let p = NSBezierPath()
                p.move(to: NSPoint(x: x - 3, y: y - 5.2 + s * 1.1)); p.line(to: NSPoint(x: x + 3, y: y - 5.2 - s * 1.1))
                p.lineWidth = 1.6; p.lineCapStyle = .round; p.stroke()
            case "down":
                let p = NSBezierPath()
                p.move(to: NSPoint(x: x - 2.6, y: y - 1)); p.line(to: NSPoint(x: x + 2.6, y: y - 1)); p.line(to: NSPoint(x: x + 2.6, y: y + 1.2))
                p.appendArc(withCenter: NSPoint(x: x, y: y + 1.2), radius: 2.6, startAngle: 0, endAngle: 180, clockwise: false)
                p.close(); p.fill()
            case "shock":
                NSBezierPath(ovalIn: NSRect(x: x - 3.3, y: y - 3.3, width: 6.6, height: 6.6)).fill()
                ctx.compositingOperation = .sourceOver; body.setFill()
                let jx = CGFloat(sin(t * 50 + Double(x0)) * 0.3)
                NSBezierPath(ovalIn: NSRect(x: x - 0.95 + jx, y: y - 0.95, width: 1.9, height: 1.9)).fill()
            case "sleep":
                let p = NSBezierPath()
                p.move(to: NSPoint(x: x - 3, y: y))
                p.curve(to: NSPoint(x: x + 3, y: y), controlPoint1: NSPoint(x: x - 1, y: y + 1.7), controlPoint2: NSPoint(x: x + 1, y: y + 1.7))
                p.lineWidth = 2; p.lineCapStyle = .round; p.stroke()
            default: break
            }
            ctx.compositingOperation = .sourceOver
        }
        NSGraphicsContext.restoreGraphicsState()

        if tear || sweat {
            let d = sweat ? t.truncatingRemainder(dividingBy: 1.6) / 1.6 : t.truncatingRemainder(dividingBy: 2.2) / 2.2
            let x: CGFloat = sweat ? 31 : 12.5
            let y0 = CGFloat(sweat ? 10 + d * 9 : 24 + d * 9)
            let p = NSBezierPath()
            p.move(to: NSPoint(x: x, y: y0))
            p.curve(to: NSPoint(x: x, y: y0 + 4.2), controlPoint1: NSPoint(x: x - 2.2, y: y0 + 2.8), controlPoint2: NSPoint(x: x - 1.6, y: y0 + 4.2))
            p.curve(to: NSPoint(x: x, y: y0), controlPoint1: NSPoint(x: x + 1.6, y: y0 + 4.2), controlPoint2: NSPoint(x: x + 2.2, y: y0 + 2.8))
            (template ? NSColor.black : tearColor).withAlphaComponent(CGFloat(1 - d * 0.7)).setFill()
            p.fill()
        }
        return true
    }
    img.isTemplate = template
    return img
}

// MARK: - Strip (popover)

let chainSlug: [Int: String] = [1399811149: "solana", 4663: "robinhood", 56: "bnb", 8453: "base", 1: "ethereum"]

struct Rolling: View {
    let text: String
    let size: CGFloat
    var weight: Font.Weight = .medium
    var color: Color = .white
    var body: some View {
        let t = Text(text).font(.system(size: size, weight: weight)).foregroundColor(color).monospacedDigit()
        if #available(macOS 14.0, *) {
            t.contentTransition(.numericText())
        } else {
            t
        }
    }
}

// A number that counts from the old value to the new one, with a soft tint that fades out.
struct CountMod: AnimatableModifier {
    var value: Double
    let make: (Double) -> Text
    var animatableData: Double {
        get { value }
        set { value = newValue }
    }
    func body(content: Content) -> some View { make(value).monospacedDigit() }
}

struct Count: View {
    let value: Double
    let size: CGFloat
    var weight: Font.Weight = .medium
    var color: Color = .white
    var tintOnChange = true
    let text: (Double) -> String
    @State private var shown: Double? = nil
    @State private var tint: Color? = nil
    var body: some View {
        Text("")
            .modifier(CountMod(value: shown ?? value, make: { v in
                Text(text(v)).font(.system(size: size, weight: weight)).foregroundColor(tint ?? color)
            }))
            .onAppear { shown = value }
            .onChange(of: value) { new in
                let old = shown ?? new
                let rel = abs(new - old) / max(abs(old), 1)
                if old == 0 || rel > 0.5 { shown = new; return }
                if rel < 0.004 {
                    // small live moves: just switch, no running animation (keeps the panel still and light)
                    var tr = Transaction(); tr.disablesAnimations = true
                    withTransaction(tr) { shown = new }
                    return
                }
                if tintOnChange { tint = new > old ? Color(nsColor: upColor) : Color(nsColor: downColor) }
                withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.9)) { shown = new }
                withAnimation(.easeOut(duration: 1.1).delay(0.35)) { tint = nil }
            }
    }
}

// Total with grey cents, counting the same way.
struct CountTotal: View {
    let value: Double
    @State private var shown: Double? = nil
    @State private var tint: Color? = nil
    var body: some View {
        Text("")
            .modifier(CountMod(value: shown ?? value, make: { v in
                let parts = money(v).split(separator: ".")
                return Text(String(parts.first ?? "$0")).foregroundColor(tint ?? .white)
                    + Text("." + String(parts.count > 1 ? parts[1] : "00")).foregroundColor(tint?.opacity(0.7) ?? dimText)
            }))
            .font(.system(size: 16, weight: .semibold))
            .onAppear { shown = value }
            .onChange(of: value) { new in
                let old = shown ?? new
                if old == 0 || abs(new - old) / max(abs(old), 1) > 0.5 { shown = new; return }
                // live ticks glide quietly; only a real move (>= $1) flashes and makes the bag hop
                if abs(new - old) < 1 {
                    var tr = Transaction(); tr.disablesAnimations = true
                    withTransaction(tr) { shown = new }
                    return
                }
                tint = new > old ? Color(nsColor: upColor) : Color(nsColor: downColor)
                let now = Date().timeIntervalSinceReferenceDate
                if now - tickAt > 4 { tickAt = now; tickDir = new >= old ? 1 : -1 }
                withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 1.0)) { shown = new }
                withAnimation(.easeOut(duration: 1.2).delay(0.4)) { tint = nil }
            }
    }
}

// Coin picture: kept on disk in ~/.yoko/icons once loaded, retried until it loads,
// first letter only for the first seconds of a brand new coin.
var iconCache: [URL: NSImage] = [:]
let iconDir: URL = {
    let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".yoko/icons")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}()

func iconFile(_ u: URL) -> URL {
    var h: UInt64 = 1469598103934665603
    for b in u.absoluteString.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
    return iconDir.appendingPathComponent(String(h, radix: 16))
}

struct CoinIcon: View {
    let url: URL?
    let symbol: String
    @State private var img: NSImage? = nil
    var body: some View {
        ZStack {
            if let i = img {
                Image(nsImage: i).resizable().scaledToFill().transition(.opacity)
            } else {
                Circle().fill(Color.white.opacity(0.08))
                Text(String(symbol.prefix(1))).font(.system(size: 11, weight: .semibold)).foregroundColor(dimText)
            }
        }
        .task(id: url) { await load() }
    }
    func load() async {
        guard let u = url else { return }
        while !Task.isCancelled {
            if let c = cachedIcon(u) { withAnimation(.easeOut(duration: 0.25)) { img = c }; return }
            prefetchIcon(u)
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }
}

// coin pictures come as big as 512 px; keep a small 64 px copy so animations never rescale a huge image
func smallIcon(_ i: NSImage) -> NSImage {
    let s = NSSize(width: 64, height: 64)
    let out = NSImage(size: s)
    out.lockFocus()
    NSGraphicsContext.current?.imageInterpolation = .high
    i.draw(in: NSRect(origin: .zero, size: s), from: .zero, operation: .copy, fraction: 1)
    out.unlockFocus()
    return out
}

func cachedIcon(_ u: URL) -> NSImage? {
    if let c = iconCache[u] { return c }
    if let d = try? Data(contentsOf: iconFile(u)), let i = NSImage(data: d) { let sm = smallIcon(i); iconCache[u] = sm; return sm }
    return nil
}

// Loads in the background as soon as a coin shows up, so the picture is ready before the window opens.
var iconLoading: Set<URL> = []
func prefetchIcon(_ u: URL) {
    guard u.scheme == "https", cachedIcon(u) == nil, !iconLoading.contains(u) else { return }
    iconLoading.insert(u)
    Task { @MainActor in
        var req = URLRequest(url: u, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15)
        req.setValue(safariUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://fomo.family/", forHTTPHeaderField: "Referer")
        var attempt = 0
        while true {
            if let (d, _) = try? await URLSession.shared.data(for: req), let i = NSImage(data: d) {
                iconCache[u] = smallIcon(i)
                try? d.write(to: iconFile(u))
                break
            }
            if attempt == 0 { print("yoko: coin picture did not load, retrying") }
            attempt += 1
            try? await Task.sleep(nanoseconds: UInt64(min(30, 2 + attempt * 3)) * 1_000_000_000)
        }
        iconLoading.remove(u)
    }
}

// details of an opened coin: appear with a short fade + slide, no size animation
struct FadeIn: ViewModifier {
    @State private var on = false
    func body(content: Content) -> some View {
        content.opacity(on ? 1 : 0).offset(x: on ? 0 : -6)
            .onAppear { withAnimation(.easeOut(duration: 0.22)) { on = true } }
    }
}

// which coin is open; shared by the strip and the dropdown card
final class Sel: ObservableObject { @Published var id: String? = nil }
let sel = Sel()
var openCoinAction: (Pos) -> Void = { _ in }
var chipRects: [String: CGRect] = [:]
struct ChipFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}
// small card that drops under the tapped chip, same width as the chip; plain text, nothing animates inside
func shortMoney(_ v: Double) -> String { String(money(v.rounded()).split(separator: ".").first ?? "$0") }
struct CoinCard: View {
    let p: Pos
    let w: CGFloat
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(money(p.value)).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                    .lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                if let u = p.pnlUsd {
                    let uc = u >= 0 ? perpUp : perpDown
                    Text((u >= 0 ? "+" : "−") + money(abs(u))).font(.system(size: 10.5, weight: .semibold)).foregroundColor(uc)
                        .lineLimit(1).fixedSize()
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(uc.opacity(0.13)))
                }
            }
            HStack(spacing: 6) {
                Text((p.margin != nil ? "Margin " : "In ") + shortMoney(p.margin ?? (p.value - (p.pnlUsd ?? 0))))
                    .font(.system(size: 10.5)).foregroundColor(dimText).lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                Button(action: { openCoinAction(p) }) {
                    Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .bold)).foregroundColor(.white.opacity(0.7))
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(width: w, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(red: 14 / 255, green: 13 / 255, blue: 26 / 255))
            .shadow(color: .black.opacity(0.45), radius: 10, x: 0, y: 5))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(fomoLine, lineWidth: 1))
    }
}
// the card's content, live values; the margin leaves room for its shadow
let cardPad: CGFloat = 16
struct LiveCard: View {
    @ObservedObject var store: Store
    let id: String
    let w: CGFloat
    var body: some View {
        Group {
            if let p = store.positions.first(where: { $0.id == id }) { CoinCard(p: p, w: w) } else { Color.clear.frame(width: w, height: 1) }
        }
        .padding(cardPad)
    }
}
// Shows/hides the card with AppKit/Core Animation (opacity + 6 pt slide), which runs in the window server,
// so busy moments on the main thread can't make it stutter. Two prebuilt hosts swap when another coin opens.
final class CardHost {
    let store: Store
    weak var parent: NSView?
    private var hosts: [FirstMouseHost<LiveCard>] = []
    private var cur = -1
    private var curID: String?
    init(store: Store, parent: NSView) {
        self.store = store; self.parent = parent
        for _ in 0..<2 {
            let h = FirstMouseHost(rootView: LiveCard(store: store, id: "", w: 150))
            h.wantsLayer = true; h.isHidden = true
            parent.addSubview(h)
            hosts.append(h)
        }
    }
    private func target(_ id: String, _ h: FirstMouseHost<LiveCard>) -> NSPoint? {
        guard let r = chipRects[id], let par = parent else { return nil }
        let w = max(r.width, 150)
        let x = min(max(r.minX, 18), par.bounds.width - 18 - w) - cardPad
        let top = r.maxY + 16 - cardPad
        return NSPoint(x: x, y: par.isFlipped ? top : par.bounds.height - top - h.frame.height)
    }
    func set(_ id: String?) {
        if cur >= 0, let old = Optional(hosts[cur]) {
            NSAnimationContext.runAnimationGroup({ c in
                c.duration = 0.14; c.timingFunction = CAMediaTimingFunction(name: .easeOut)
                old.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self = self else { return }
                if self.cur < 0 || self.hosts[self.cur] !== old { old.isHidden = true }
            })
        }
        cur = -1; curID = nil
        guard let id = id, let r = chipRects[id], let par = parent else { return }
        let i = hosts.firstIndex(where: { $0.isHidden }) ?? (hosts[0].alphaValue < hosts[1].alphaValue ? 0 : 1)
        let h = hosts[i]
        h.layer?.removeAllAnimations()
        h.rootView = LiveCard(store: store, id: id, w: max(r.width, 150))
        h.setFrameSize(h.fittingSize)
        guard let end = target(id, h) else { return }
        let dy: CGFloat = par.isFlipped ? -6 : 6
        h.alphaValue = 0
        h.setFrameOrigin(NSPoint(x: end.x, y: end.y + dy))
        h.isHidden = false
        cur = i; curID = id
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.22
            c.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            h.animator().alphaValue = 1
            h.animator().setFrameOrigin(end)
        }
    }
    // chips moved (positions reordered): keep the open card under its coin, no animation
    func follow() {
        guard cur >= 0, let id = curID, let p = target(id, hosts[cur]) else { return }
        if hosts[cur].frame.origin != p { hosts[cur].setFrameOrigin(p) }
    }
    func hideNow() {
        for h in hosts { h.layer?.removeAllAnimations(); h.alphaValue = 0; h.isHidden = true }
        cur = -1; curID = nil
    }
}
var cardHost: CardHost?

struct CoinCell: View {
    let p: Pos
    let isOpen: Bool
    let toggle: () -> Void
    let open: (Pos) -> Void
    @State private var hover = false
    // compact: coin + % ; tap opens the details for this one coin only
    var pctValue: Double { p.margin != nil ? p.change24 : (p.pnl ?? p.change24) }
    var body: some View {
        let pc = pctValue
        let c = pc >= 0 ? perpUp : perpDown
        HStack(spacing: 0) {
            CoinIcon(url: p.imageURL, symbol: p.symbol)
                .frame(width: 26, height: 26).clipShape(Circle()).drawingGroup()
                .padding(.trailing, 9)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text("$" + p.symbol).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                    if let l = p.perpLabel {
                        Text(l).font(.system(size: 9, weight: .bold)).foregroundColor(moreBlue)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Color(red: 81 / 255, green: 106 / 255, blue: 246 / 255).opacity(0.16)))
                    }
                }
                Count(value: pc * 100, size: 12, weight: .semibold, color: c, tintOnChange: false,
                      text: { ($0 >= 0 ? "+" : "−") + String(format: abs($0) >= 100 ? "%.0f%%" : "%.1f%%", abs($0)) })
            }
        }
        .padding(.leading, 9).padding(.trailing, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(hover || isOpen ? Color.white.opacity(0.05) : Color.white.opacity(0.025)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(isOpen ? Color.white.opacity(0.12) : fomoLine, lineWidth: 1))
        .contentShape(Rectangle())
        .background(GeometryReader { g in
            Color.clear.preference(key: ChipFrames.self, value: [p.id: g.frame(in: .named("pop"))])
        })
        .modifier(GeoGroup())
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
        .onTapGesture { toggle() }
    }
}

// The bag inside the panel. A plain layer-backed view; its frames come from the menu-bar timer,
// so SwiftUI never has to re-render anything 24 times a second.
weak var panelBagView: BagLayerView?
final class BagLayerView: NSView {
    var store: Store?
    var size: CGFloat = 30
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
    }
    required init?(coder: NSCoder) { fatalError() }
    func render() {
        guard let st = store else { return }
        let t = Date().timeIntervalSinceReferenceDate
        let img = drawBag(level: st.level, asleep: st.asleep, t: t, size: size,
                          body: liveBody ?? bodyColor(level: st.level, asleep: st.asleep), template: false, menuBar: false)
        let sc = window?.backingScaleFactor ?? 2
        layer?.contentsScale = sc
        layer?.contents = img.layerContents(forContentsScale: sc)
    }
    override func mouseDown(with event: NSEvent) { pressAt = Date().timeIntervalSinceReferenceDate }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
struct LiveBag: NSViewRepresentable {
    let store: Store
    let size: CGFloat
    func makeNSView(context: Context) -> BagLayerView {
        let v = BagLayerView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        v.store = store; v.size = size
        panelBagView = v
        v.render()
        return v
    }
    func updateNSView(_ v: BagLayerView, context: Context) { panelBagView = v }
}

struct PanelView: View {
    @ObservedObject var store: Store
    let onLogin: () -> Void
    let onOpen: () -> Void
    let onOpenCoin: (Pos) -> Void
    let onQuit: () -> Void
    @State private var expanded = false
    @State private var shown = false
    @ObservedObject private var selection = sel
    func toggle(_ id: String) {
        calmUntil = Date().timeIntervalSinceReferenceDate + 0.42
        perf.mark("expand/collapse " + id)
        sel.id = sel.id == id ? nil : id
    }

    var dayPct: Double {
        let base = store.total - store.delta24
        return base > 0 ? store.delta24 / base : 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 10) {
                    LiveBag(store: store, size: 30).frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        CountTotal(value: store.total)
                        HStack(spacing: 4) {
                            Count(value: store.delta24, size: 11, weight: .semibold, color: tone(dayPct), tintOnChange: false, text: { ($0 >= 0 ? "+" : "−") + money(abs($0)) })
                            Text("·").font(.system(size: 11)).foregroundColor(dimText)
                            Count(value: dayPct * 100, size: 11, weight: .semibold, color: tone(dayPct), tintOnChange: false, text: { ($0 >= 0 ? "+" : "−") + String(format: "%.1f%%", abs($0)) })
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 11).fill(Color(red: 18 / 255, green: 17 / 255, blue: 26 / 255)))
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(fomoLine, lineWidth: 1))
                .onTapGesture(perform: onOpen)

                if store.needsLogin {
                    Button(action: onLogin) {
                        Text("Log in").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 11).fill(Color(red: 81 / 255, green: 106 / 255, blue: 246 / 255)))
                    }.buttonStyle(.plain)
                }

                ForEach(Array(store.positions.prefix(3).enumerated()), id: \.element.id) { i, p in
                    CoinCell(p: p, isOpen: selection.id == p.id, toggle: { toggle(p.id) }, open: onOpenCoin)
                        .transition(.asymmetric(insertion: .scale(scale: 0.6, anchor: .leading).combined(with: .opacity),
                                                removal: .scale(scale: 0.9).combined(with: .opacity)))
                        .opacity(shown ? 1 : 0).offset(y: shown ? 0 : 6)
                        .animation(.spring(response: 0.45, dampingFraction: 0.85).delay(0.05 * Double(i + 1)), value: shown)
                }

                if store.positions.count > 3 {
                    Button(action: { withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { expanded.toggle() } }) {
                        Text(expanded ? "−" : "+\(store.positions.count - 3)")
                            .font(.system(size: 12, weight: .medium)).foregroundColor(moreBlue)
                            .frame(minWidth: 34, minHeight: 42)
                            .background(RoundedRectangle(cornerRadius: 11).fill(Color(red: 81 / 255, green: 106 / 255, blue: 246 / 255).opacity(0.16)))
                    }.buttonStyle(.plain)
                }
            }
            .fixedSize()
            .animation(.spring(response: 0.5, dampingFraction: 0.78), value: store.positions.map { $0.id })

            if expanded && store.positions.count > 3 {
                HStack(spacing: 8) {
                    ForEach(store.positions.dropFirst(3)) { p in CoinCell(p: p, isOpen: selection.id == p.id, toggle: { toggle(p.id) }, open: onOpenCoin) }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(10)
        .background(fomoNavy)
        .onAppear { shown = false; DispatchQueue.main.async { shown = true } }
        .onChange(of: store.openTick) { _ in
            var tr = Transaction(); tr.disablesAnimations = true
            withTransaction(tr) { sel.id = nil; expanded = false; shown = false }
            DispatchQueue.main.async { shown = true }
        }
    }
}

// MARK: - Page hooks

let captureJS = """
(function(){
  if (window.__yoko) return; window.__yoko = 1;
  window.__fb = { ft: null, bal: null };
  function send(kind, t){ try { window.webkit.messageHandlers[kind].postMessage(t); } catch(e) {} }
  const of = window.fetch;
  function remember(u, init){
    if (u.indexOf('/proxy/filterTokens') >= 0 && !window.__fb.ft) window.__fb.ft = { url: u, init: init || {} };
    if (u.indexOf('/balances') >= 0) window.__fb.bal = { url: u, init: init || {} };
  }
  window.fetch = async function(...a){
    const u = (typeof a[0] === 'string' ? a[0] : (a[0] && a[0].url)) || '';
    try { remember(u, a[1]); } catch(e) {}
    const r = await of.apply(this, a);
    try { if (u.indexOf('/balances') >= 0) r.clone().text().then(function(t){ send('bal', t); }); } catch(e) {}
    return r;
  };
  const oo = XMLHttpRequest.prototype.open, os = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function(m, u){ this.__u = String(u || ''); return oo.apply(this, arguments); };
  XMLHttpRequest.prototype.send = function(){
    const x = this;
    x.addEventListener('load', function(){ try { if (x.__u.indexOf('/balances') >= 0) send('bal', x.responseText); } catch(e) {} });
    return os.apply(this, arguments);
  };
  // the bar asks for fresh prices of your coins the same way the site does
  window.__fbPrices = async function(list){
    const f = window.__fb.ft; if (!f || !list.length) return;
    try {
      const init = Object.assign({}, f.init, { method: 'POST', body: JSON.stringify(list) });
      const r = await of(f.url, init); send('px', await r.text());
    } catch(e) {}
  };
  window.__fbBalances = async function(){
    const b = window.__fb.bal; if (!b) return;
    try { const r = await of(b.url, b.init); send('bal', await r.text()); } catch(e) {}
  };
})();
"""

let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

// MARK: - App


// MARK: - Alert (variant C2): one-line macOS-style banner, colour bag, no icon background

let alertUpLight = NSColor(srgbRed: 0x1F / 255.0, green: 0x7F / 255.0, blue: 0xD1 / 255.0, alpha: 1)
let alertDnLight = NSColor(srgbRed: 0xD6 / 255.0, green: 0x33 / 255.0, blue: 0x7F / 255.0, alpha: 1)

struct AlertView: View {
    let up: Bool
    let dark: Bool
    let pctText: String
    let usdText: String
    var tint: NSColor { up ? upColor : downColor }
    var body: some View {
        HStack(spacing: 10) {
            TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { ctx in
                Image(nsImage: drawBag(level: up ? 2 : -2, asleep: false, t: ctx.date.timeIntervalSinceReferenceDate,
                                       size: 32, body: tint, template: false, menuBar: true))
            }
            .frame(width: 32, height: 32)
            (Text(up ? "Bags up " : "Bags down ").foregroundColor(Color(white: 0.96))
             + Text(pctText).fontWeight(.bold).foregroundColor(Color(nsColor: tint))
             + Text("  " + usdText).foregroundColor(dimText))
                .font(.system(size: 14))
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 12)
            Text("now").font(.system(size: 12)).foregroundColor(Color(red: 138 / 255, green: 138 / 255, blue: 149 / 255))
        }
        .padding(.leading, 10).padding(.trailing, 16)
        .frame(width: 340, height: 52)
    }
}

final class StripWindow: NSPanel {
    override var canBecomeKey: Bool { true }
}
final class FirstMouseHost<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
// Replaces NSPopover. A fixed-size, fully transparent window under the icon; only the panel itself is drawn,
// so expanding a coin animates inside SwiftUI without ever resizing a window (that was the jerk).
final class PopState: ObservableObject { @Published var align: Alignment = .top }
struct PopRoot: View {
    @ObservedObject var st: PopState
    let inner: AnyView
    let size: CGSize
    var body: some View {
        inner
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(fomoLine, lineWidth: 1))
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(fomoNavy)
                .shadow(color: .black.opacity(0.45), radius: 16, x: 0, y: 8))
            .padding(.horizontal, 18).padding(.top, 4)
            .frame(width: size.width, height: size.height, alignment: st.align)
            .coordinateSpace(name: "pop")
            .onPreferenceChange(ChipFrames.self) { f in chipRects = f; cardHost?.follow() }
    }
}
final class StripPop {
    var make: () -> AnyView = { AnyView(EmptyView()) }
    var onOpen: () -> Void = {}
    var store: Store!
    private var selSub: AnyCancellable?
    let st = PopState()
    private var built = false
    private var win: StripWindow?
    private var monitor: Any?
    private var gen = 0
    private var closing = false
    var isShown: Bool { (win?.isVisible ?? false) && !closing }
    func show(relativeTo r: NSRect, of v: NSView, preferredEdge: NSRectEdge) {
        guard let bw = v.window else { return }
        var icon = bw.convertToScreen(v.convert(r, to: nil))
        let mouse = NSEvent.mouseLocation
        let scr = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? bw.screen ?? NSScreen.main ?? NSScreen.screens[0]
        // full-screen apps hide the menu bar: the icon then has no real place on this screen,
        // so pin the panel to the top-right corner instead of letting it fall to the left
        let iconOK = scr.frame.contains(NSPoint(x: icon.midX, y: icon.midY)) && icon.minY > scr.frame.maxY - 60
        if !iconOK { icon = NSRect(x: scr.frame.maxX - 40, y: scr.frame.maxY - 2, width: 1, height: 1) }
        let W: CGFloat = 1200, H: CGFloat = 300
        var x = icon.midX - W / 2
        var align: Alignment = .top
        if x + W > scr.frame.maxX - 6 { x = scr.frame.maxX - 6 - W; align = .topTrailing }
        if x < scr.frame.minX + 6 { x = scr.frame.minX + 6; align = .topLeading }
        let w = win ?? {
            let p = StripWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
            p.level = .popUpMenu; p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
            p.appearance = NSAppearance(named: .darkAqua)
            return p
        }()
        win = w; gen += 1; closing = false
        st.align = align
        if !built {
            let hv = FirstMouseHost(rootView: PopRoot(st: st, inner: make(), size: CGSize(width: W, height: H)))
            hv.wantsLayer = true
            w.contentView = hv
            cardHost = CardHost(store: store, parent: hv)
            selSub = sel.$id.dropFirst().removeDuplicates().sink { id in DispatchQueue.main.async { cardHost?.set(id) } }
            built = true
        }
        onOpen()
        w.setFrame(NSRect(x: x, y: icon.minY - 4 - H, width: W, height: H), display: true)
        w.alphaValue = 0
        w.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { c in c.duration = 0.14; w.animator().alphaValue = 1 }
        if monitor == nil {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in self?.performClose(nil) }
        }
    }
    func performClose(_ sender: Any?) {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        guard let w = win, w.isVisible, !closing else { return }
        closing = true
        let g = gen
        NSAnimationContext.runAnimationGroup({ c in c.duration = 0.12; w.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in
                                                 guard let self = self, self.gen == g else { return }
                                                 w.orderOut(nil); self.closing = false })
    }
}

final class AlertPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    var popupWindows: [NSWindow] = []
    let store = Store()
    var statusItem: NSStatusItem!
    let popover = StripPop()
    var hiddenWindow: NSWindow!
    var webView: WKWebView!
    var loginWindow: NSWindow?
    var timers: [Timer] = []
    var lastData = Date.distantPast
    var lastLoad = Date.distantPast

    var holdings: [String: Holding] = [:]
    var perps: [Pos] = []
    var perpValue = 0.0, perpDelta = 0.0, perpEquity = 0.0
    var cash = 0.0
    var history: [(Date, Double)] = []
    var lastAmounts: [String: Double] = [:]
    var loggedShapes = false

    // your fomo username, asked once on first launch (right-click > Change username)
    var askedHandle = false
    var handle: String { UserDefaults.standard.string(forKey: "handle") ?? "" }

    @discardableResult
    func askHandle() -> Bool {
        let a = NSAlert()
        a.messageText = "Your fomo username"
        a.informativeText = "The name from fomo.family/profile/<username>"
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        f.stringValue = handle
        a.accessoryView = f
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return false }
        let v = f.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "@", with: "")
        let ok = !v.isEmpty && v.count <= 40 && v.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-") }
        if ok { UserDefaults.standard.set(v, forKey: "handle") }
        return ok
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let b = statusItem.button {
            b.target = self
            b.action = #selector(togglePopover(_:))
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
            b.toolTip = "yoko"
        }

        popover.make = { [unowned self] in AnyView(PanelView(
            store: self.store,
            onLogin: { [weak self] in self?.openLogin() },
            onOpen: { NSWorkspace.shared.open(URL(string: "https://fomo.family")!) },
            onOpenCoin: { p in openCoinAction(p) },
            onQuit: { NSApp.terminate(nil) })) }
        openCoinAction = { p in
                let addr = p.address.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                if let slug = chainSlug[p.network], p.perpLabel == nil, !addr.isEmpty,
                   let u = URL(string: "https://fomo.family/tokens/\(slug)/\(addr)") {
                    NSWorkspace.shared.open(u)
                } else {
                    NSWorkspace.shared.open(URL(string: "https://fomo.family")!)
                }
        }
        popover.store = store
        popover.onOpen = { [unowned self] in cardHost?.hideNow(); self.store.openTick += 1 }

        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: captureJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // the fomo page runs hidden: slow its drawing down to 2 fps and switch off css animations,
        // data still comes through the network hooks, so nothing is lost
        ucc.addUserScript(WKUserScript(source: """
        (function(){
          window.requestAnimationFrame = function(cb){ return setTimeout(function(){ cb(performance.now()); }, 500); };
          window.cancelAnimationFrame = function(id){ clearTimeout(id); };
          document.addEventListener('DOMContentLoaded', function(){
            var s = document.createElement('style');
            s.textContent = '*,*::before,*::after{animation:none!important;transition:none!important}video{display:none!important}';
            document.head.appendChild(s);
          });
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(self, name: "bal")
        ucc.add(self, name: "px")
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.userContentController = ucc
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: cfg)
        webView.customUserAgent = safariUA
        webView.navigationDelegate = self
        webView.uiDelegate = self
        if #available(macOS 13.3, *) { webView.isInspectable = false }
        hiddenWindow = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1280, height: 800),
                                styleMask: [.borderless], backing: .buffered, defer: false)
        hiddenWindow.contentView = webView
        hiddenWindow.alphaValue = 0
        hiddenWindow.ignoresMouseEvents = true
        hiddenWindow.orderFrontRegardless()

        loadProfile()
        perf.start()

        // menu bar animation, 12 fps (was 20, lighter on the CPU)
        // icon animation also runs while menus / the popover are tracking the mouse (common modes), so it never stutters
        let iconTimer = Timer(timeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in self?.drawIcon() }
        iconTimer.tolerance = 0.004
        RunLoop.main.add(iconTimer, forMode: .common)
        timers.append(iconTimer)
        // live prices every 4 s, amounts every 30 s
        timers.append(Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.askPrices() })
        timers.append(Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in if !(self?.perpItems.isEmpty ?? true) { self?.askMids() } })
        timers.append(Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.webView.evaluateJavaScript("window.__fbBalances && window.__fbBalances(); 0", completionHandler: nil)
        })
        // safety: reload the page if nothing arrived for 2 minutes, or every 20 minutes
        timers.append(Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if Date().timeIntervalSince(self.lastData) > 120 || Date().timeIntervalSince(self.lastLoad) > 1200 { self.loadProfile() }
        })
        for t in timers where t !== iconTimer { RunLoop.main.add(t, forMode: .common) }
    }

    func loadProfile() {
        lastLoad = Date()
        if handle.isEmpty {
            if askedHandle { return }
            askedHandle = true
            if !askHandle() { store.needsLogin = true; return }
        }
        guard let pu = URL(string: "https://fomo.family/profile/\(handle)") else { store.needsLogin = true; return }
        webView.load(URLRequest(url: pu))
        DispatchQueue.main.asyncAfter(deadline: .now() + 40) { [weak self] in
            guard let self = self else { return }
            if self.lastData < self.lastLoad && self.holdings.isEmpty {
                self.store.needsLogin = true
                self.store.asleep = true
            }
        }
    }

    func askPrices() {
        let list = holdings.values.map { $0.key }
        guard !list.isEmpty, let data = try? JSONSerialization.data(withJSONObject: list),
              let s = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__fbPrices && window.__fbPrices(\(s)); 0", completionHandler: nil)
    }

    // MARK: web view plumbing

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        print("yoko: load failed:", error.localizedDescription)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        print("yoko: load failed:", error.localizedDescription)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        print("yoko: page loaded")
    }

    // The hidden page that feeds the bar may only ever be fomo.family (sign-in happens in its own visible window).
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if webView === self.webView, navigationAction.targetFrame?.isMainFrame ?? true {
            let host = navigationAction.request.url?.host ?? ""
            let ok = host == "fomo.family" || host.hasSuffix(".fomo.family") || navigationAction.request.url?.scheme == "about"
            if !ok { print("yoko: blocked hidden page leaving fomo.family:", host); decisionHandler(.cancel); return }
        }
        decisionHandler(.allow)
    }

    // Google sign-in opens a popup and talks back to the opener.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let pv = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 720), configuration: configuration)
        pv.customUserAgent = safariUA
        pv.uiDelegate = self
        pv.navigationDelegate = self
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 720),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "yoko · sign in"
        w.contentView = pv
        w.isReleasedWhenClosed = false
        w.center()
        popupWindows.append(w)
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return pv
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let i = popupWindows.firstIndex(where: { $0.contentView === webView }) {
            popupWindows[i].close()
            popupWindows.remove(at: i)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        print("yoko: web process crashed, reloading")
        loadProfile()
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        perf.measure("msg." + message.name) { handleMessage(message) }
    }
    func handleMessage(_ message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        guard origin.protocol == "https", origin.host == "fomo.family" || origin.host.hasSuffix(".fomo.family") else { return }
        guard let text = message.body as? String,
              let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if message.name == "bal" { parseBalances(root) } else { parsePrices(root) }
    }

    // MARK: data

    func parseBalances(_ root: [String: Any]) {
        guard let ro = root["responseObject"] as? [String: Any],
              let bals = ro["balances"] as? [[String: Any]] else { return }
        var next: [String: Holding] = [:]
        var cashSum = 0.0
        for b in bals {
            let bal = b["balance"] as? [String: Any] ?? [:]
            let tfr = b["tokenFilterResult"] as? [String: Any] ?? [:]
            let tok = tfr["token"] as? [String: Any] ?? [:]
            let info = tok["info"] as? [String: Any] ?? [:]
            let ut = b["userToken"] as? [String: Any] ?? [:]
            if !loggedUT && !ut.isEmpty { loggedUT = true; print("yoko: userToken keys", ut.keys.sorted()) }
            let sym = (tok["symbol"] as? String) ?? "?"
            let amount = num(bal["shiftedBalance"])
            let price = num(tfr["priceUSD"])
            if stableSymbols.contains(sym.uppercased()) { cashSum += amount * (price > 0 ? price : 1); continue }   // cash counts in total, no own chip
            if amount * price < 0.5 { continue }
            let addr = (tok["address"] as? String) ?? sym
            let net = Int(num(tok["networkId"]))
            let key = addr + ":" + String(net)
            next[key] = Holding(key: key, address: addr, network: net, symbol: sym, amount: amount,
                                price: holdings[key]?.price ?? price, change24: num(tfr["change24"]),
                                avgEntry: num(ut["averageEntryPriceUsd"]),
                                imageURL: URL(string: ((info["imageSmallUrl"] as? String) ?? (info["imageThumbUrl"] as? String) ?? (info["imageLargeUrl"] as? String)) ?? ""))
        }
        // a trade changed the amounts: start the 15-minute window again
        let amounts = next.mapValues { $0.amount }
        if !lastAmounts.isEmpty && amounts.keys.sorted() != lastAmounts.keys.sorted()
            || amounts.contains(where: { k, v in abs(v - (lastAmounts[k] ?? v)) > v * 0.001 }) {
            history.removeAll()
        }
        lastAmounts = amounts
        holdings = next
        cash = cashSum
        parsePerps(ro)
        DispatchQueue.main.async { if self.store.needsLogin { self.store.needsLogin = false }; self.recompute() }
        if loginWindow != nil { DispatchQueue.main.async { self.loginWindow?.close() } }
    }

    // Perps come from Hyperliquid inside the same answer. fomo does not always use the
    // Hyperliquid field names, so every number is looked up by several names, and what is
    // missing is computed from size, entry and the live Hyperliquid mid price.
    var perpItems: [[String: Any]] = []
    var loggedUT = false
    var hlMids: [String: Double] = [:]
    var hlPrev: [String: Double] = [:]   // price 24h ago, for the 24h change
    var perpFree = 0.0                   // free USDC in the perp account
    var loggedFree = false
    var loggedPerpItem = false

    func parsePerps(_ ro: [String: Any]) {
        let hl = ro["hyperliquidPerps"]
        if !loggedShapes {
            loggedShapes = true
            if let h = hl as? [String: Any] { print("yoko: perps keys", h.keys.sorted()) }
            else if let h = hl as? [Any] { print("yoko: perps array", h.count) }
            else { print("yoko: no perps block") }
        }
        var list: [[String: Any]] = []
        var free = 0.0
        if let h = hl as? [String: Any] {
            free = max(num(h["withdrawable"]), num(h["availableUsdc"]))
            if !loggedFree {
                loggedFree = true
                print("yoko: perps account found")
            }
            if let ap = h["assetPositions"] as? [[String: Any]] { list = ap }
            else if let cs = h["clearinghouseState"] as? [String: Any], let ap = cs["assetPositions"] as? [[String: Any]] {
                list = ap
            }
            else if let ps = h["positions"] as? [[String: Any]] { list = ps }
        } else if let h = hl as? [[String: Any]] { list = h }
        if !loggedPerpItem, let first = list.first {
            loggedPerpItem = true
            print("yoko: perp item keys", flat(first).keys.sorted())
        }
        DispatchQueue.main.async {
            self.perpFree = free
            self.perpItems = list
            self.buildPerps()
            if !list.isEmpty { self.askMids() }
        }
    }

    // every number in a dict and its nested dicts, keyed by lowercased name
    func flat(_ d: [String: Any], _ into: inout [String: Any]) {
        for (k, v) in d {
            if let n = v as? [String: Any] { flat(n, &into) }
            else if into[k.lowercased()] == nil { into[k.lowercased()] = v }
        }
    }
    func flat(_ d: [String: Any]) -> [String: Any] { var o: [String: Any] = [:]; flat(d, &o); return o }
    func pick(_ f: [String: Any], _ names: [String]) -> Double {
        for n in names { let v = num(f[n.lowercased()]); if v != 0 { return v } }
        return 0
    }

    func buildPerps() {
        var out: [Pos] = []
        var value = 0.0, d = 0.0, eq = 0.0
        for item in perpItems {
            let f = flat(item)
            let coin = (f["coin"] as? String) ?? (f["symbol"] as? String) ?? (f["asset"] as? String) ?? (f["ticker"] as? String) ?? "?"
            var szi = pick(f, ["szi", "size", "sz", "positionSize", "amount", "quantity"])
            let side = ((f["side"] as? String) ?? (f["direction"] as? String) ?? "").lowercased()
            if side.hasPrefix("s") && szi > 0 { szi = -szi }
            if szi == 0 { continue }
            let p = (item["position"] as? [String: Any]) ?? item
            let levRaw = (p["leverage"] as? [String: Any]).map { num($0["value"]) } ?? num(p["leverage"])
            let lev = max(1, levRaw != 0 ? levRaw : pick(f, ["leverageValue", "lev"]))
            let entry = pick(f, ["entryPriceUsd", "remainingAvgEntryPrice", "entryPx", "entryPrice", "avgEntryPrice", "averageEntryPrice", "averageEntryPriceUsd", "avgEntry", "entry"])
            var mark = hlMids[coin] ?? 0
            if mark == 0 { mark = pick(f, ["markPriceUsd", "markPx", "markPrice", "midPx", "oraclePx", "price", "priceUsd", "currentPrice"]) }
            var pv = abs(pick(f, ["positionValue", "positionValueUsd", "notional", "notionalUsd", "notionalValue", "sizeUsd", "valueUsd"]))
            if mark > 0 { pv = abs(szi) * mark } else if pv == 0 && entry > 0 { pv = abs(szi) * entry }
            var upnl = pick(f, ["unrealizedPnlUsd", "unrealizedPnl", "unrealizedPnlUsd", "upnl", "pnl", "pnlUsd", "unrealizedProfit"])
            if mark > 0 && entry > 0 { upnl = (mark - entry) * szi }
            var margin = pick(f, ["marginUsedUsd", "marginUsed", "margin", "marginUsd", "initialMargin", "collateral"])
            if entry > 0 { margin = abs(szi) * entry / lev }
            else if margin == 0 { margin = pv / lev }
            let roe = margin > 0 ? upnl / margin : pick(f, ["returnOnEquity", "roe"])
            let shown = margin + upnl
            out.append(Pos(id: "perp:" + coin, address: coin, network: -1, symbol: coin, value: pv,
                           change24: roe, pnl: nil,
                           imageURL: URL(string: "https://app.hyperliquid.xyz/coins/\(coin).svg"),
                           perpLabel: (szi > 0 ? "LONG" : "SHORT") + " \(Int(lev.rounded()))x", margin: shown, pnlUsd: upnl))
            let prev = hlPrev[coin] ?? 0
            let ch24 = (mark > 0 && prev > 0) ? (mark - prev) * szi : upnl
            value += shown; d += ch24; eq += shown
        }
        perps = out; perpValue = value; perpDelta = d
        perpEquity = eq + perpFree
    }

    // live mid prices for perps, public Hyperliquid endpoint, no login
    func askMids() {
        var req = URLRequest(url: URL(string: "https://api.hyperliquid.xyz/info")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // mark price, the same price Hyperliquid (and fomo) use for pnl, not the mid
        req.httpBody = #"{"type":"metaAndAssetCtxs"}"#.data(using: .utf8)
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self, let data, let arr = try? JSONSerialization.jsonObject(with: data) as? [Any], arr.count >= 2,
                  let meta = arr[0] as? [String: Any], let uni = meta["universe"] as? [[String: Any]],
                  let ctxs = arr[1] as? [[String: Any]] else { return }
            var mids: [String: Double] = [:], prevs: [String: Double] = [:]
            for (i, u) in uni.enumerated() where i < ctxs.count {
                if let name = u["name"] as? String { mids[name] = num(ctxs[i]["markPx"]); prevs[name] = num(ctxs[i]["prevDayPx"]) }
            }
            DispatchQueue.main.async { self.hlMids = mids; self.hlPrev = prevs; self.buildPerps(); self.recompute() }
        }.resume()
    }

    func parsePrices(_ root: [String: Any]) {
        guard let arr = root["responseObject"] as? [[String: Any]] else { return }
        var changed = false
        for r in arr {
            let tok = r["token"] as? [String: Any] ?? [:]
            let key = ((tok["address"] as? String) ?? "") + ":" + String(Int(num(tok["networkId"])))
            guard var h = holdings[key] else { continue }
            let p = num(r["priceUSD"])
            if p > 0 && p != h.price { h.price = p; changed = true }
            let c = num(r["change24"]); if c != 0 { h.change24 = c }
            holdings[key] = h
        }
        _ = changed
        DispatchQueue.main.async { self.recompute() }
    }

    func recompute() { perf.measure("recompute") { recomputeNow() } }
    func recomputeNow() {
        lastData = Date()
        var total = 0.0, d24 = 0.0
        var ps: [Pos] = []
        for h in holdings.values {
            let v = h.amount * h.price
            total += v
            if 1 + h.change24 > 0.01 { d24 += v - v / (1 + h.change24) }
            if v >= 5 {
                var pos = Pos(id: h.key, address: h.address, network: h.network, symbol: h.symbol, value: v,
                              change24: h.change24, pnl: h.avgEntry > 0 ? h.price / h.avgEntry - 1 : nil,
                              imageURL: h.imageURL, perpLabel: nil)
                if h.avgEntry > 0 { pos.pnlUsd = h.amount * (h.price - h.avgEntry) }
                ps.append(pos)
                if let u = h.imageURL { prefetchIcon(u) }
            }
        }
        let spot = total
        d24 += perpDelta
        let shownTotal = cash + spot + perpEquity
        ps += perps
        ps.sort { $0.value > $1.value }

        // mood: how the positions moved over the last 15 minutes
        let now = Date()
        let tracked = spot + perpEquity
        history.append((now, tracked))
        history.removeAll { now.timeIntervalSince($0.0) > 15 * 60 }
        var move = 0.0
        if let first = history.first, first.1 > 1 { move = tracked / first.1 - 1 }
        var lvl = 0
        if move >= 0.05 { lvl = 3 } else if move >= 0.015 { lvl = 2 } else if move >= 0.003 { lvl = 1 }
        else if move <= -0.05 { lvl = -3 } else if move <= -0.015 { lvl = -2 } else if move <= -0.003 { lvl = -1 }

        // wait for the live perp price before the first show, so numbers never jump on start
        if !published && !perpItems.isEmpty && hlMids.isEmpty && now.timeIntervalSince(startedAt) < 6 { return }
        let first = !published
        published = true
        // numbers animate by themselves (Count); the rows only animate when a coin comes or goes,
        // so the cells never stretch and shake on every price tick
        let idsChanged = ps.map { $0.id } != store.positions.map { $0.id }
        var tr = Transaction(animation: nil)
        tr.disablesAnimations = true
        withTransaction(tr) {
            if store.total != shownTotal { store.total = shownTotal }
            if store.delta24 != d24 { store.delta24 = d24 }
            store.updated = now
            store.move15 = move
            if store.asleep != (shownTotal <= 0) { store.asleep = shownTotal <= 0 }
            if (!idsChanged || first) && !samePositions(ps, store.positions) { store.positions = ps }
        }
        if idsChanged && !first { withAnimation(.easeOut(duration: 0.35)) { store.positions = ps } }
        if store.level != lvl { withAnimation(.easeOut(duration: 0.5)) { store.level = lvl }; if !first { hop() } }
        checkAlert(total: shownTotal, d24: d24)
    }
    var published = false
    let startedAt = Date()
    func samePositions(_ a: [Pos], _ b: [Pos]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) where x.id != y.id || x.value != y.value || x.change24 != y.change24 || x.pnl != y.pnl || x.pnlUsd != y.pnlUsd || x.margin != y.margin { return false }
        return true
    }

    // MARK: alerts: day move crosses ±12%, re-arms after it falls back under 8%, at most once an hour per side
    var alertWin: AlertPanel?
    var alertHide: DispatchWorkItem?

    func checkAlert(total: Double, d24: Double) {
        let base = total - d24
        guard base > 1 else { return }
        let p = d24 / base
        let d = UserDefaults.standard, now = Date().timeIntervalSince1970
        if p < 0.08 && d.object(forKey: "alertArmUp") as? Bool == false { d.set(true, forKey: "alertArmUp") }
        if p > -0.08 && d.object(forKey: "alertArmDn") as? Bool == false { d.set(true, forKey: "alertArmDn") }
        let armUp = d.object(forKey: "alertArmUp") as? Bool ?? true
        let armDn = d.object(forKey: "alertArmDn") as? Bool ?? true
        if p >= 0.12 && armUp && now - d.double(forKey: "alertUpAt") > 3600 {
            d.set(false, forKey: "alertArmUp"); d.set(now, forKey: "alertUpAt")
            showAlert(up: true, p: p, usd: d24)
        } else if p <= -0.12 && armDn && now - d.double(forKey: "alertDnAt") > 3600 {
            d.set(false, forKey: "alertArmDn"); d.set(now, forKey: "alertDnAt")
            showAlert(up: false, p: p, usd: d24)
        }
    }

    func showAlert(up: Bool, p: Double, usd: Double) {
        alertHide?.cancel()
        alertWin?.orderOut(nil)
        let pctText = (up ? "+" : "−") + String(format: "%.1f", abs(p * 100)) + "%"
        let usdText = (usd >= 0 ? "+" : "−") + money(abs(usd))
                let host = NSHostingView(rootView: AlertView(up: up, dark: true, pctText: pctText, usdText: usdText))
        if #available(macOS 13.0, *) { host.sizingOptions = [] }
        let size = NSSize(width: 340, height: 52)

        // dark frosted glass: blur of what's behind + our navy tint on top
        let fx = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.appearance = NSAppearance(named: .darkAqua)
        fx.maskImage = NSImage(size: size, flipped: false) { r in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: r, xRadius: 18, yRadius: 18).fill()
            return true
        }
        let tintV = NSView(frame: fx.bounds)
        tintV.autoresizingMask = [.width, .height]
        tintV.wantsLayer = true
        tintV.layer?.backgroundColor = NSColor(srgbRed: 22 / 255.0, green: 21 / 255.0, blue: 32 / 255.0, alpha: 0.55).cgColor
        tintV.layer?.cornerRadius = 18
        tintV.layer?.borderWidth = 0.5
        tintV.layer?.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
        fx.addSubview(tintV)
        host.frame = fx.bounds
        host.autoresizingMask = [.width, .height]
        fx.addSubview(host)
        host.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(alertClicked)))

        let w = AlertPanel(contentRect: NSRect(origin: .zero, size: size),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        w.level = .statusBar
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        w.contentView = fx
        w.appearance = NSAppearance(named: .darkAqua)
        w.setContentSize(size)
        let scr = statusItem.button?.window?.screen ?? NSScreen.main ?? NSScreen.screens[0]
        let sf = scr.frame, vf = scr.visibleFrame
        let endRect = NSRect(x: sf.maxX - size.width - 14, y: vf.maxY - size.height - 12,
                             width: size.width, height: size.height)
        w.setFrame(endRect.offsetBy(dx: 30, dy: 0), display: false)
        w.alphaValue = 0
        w.orderFrontRegardless()
        alertWin = w
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.35
            c.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            w.animator().setFrame(endRect, display: true)
            w.animator().alphaValue = 1
        }, completionHandler: {
            if w.frame != endRect { w.setFrame(endRect, display: true) }
            w.alphaValue = 1
        })
        let hide = DispatchWorkItem { [weak self] in self?.hideAlert() }
        alertHide = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: hide)
    }

    func hideAlert() {
        guard let w = alertWin else { return }
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.3
            w.animator().setFrame(w.frame.offsetBy(dx: 24, dy: 0), display: true)
            w.animator().alphaValue = 0
        }, completionHandler: { w.orderOut(nil) })
        if alertWin === w { alertWin = nil }
    }

    @objc func alertClicked() {
        alertHide?.cancel()
        hideAlert()
        if !popover.isShown, let b = statusItem.button {
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        }
    }

    // writes the current positions + their coin pictures next to the source, for the demo video
    @objc func menuPerf() {
        perf.on.toggle(); UserDefaults.standard.set(perf.on, forKey: "perfLog")
        perf.mark(perf.on ? "perf log started" : "perf log stopped"); perf.flush()
    }
    @objc func menuWebPause() {
        if hiddenWindow.isVisible { hiddenWindow.orderOut(nil); perf.mark("fomo page PAUSED (window ordered out)") }
        else { hiddenWindow.orderFrontRegardless(); perf.mark("fomo page resumed") }
    }

    @objc func menuSnapshot() {
        let fm = FileManager.default
        let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".yoko/snapshot")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var rows: [[String: Any]] = []
        for (i, p) in store.positions.enumerated() {
            var r: [String: Any] = ["symbol": p.symbol, "value": p.value, "change24": p.change24, "network": p.network]
            if let v = p.pnl { r["pnl"] = v }
            if let v = p.perpLabel { r["perp"] = v }
            if let v = p.margin { r["margin"] = v }
            if let v = p.pnlUsd { r["pnlUsd"] = v }
            if let u = p.imageURL {
                let f = iconFile(u)
                let name = "icon_\(i).img"
                try? fm.removeItem(at: dir.appendingPathComponent(name))
                if (try? fm.copyItem(at: f, to: dir.appendingPathComponent(name))) != nil { r["icon"] = name }
            }
            rows.append(r)
        }
        let out: [String: Any] = ["total": store.total, "delta24": store.delta24, "level": store.level, "positions": rows,
                                  "savedAt": ISO8601DateFormatter().string(from: Date())]
        if let d = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: dir.appendingPathComponent("positions.json"))
        }
        hop()
    }

    @objc func menuTestUp() { showAlert(up: true, p: 0.126, usd: 263.9) }
    @objc func menuTestDown() { showAlert(up: false, p: -0.131, usd: -274.6) }

    // MARK: menu bar icon

    func drawIcon() {
        perf.measure("icon") { drawIconNow() }
        if let v = panelBagView, v.window?.isVisible == true, !animating() { perf.measure("panelBag") { v.render() } }
    }
    func drawIconNow() {
        guard let b = statusItem?.button, !animating() else { return }
        let t = Date().timeIntervalSinceReferenceDate
        if let w = b.window { updateLook(from: NSPoint(x: w.frame.midX, y: w.frame.midY)) }
        let pressed = pressGlow(t) > 0.01
        let calm = (store.asleep || store.level == 0) && !pressed
        let target = bodyColor(level: store.level, asleep: store.asleep)
        liveBody = mix(liveBody ?? target, target, 0.065)
        let img = drawBag(level: store.level, asleep: store.asleep, t: t, size: 24,
                          body: calm ? .black : (liveBody ?? bodyColor(level: store.level, asleep: false)),
                          template: calm, menuBar: true)
        b.image = img
    }

    func hop() {
        // hop inside the icon itself, so it never leaves the menu bar
        helloAt = Date().timeIntervalSinceReferenceDate
    }

    @objc func togglePopover(_ sender: Any?) {
        guard let b = statusItem.button else { return }
        if let e = NSApp.currentEvent, e.type == .rightMouseUp || e.modifierFlags.contains(.control) {
            popover.performClose(nil)
            let m = NSMenu()
            m.addItem(withTitle: "Open fomo", action: #selector(menuOpen), keyEquivalent: "").target = self
            m.addItem(withTitle: "Log in", action: #selector(menuLogin), keyEquivalent: "").target = self
            m.addItem(withTitle: "Change username", action: #selector(menuHandle), keyEquivalent: "").target = self
            m.addItem(.separator())
            m.addItem(withTitle: "Log out", action: #selector(menuLogout), keyEquivalent: "").target = self
            m.addItem(withTitle: "Quit", action: #selector(menuQuit), keyEquivalent: "q").target = self
            if NSEvent.modifierFlags.contains(.option) {
                m.addItem(.separator())
                m.addItem(withTitle: "Test alert: up", action: #selector(menuTestUp), keyEquivalent: "").target = self
                m.addItem(withTitle: "Test alert: down", action: #selector(menuTestDown), keyEquivalent: "").target = self
                m.addItem(withTitle: "Save snapshot for video", action: #selector(menuSnapshot), keyEquivalent: "").target = self
                m.addItem(withTitle: perf.on ? "Perf log: on (stop)" : "Perf log: off (start)", action: #selector(menuPerf), keyEquivalent: "").target = self
                m.addItem(withTitle: hiddenWindow.isVisible ? "Perf test: pause fomo page" : "Perf test: resume fomo page", action: #selector(menuWebPause), keyEquivalent: "").target = self
            }
            statusItem.menu = m
            b.performClick(nil)
            statusItem.menu = nil
            return
        }
        pressAt = Date().timeIntervalSinceReferenceDate
        if popover.isShown {
            popover.performClose(sender)
        } else {
            helloAt = Date().timeIntervalSinceReferenceDate + 0.15
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        }
    }

    @objc func menuOpen() { NSWorkspace.shared.open(URL(string: "https://fomo.family")!) }
    @objc func menuLogin() { openLogin() }
    @objc func menuHandle() { if askHandle() { holdings.removeAll(); store.positions = []; loadProfile() } }
    @objc func menuQuit() { NSApp.terminate(nil) }
    @objc func menuLogout() {
        let ds = WKWebsiteDataStore.default()
        ds.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { recs in
            let mine = recs.filter { $0.displayName.contains("fomo") || $0.displayName.contains("privy") || $0.displayName.contains("google") }
            ds.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: mine) { [weak self] in
                guard let self = self else { return }
                self.holdings.removeAll()
                self.store.positions = []
                self.store.total = 0
                self.store.needsLogin = true
                self.store.asleep = true
                self.loadProfile()
            }
        }
    }

    func openLogin() {
        popover.performClose(nil)
        if let w = loginWindow { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 780), configuration: cfg)
        wv.customUserAgent = safariUA
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.load(URLRequest(url: (handle.isEmpty ? nil : URL(string: "https://fomo.family/profile/\(handle)")) ?? URL(string: "https://fomo.family")!))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 780),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "yoko · log in to fomo (close this window when done)"
        w.contentView = wv
        w.center()
        w.delegate = self
        w.isReleasedWhenClosed = false
        loginWindow = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ n: Notification) {
        if (n.object as? NSWindow) === loginWindow {
            loginWindow = nil
            loadProfile()
        }
    }
}

setvbuf(stdout, nil, _IOLBF, 0)
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
