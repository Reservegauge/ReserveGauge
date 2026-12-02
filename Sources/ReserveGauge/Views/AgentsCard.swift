import SwiftUI

/// Live "Agents" panel at the top of the popover: shows whether Claude Code and
/// Codex are working right now and how many agents are running. Mirrors the
/// menu-bar orb, and is driven by the same ActivityMonitor. Shown only when the
/// activity feature is on and the user hasn't hidden it.
struct AgentsCard: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var monitor: ActivityMonitor

    private static let blue = Color(red: 0x4d / 255, green: 0x9f / 255, blue: 0xff / 255)
    private static let amber = Color(red: 0xff / 255, green: 0x9f / 255, blue: 0x0a / 255)
    private static let green = Color(red: 0x34 / 255, green: 0xc7 / 255, blue: 0x59 / 255)

    // Demo mode (marketing captures) shows a representative live state so the
    // panel reads clearly: Codex running three agents, Claude just finished.
    private var demo: Bool { state.settings.demoMode }
    private var claudeState: ToolActivity { demo ? .done : monitor.claudeState }
    private var codexState: ToolActivity { demo ? .working : monitor.codexState }
    private var claudeCount: Int { demo ? 0 : monitor.claudeActive }
    private var codexCount: Int { demo ? 3 : monitor.codexActive }

    var body: some View {
        if state.settings.activityOrbEnabled && state.settings.showAgentsInApp {
            Card {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Agents")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    row("Claude Code", color: Self.blue, state: claudeState, count: claudeCount, nameOffset: 110)
                    row("Codex", color: Self.amber, state: codexState, count: codexCount, nameOffset: 74)

                }
            }
        }
    }

    @ViewBuilder
    private func row(_ name: String, color: Color, state: ToolActivity, count: Int, nameOffset: CGFloat) -> some View {
        HStack(spacing: 8) {
            indicator(color: color, state: state, count: count)
                .frame(width: 16, height: 16, alignment: .center)
            Text(name)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Text(statusText(state, count: count))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(statusColor(state))
        }
        // Hover the whole row (a reliable target); bubble sits just past the name.
        .contentShape(Rectangle())
        .quickHelp(tooltip(name, state, count: count), xOffset: nameOffset)
    }

    /// Fuller status shown as the native macOS hover tooltip.
    private func tooltip(_ name: String, _ state: ToolActivity, count: Int) -> String {
        switch state {
        case .working: return count > 1 ? "\(name): \(count) agents running now" : "\(name): 1 agent running now"
        case .done:    return "\(name): last run finished"
        case .idle:    return "\(name): idle, nothing running"
        }
    }

    @ViewBuilder
    private func indicator(color: Color, state: ToolActivity, count: Int) -> some View {
        switch state {
        case .working:
            // Matches the menu-bar orb: a coloured spinning arc with the active
            // agent count centred inside (white on a coloured disc) when 2+.
            ZStack {
                SpinningArc(color: color)
                if count > 1 {
                    // Disc radius 5 inside the radius-7 ring = 2px gap, matching the menu bar.
                    Circle().fill(color).frame(width: 10, height: 10)
                    Text("\(count)")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
        case .done:
            Circle().fill(Self.green).frame(width: 10, height: 10)
        case .idle:
            Circle().stroke(Theme.textTertiary.opacity(0.6), lineWidth: 1.5)
                .frame(width: 11, height: 11)
        }
    }

    private func statusText(_ state: ToolActivity, count: Int) -> String {
        switch state {
        case .working: return count > 1 ? "\(count) running" : "running"
        case .done:    return "finished"
        case .idle:    return "idle"
        }
    }

    private func statusColor(_ state: ToolActivity) -> Color {
        switch state {
        case .working: return Theme.textSecondary
        case .done:    return Self.green
        case .idle:    return Theme.textTertiary
        }
    }
}

/// A coloured 270-degree arc that spins, phase-locked to the menu-bar orb by
/// deriving its angle from the same wall clock (so they never drift apart). The
/// sign + 90 degree offset align the SwiftUI arc's direction and gap with the
/// AppKit menu-bar arc.
private struct SpinningArc: View {
    let color: Color

    var body: some View {
        TimelineView(.animation) { ctx in
            let p = StatusBarController.orbSpinPeriod
            let t = ctx.date.timeIntervalSinceReferenceDate
            let theta = (t.truncatingRemainder(dividingBy: p) / p) * 360
            Circle()
                .trim(from: 0, to: 0.75)
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: 14, height: 14)   // radius 7, matching the menu-bar ring
                .rotationEffect(.degrees(-theta + 90))
        }
    }
}
