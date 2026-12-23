import SwiftUI

import DictationKit

/// SwiftUI view rendered inside the non-activating overlay panel.
///
/// Presents state glyph, status text, and visual styling for recording, transcribing, success, and error states.
/// States are instantly distinguishable at a glance through distinct glyphs and accent colors.
public struct OverlayView: View {

    public let state: OverlayState
    public var onDismiss: (@Sendable () -> Void)?

    public init(state: OverlayState, onDismiss: (@Sendable () -> Void)? = nil) {
        self.state = state
        self.onDismiss = onDismiss
    }

    public var body: some View {
        if case .recording(let startedAt, let durationLimit) = state {
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                capsule(remainingText: Self.formattedRemaining(
                    startedAt: startedAt,
                    now: context.date,
                    durationLimit: durationLimit
                ))
            }
        } else if case .continuousPausing(_, let pauseStartedAt) = state {
            TimelineView(.periodic(from: pauseStartedAt, by: 0.1)) { context in
                capsule(remainingText: Self.formattedPause(since: pauseStartedAt, now: context.date))
            }
        } else {
            capsule(remainingText: nil)
        }
    }

    @ViewBuilder
    private func capsule(remainingText: String?) -> some View {
        HStack(spacing: 10) {
            stateGlyph
                .frame(width: 20, height: 20)

            stateText(remainingText: remainingText)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .truncationMode(.tail)

            if state.isError {
                Spacer(minLength: 4)
                Button {
                    onDismiss?()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay {
                    Capsule()
                        .strokeBorder(strokeColor, lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 3)
        }
        .frame(minWidth: 160, maxWidth: 360, minHeight: 40, maxHeight: 48)
    }

    @ViewBuilder
    private var stateGlyph: some View {
        switch state {
        case .idle:
            Circle()
                .fill(.secondary.opacity(0.3))
                .frame(width: 8, height: 8)
        case .recording:
            ZStack {
                Circle()
                    .fill(Color.red.opacity(0.25))
                    .frame(width: 18, height: 18)
                Circle()
                    .fill(Color.red)
                    .frame(width: 10, height: 10)
            }
        case .continuousRecording, .continuousSpeaking:
            Image(systemName: "waveform")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.orange)
        case .continuousPausing:
            Image(systemName: "timer")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.orange)
        case .continuousTranscribing:
            ProgressView()
                .controlSize(.small)
        case .continuousInserted:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.green)
        case .transcribing:
            ProgressView()
                .controlSize(.small)
        case .timeLimitReached:
            Image(systemName: "timer")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.orange)
        case .copied:
            Image(systemName: "doc.on.doc.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.green)
        case .pasteRequested:
            Image(systemName: "text.cursor")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.green)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.green)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func stateText(remainingText: String?) -> some View {
        switch state {
        case .idle:
            Text("Ready")
        case .recording:
            Text("Recording... \(remainingText ?? "")")
        case .continuousRecording:
            Text("Waiting for speech...")
        case .continuousSpeaking:
            Text("Speaking...")
        case .continuousPausing:
            Text("Silence \(remainingText ?? "")")
        case .continuousTranscribing:
            Text("Transcribing...")
        case .continuousInserted:
            Text("Inserted — keep speaking")
        case .transcribing:
            Text("Transcribing...")
        case .timeLimitReached:
            Text("Time limit reached")
        case .copied:
            Text("Copied to clipboard")
        case .pasteRequested:
            Text("Paste requested")
        case .success(let message):
            Text(message)
        case .error(let message):
            Text(message)
        }
    }

    private var strokeColor: Color {
        switch state {
        case .idle:
            return Color.white.opacity(0.15)
        case .recording:
            return Color.red.opacity(0.4)
        case .continuousRecording, .continuousSpeaking:
            return Color.orange.opacity(0.5)
        case .continuousPausing:
            return Color.orange.opacity(0.7)
        case .continuousTranscribing:
            return Color.blue.opacity(0.4)
        case .continuousInserted:
            return Color.green.opacity(0.4)
        case .transcribing:
            return Color.blue.opacity(0.4)
        case .timeLimitReached:
            return Color.orange.opacity(0.5)
        case .copied, .pasteRequested, .success:
            return Color.green.opacity(0.4)
        case .error:
            return Color.red.opacity(0.5)
        }
    }

    /// Renders the time remaining in a recording as `m:ss`, computed from
    /// `startedAt` plus the active mode's duration limit, clamped
    /// so it never goes negative once the cap is reached.
    ///
    /// `internal`, not `private`: directly unit-testable via `@testable
    /// import` without needing to reach into a private symbol. `nonisolated`
    /// because it is a pure computation that touches no view state, so a
    /// plain synchronous test can call it without hopping onto the main actor.
    nonisolated static func formattedRemaining(
        startedAt: Date,
        now: Date,
        durationLimit: TimeInterval = DictationCoordinator.maxRecordingDuration
    ) -> String {
        let remaining = min(
            durationLimit,
            max(0, durationLimit - now.timeIntervalSince(startedAt))
        )
        let totalSeconds = Int(ceil(remaining))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    nonisolated static func formattedPause(since: Date, now: Date) -> String {
        let elapsed = max(0, now.timeIntervalSince(since))
        return String(format: "%.1f / %.1f s", elapsed, DictationCoordinator.continuousPauseThreshold)
    }
}
