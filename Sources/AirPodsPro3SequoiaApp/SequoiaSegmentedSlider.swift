import AppKit
import SwiftUI

/// Restrained macOS Sequoia / iOS 18 sliding segmented control supporting both click and
/// interactive horizontal drag with subtle `.alignment` trackpad haptics on segment crossings,
/// optional weighted segment proportions, and native hairline dividers between unselected cells.
public struct SequoiaSegmentedSlider<Option: Hashable & Identifiable, SegmentContent: View>: View {
    public let options: [Option]
    public let selection: Option
    public let isEnabled: Bool
    public let height: CGFloat
    public let trackCornerRadius: CGFloat
    public let thumbCornerRadius: CGFloat
    public let inset: CGFloat
    public let segmentWeights: [CGFloat]?
    public let showTrackBackground: Bool
    public let showSegmentDividers: Bool
    public let isOptionSelectable: (Option) -> Bool
    public let isOptionDimmed: (Option) -> Bool
    public let helpText: (Option) -> String
    public let accessibilityLabelText: (Option) -> String
    public let onSelect: (Option) -> Void
    public let onTapBlockedOption: ((Option) -> Void)?
    public let segmentContent: (Option, Bool) -> SegmentContent

    @State private var isDragging: Bool = false
    @State private var dragVisualOffset: CGFloat? = nil
    @State private var dragVisualWidth: CGFloat? = nil
    @State private var dragPreviewIndex: Int? = nil
    @State private var lastDragHapticIndex: Int? = nil
    @State private var pendingSelection: Option? = nil
    @State private var pendingClearWorkItem: DispatchWorkItem? = nil

    private struct SegmentFrame {
        let x: CGFloat
        let width: CGFloat
        var midX: CGFloat { x + width * 0.5 }
        var maxX: CGFloat { x + width }
    }

    public init(
        options: [Option],
        selection: Option,
        isEnabled: Bool = true,
        height: CGFloat = 46,
        trackCornerRadius: CGFloat = 10,
        thumbCornerRadius: CGFloat = 8,
        inset: CGFloat = 2.5,
        segmentWeights: [CGFloat]? = nil,
        showTrackBackground: Bool = true,
        showSegmentDividers: Bool = true,
        isOptionSelectable: @escaping (Option) -> Bool = { _ in true },
        isOptionDimmed: @escaping (Option) -> Bool = { _ in false },
        helpText: @escaping (Option) -> String = { _ in "" },
        accessibilityLabelText: @escaping (Option) -> String = { _ in "" },
        onSelect: @escaping (Option) -> Void,
        onTapBlockedOption: ((Option) -> Void)? = nil,
        @ViewBuilder segmentContent: @escaping (Option, Bool) -> SegmentContent
    ) {
        self.options = options
        self.selection = selection
        self.isEnabled = isEnabled
        self.height = height
        self.trackCornerRadius = trackCornerRadius
        self.thumbCornerRadius = thumbCornerRadius
        self.inset = inset
        self.segmentWeights = segmentWeights
        self.showTrackBackground = showTrackBackground
        self.showSegmentDividers = showSegmentDividers
        self.isOptionSelectable = isOptionSelectable
        self.isOptionDimmed = isOptionDimmed
        self.helpText = helpText
        self.accessibilityLabelText = accessibilityLabelText
        self.onSelect = onSelect
        self.onTapBlockedOption = onTapBlockedOption
        self.segmentContent = segmentContent
    }

    private var selectableIndices: [Int] {
        options.indices.filter { isOptionSelectable(options[$0]) }
    }

    private func computeSegmentFrames(innerWidth: CGFloat) -> [SegmentFrame] {
        let count = options.count
        guard count > 0 else { return [] }

        let resolvedWeights: [CGFloat]
        if let segmentWeights,
           segmentWeights.count == count,
           segmentWeights.allSatisfy({ $0 > 0 }) {
            resolvedWeights = segmentWeights
        } else {
            resolvedWeights = Array(repeating: 1.0, count: count)
        }

        let totalWeight = max(0.0001, resolvedWeights.reduce(0, +))
        var frames: [SegmentFrame] = []
        frames.reserveCapacity(count)
        var cursor: CGFloat = 0
        for weight in resolvedWeights {
            let w = innerWidth * (weight / totalWeight)
            frames.append(SegmentFrame(x: cursor, width: w))
            cursor += w
        }
        return frames
    }

    private func segmentIndex(at pointerX: CGFloat, frames: [SegmentFrame]) -> Int {
        guard !frames.isEmpty else { return 0 }
        for (idx, frame) in frames.enumerated() where pointerX < frame.maxX {
            return idx
        }
        return frames.count - 1
    }

    private func interpolatedThumb(for pointerX: CGFloat, frames: [SegmentFrame]) -> (x: CGFloat, width: CGFloat) {
        guard !frames.isEmpty else { return (0, 0) }
        let minIdx = selectableIndices.first ?? 0
        let maxIdx = selectableIndices.last ?? (frames.count - 1)
        if minIdx >= maxIdx {
            return (frames[minIdx].x, frames[minIdx].width)
        }

        let clampedX = max(frames[minIdx].midX, min(frames[maxIdx].midX, pointerX))
        for i in minIdx..<maxIdx {
            let left = frames[i]
            let right = frames[i + 1]
            if clampedX <= right.midX || i == maxIdx - 1 {
                let span = max(0.0001, right.midX - left.midX)
                let t = max(0, min(1, (clampedX - left.midX) / span))
                let x = left.x + (right.x - left.x) * t
                let w = left.width + (right.width - left.width) * t
                return (x, w)
            }
        }
        return (frames[maxIdx].x, frames[maxIdx].width)
    }

    private func clampedSelectableIndex(for rawIndex: Int) -> Int? {
        guard !options.isEmpty, !selectableIndices.isEmpty else { return nil }
        let clamped = min(options.count - 1, max(0, rawIndex))
        if isOptionSelectable(options[clamped]) {
            return clamped
        }
        return selectableIndices.min { lhs, rhs in
            let dL = abs(lhs - clamped)
            let dR = abs(rhs - clamped)
            return dL == dR ? lhs < rhs : dL < dR
        }
    }

    private func resetDragState() {
        isDragging = false
        dragVisualOffset = nil
        dragVisualWidth = nil
        dragPreviewIndex = nil
        lastDragHapticIndex = nil
    }

    private func commitSelection(_ chosen: Option, fireHaptic: Bool = false) {
        guard chosen != selection else { return }
        if fireHaptic {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        pendingSelection = chosen
        pendingClearWorkItem?.cancel()
        let work = DispatchWorkItem {
            pendingSelection = nil
        }
        pendingClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        onSelect(chosen)
    }

    public var body: some View {
        GeometryReader { geo in
            let innerWidth = max(1, geo.size.width - inset * 2)
            let thumbHeight = max(1, geo.size.height - inset * 2)
            let frames = computeSegmentFrames(innerWidth: innerWidth)
            let activeSelection = pendingSelection ?? selection
            let selectedIndex = options.firstIndex(of: activeSelection)
            let highlightedIndex = isDragging ? (dragPreviewIndex ?? selectedIndex) : selectedIndex

            let restingFrame: SegmentFrame = {
                if let idx = selectedIndex, frames.indices.contains(idx) {
                    return frames[idx]
                }
                return frames.first ?? SegmentFrame(x: 0, width: innerWidth)
            }()
            let currentOffset: CGFloat = isDragging ? (dragVisualOffset ?? restingFrame.x) : restingFrame.x
            let currentWidth: CGFloat = isDragging ? (dragVisualWidth ?? restingFrame.width) : restingFrame.width

            ZStack(alignment: .topLeading) {
                // Crisp Sequoia segmented track
                if showTrackBackground {
                    RoundedRectangle(cornerRadius: trackCornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                        .overlay(
                            RoundedRectangle(cornerRadius: trackCornerRadius, style: .continuous)
                                .stroke(Color.primary.opacity(0.10), lineWidth: 0.7)
                        )
                }

                // Subtle macOS Sequoia hairline dividers between unselected adjacent cells
                if showSegmentDividers && frames.count > 1 {
                    let dividerHeight = max(12, thumbHeight * 0.46)
                    let dividerY = inset + (thumbHeight - dividerHeight) * 0.5
                    ForEach(1..<frames.count, id: \.self) { boundary in
                        let adjacentToSelection = isEnabled && (highlightedIndex == boundary - 1 || highlightedIndex == boundary)
                        Capsule()
                            .fill(Color.primary.opacity(0.10))
                            .frame(width: 1, height: dividerHeight)
                            .offset(x: inset + frames[boundary].x - 0.5, y: dividerY)
                            .opacity(adjacentToSelection ? 0 : 1)
                            .animation(.easeInOut(duration: 0.14), value: highlightedIndex)
                    }
                }

                // Restrained sliding selection capsule
                if isEnabled, highlightedIndex != nil {
                    RoundedRectangle(cornerRadius: thumbCornerRadius, style: .continuous)
                        .fill(Color.accentColor)
                        .frame(width: currentWidth, height: thumbHeight)
                        .offset(x: inset + currentOffset, y: inset)
                        .animation(
                            isDragging ? nil : .spring(response: 0.22, dampingFraction: 0.88),
                            value: selectedIndex
                        )
                        .animation(
                            isDragging ? nil : .spring(response: 0.22, dampingFraction: 0.88),
                            value: isDragging
                        )
                }

                // Segment icons + labels
                HStack(spacing: 0) {
                    ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                        let segWidth = frames.indices.contains(index) ? frames[index].width : 0
                        let isHighlighted = isEnabled && (highlightedIndex == index)
                        let dimmed = isOptionDimmed(option)
                        let tip = helpText(option)
                        let a11y = accessibilityLabelText(option)

                        segmentContent(option, isHighlighted)
                            .frame(width: segWidth, height: thumbHeight)
                            .opacity(dimmed ? 0.55 : 1.0)
                            .contentShape(Rectangle())
                            .help(tip)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(a11y)
                            .accessibilityAddTraits(isHighlighted ? [.isButton, .isSelected] : [.isButton])
                    }
                }
                .padding(inset)
            }
            .contentShape(RoundedRectangle(cornerRadius: trackCornerRadius, style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        guard isEnabled, !frames.isEmpty else { return }

                        if !isDragging && abs(value.translation.width) >= 4 {
                            isDragging = true
                            let startPointerX = max(0, min(innerWidth, value.startLocation.x - inset))
                            let startRaw = segmentIndex(at: startPointerX, frames: frames)
                            let initialIndex = selectedIndex ?? clampedSelectableIndex(for: startRaw)
                            dragPreviewIndex = initialIndex
                            lastDragHapticIndex = initialIndex
                        }

                        if isDragging {
                            let pointerX = max(0, min(innerWidth, value.location.x - inset))
                            let thumb = interpolatedThumb(for: pointerX, frames: frames)
                            dragVisualOffset = thumb.x
                            dragVisualWidth = thumb.width

                            let rawIndex = segmentIndex(at: pointerX, frames: frames)
                            if let targetIndex = clampedSelectableIndex(for: rawIndex) {
                                if dragPreviewIndex != targetIndex {
                                    dragPreviewIndex = targetIndex
                                }
                                if lastDragHapticIndex != targetIndex {
                                    lastDragHapticIndex = targetIndex
                                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                                }
                            }
                        }
                    }
                    .onEnded { value in
                        guard isEnabled, !frames.isEmpty else {
                            resetDragState()
                            return
                        }

                        let wasDragging = isDragging
                        let pointerX = max(0, min(innerWidth, value.location.x - inset))
                        let rawIndex = segmentIndex(at: pointerX, frames: frames)

                        if wasDragging {
                            let finalIndex = dragPreviewIndex ?? clampedSelectableIndex(for: rawIndex)
                            resetDragState()
                            if let finalIndex, options.indices.contains(finalIndex) {
                                let chosen = options[finalIndex]
                                commitSelection(chosen)
                            }
                        } else {
                            resetDragState()
                            let clicked = options[rawIndex]
                            if isOptionSelectable(clicked) {
                                commitSelection(clicked, fireHaptic: true)
                            } else {
                                onTapBlockedOption?(clicked)
                            }
                        }
                    }
            )
        }
        .frame(height: height)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.45)
        .onChange(of: selection) { _, _ in
            pendingClearWorkItem?.cancel()
            pendingClearWorkItem = nil
            pendingSelection = nil
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                resetDragState()
                pendingClearWorkItem?.cancel()
                pendingClearWorkItem = nil
                pendingSelection = nil
            }
        }
    }
}
