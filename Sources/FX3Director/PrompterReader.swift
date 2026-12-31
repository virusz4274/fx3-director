import SwiftUI

/// Map word positions to the actual lines of this window. Reflow on resize, never on a timer.
@MainActor final class PrompterLines: ObservableObject {
    private var id = ""
    private var width = 0.0
    private var size = 0.0
    private(set) var lines: [String] = []
    private(set) var positions: [Int] = []

    func arrange(_ frame: PrompterFrame, width: Double, size: Double) -> Int {
        if id != frame.id || self.width != width || self.size != size {
            self.width = width
            self.size = size
            id = frame.id
            lines = []
            positions = []
            let style = [NSAttributedString.Key.font: NSFont.systemFont(ofSize: size, weight: .medium)]
            let gap = (" " as NSString).size(withAttributes: style).width
            var used = 0.0
            var line = ""
            for word in frame.words {
                let advance = (word as NSString).size(withAttributes: style).width
                if !line.isEmpty, used + gap + advance > width {
                    lines.append(line)
                    line = ""
                    used = 0
                }
                positions.append(lines.count)
                if !line.isEmpty { line += " "; used += gap }
                line += word
                used += advance
            }
            if !line.isEmpty { lines.append(line) }
        }
        let index = frame.guideIndex ?? frame.index
        return positions.indices.contains(index) ? positions[index] : 0
    }
}

struct PrompterReader: View {
    let frame: PrompterFrame
    let overlay: Bool
    @StateObject private var wrap = PrompterLines()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    private let accent = Color(red: 0.53, green: 0.81, blue: 1)

    var body: some View {
        GeometryReader { geometry in
            let area = geometry.size
            let size = max(1, min(frame.size, area.height / (overlay ? 3.1 : 4.0)))
            let width = max(40, min(area.width - 68, size * 22))
            let row = size * 1.35
            ZStack {
                if frame.kind == "silent" {
                    if !overlay {
                        Text("No lines for this shot")
                            .font(.system(size: size * 0.68, weight: .medium))
                            .foregroundStyle(.white.opacity(contrast == .increased ? 1 : 0.78))
                            .multilineTextAlignment(.center).frame(width: width)
                    }
                } else if frame.kind == "cue" {
                    // Reserve space for the return line. A talking point stays still until Next.
                    VStack(spacing: 5) {
                        Text(frame.words.joined(separator: " "))
                            .font(.system(size: size, weight: .medium))
                            .minimumScaleFactor(0.35)
                        if !frame.next.isEmpty {
                            Text(frame.next)
                                .font(.system(size: min(27, size * 0.69), weight: .medium))
                                .lineLimit(1).minimumScaleFactor(0.72)
                                .foregroundStyle(accent)
                                .layoutPriority(1)
                                .accessibilityLabel("Next passage, \(frame.next)")
                        }
                    }
                    .multilineTextAlignment(.center)
                    .frame(width: width, height: max(1, area.height - 12))
                } else if frame.kind == "pause" || frame.kind == "end" {
                    VStack(spacing: 6) {
                        Label(frame.kind == "end" ? "End of script" : "Paused",
                              systemImage: frame.kind == "end" ? "checkmark.circle" : "pause.fill")
                            .foregroundStyle(accent)
                        if !frame.next.isEmpty {
                            Text(frame.next).font(.system(size: size)).lineLimit(2).minimumScaleFactor(0.7)
                        }
                    }.font(.system(size: size * 0.68, weight: .medium))
                        .multilineTextAlignment(.center).frame(width: width)
                } else {
                    let line = wrap.arrange(frame, width: width, size: size)
                    let lines = wrap.lines
                    let y = area.height * 0.4
                    let visible = Int(ceil(area.height / row)) + 1
                    let first = max(0, line - visible)
                    let last = min(lines.count, line + visible + 1)
                    ForEach(first..<last, id: \.self) { i in
                        Text(lines[i])
                            .font(.system(size: size, weight: .medium))
                            .lineLimit(1).minimumScaleFactor(0.12)
                            .foregroundStyle(.white.opacity(i == line || contrast == .increased ? 1 : i < line ? 0.52 : 0.78))
                            .frame(width: width, height: row)
                            .position(x: area.width / 2, y: y + CGFloat(i - line) * row)
                            .animation(reduceMotion ? nil : .easeOut(duration: frame.scrollDuration ?? 0.16), value: line)
                    }
                    Image(systemName: "arrowtriangle.right.fill")
                        .foregroundStyle(accent)
                        .font(.system(size: min(20, size * 0.52), weight: .bold))
                        .position(x: (area.width - width) / 2 - 15, y: y)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: area.width, height: area.height)
            .scaleEffect(x: frame.mirrored ? -1 : 1, y: 1)
            .clipped()
        }
        .foregroundStyle(.white)
    }
}

private struct WindowText: View {
    @ObservedObject var session: PrompterSession
    var body: some View {
        ZStack {
            Color.black
            if session.destination == .window, let frame = session.frame {
                PrompterReader(frame: frame, overlay: false)
                    .focusable().focusEffectDisabled()
                    .onKeyPress(.space, phases: .down) { _ in
                        if frame.paused { session.play() } else { session.pause() }
                        return .handled
                    }
                    .onKeyPress(.upArrow) { session.step(-1); return .handled }
                    .onKeyPress(.downArrow) { session.step(1); return .handled }
                    .onKeyPress(.leftArrow, phases: .down) { _ in session.previous(); return .handled }
                    .onKeyPress(.rightArrow, phases: .down) { _ in session.next(); return .handled }
            }
        }.frame(minWidth: 360, minHeight: 220)
    }
}

/// Create the reader only after Start. A restored macOS window cannot start a session.
@MainActor final class PrompterWindow: NSObject, ObservableObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var session: PrompterSession?

    func show(_ session: PrompterSession) {
        guard window == nil, session.destination == .window else { return }
        let reader = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 490),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        reader.title = "Prompter"
        reader.backgroundColor = .black
        reader.appearance = NSAppearance(named: .darkAqua)
        reader.isReleasedWhenClosed = false
        reader.isRestorable = false
        reader.collectionBehavior = [.fullScreenPrimary]
        reader.contentView = NSHostingView(rootView: WindowText(session: session))
        reader.contentMinSize = NSSize(width: 360, height: 220)
        reader.center()
        reader.delegate = self
        self.session = session
        window = reader
        reader.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.delegate = nil
        window?.close()
        window = nil
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        if session?.destination == .window { session?.end() }
    }
}
