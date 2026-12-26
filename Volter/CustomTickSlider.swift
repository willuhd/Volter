import SwiftUI

// MARK: - Pointing-Up Pentagon Thumb Shape (Rounded corner design matching image)
struct PointingUpThumbShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r: CGFloat = 2.0

        path.move(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.maxY - r),
                          control: CGPoint(x: rect.maxX, y: rect.maxY))

        let shoulderY = rect.height * 0.44
        path.addLine(to: CGPoint(x: rect.maxX, y: shoulderY + r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: shoulderY),
                          control: CGPoint(x: rect.maxX, y: shoulderY + r/2))

        path.addLine(to: CGPoint(x: rect.midX, y: rect.minY))

        path.addLine(to: CGPoint(x: rect.minX + r, y: shoulderY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: shoulderY + r),
                          control: CGPoint(x: rect.minX, y: shoulderY + r/2))

        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.maxY),
                          control: CGPoint(x: rect.minX, y: rect.maxY))

        path.closeSubpath()
        return path
    }
}

// MARK: - Custom Tick Slider
struct CustomTickSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var physicalMax: Double = 24.0
    var tickCount: Int = 25
    var tickValues: [Double] = []
    var snapValues: [Double] = []
    var stepSize: Double = 1.0
    var compact: Bool = false
    var allowsOverscroll: Bool = false

    @State private var isDragging: Bool = false

    private var resolvedTickValues: [Double] {
        if !tickValues.isEmpty { return tickValues }
        guard tickCount > 1 else { return [0] }
        let maxValue = max(physicalMax, 0.0001)
        return (0..<tickCount).map { i in
            maxValue * Double(i) / Double(tickCount - 1)
        }
    }

    private var resolvedSnapValues: [Double] {
        if !snapValues.isEmpty { return snapValues.sorted() }
        guard stepSize > 0 else { return [range.lowerBound, range.upperBound] }
        var values: [Double] = []
        var v = range.lowerBound
        while v <= range.upperBound + 0.0001 {
            values.append(v)
            v += stepSize
        }
        if values.last != range.upperBound {
            values.append(range.upperBound)
        }
        return values
    }

    private func snapped(_ raw: Double) -> Double {
        let clamped = min(max(raw, range.lowerBound), range.upperBound)
        let candidates = resolvedSnapValues
        guard let nearest = candidates.min(by: { abs($0 - clamped) < abs($1 - clamped) }) else {
            return clamped
        }
        return nearest
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let thumbWidth: CGFloat = compact ? 12 : 14
            let thumbHeight: CGFloat = compact ? 12 : 14
            let trackHeight: CGFloat = compact ? 2 : 3
            let tickHeight: CGFloat = compact ? 4 : 5
            let tickY: CGFloat = compact ? 7.5 : 9
            let trackY: CGFloat = compact ? 15.5 : 19
            let thumbY: CGFloat = compact ? 13 : 16
            let usableWidth = max(width - thumbWidth, 1)
            let maxValue = max(physicalMax, 0.0001)
            let clampedVisualValue = min(max(value, range.lowerBound), maxValue)
            let percentage = CGFloat(clampedVisualValue / maxValue)
            let thumbCenterX = (percentage * usableWidth) + (thumbWidth / 2)

            ZStack(alignment: .topLeading) {
                ForEach(resolvedTickValues.indices, id: \.self) { i in
                    let tickValue = min(max(resolvedTickValues[i], 0), maxValue)
                    let x = thumbWidth / 2 + CGFloat(tickValue / maxValue) * usableWidth
                    Rectangle()
                        .fill(Color(NSColor.placeholderTextColor).opacity(0.45))
                        .frame(width: 1, height: tickHeight)
                        .position(x: x, y: tickY)
                }

                Capsule()
                    .fill(Color(NSColor.separatorColor).opacity(0.75))
                    .frame(width: usableWidth, height: trackHeight)
                    .position(x: thumbWidth / 2 + usableWidth / 2, y: trackY)

                PointingUpThumbShape()
                    .fill(Color.white)
                    .overlay(
                        PointingUpThumbShape()
                            .stroke(
                                Color.gray.opacity(0.42),
                                style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)
                            )
                    )
                    .shadow(color: Color.black.opacity(0.14), radius: 1, x: 0, y: 1)
                    .frame(width: thumbWidth, height: thumbHeight)
                    .opacity(isDragging ? 0.65 : 1.0)
                    .position(x: thumbCenterX, y: thumbY)
            }
            .frame(width: width, height: geometry.size.height, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gestureValue in
                        isDragging = true
                        let locationX = gestureValue.location.x - (thumbWidth / 2)
                        let calculatedValue: Double
                        if allowsOverscroll && locationX > usableWidth {
                            let stepWidth = usableWidth / (maxValue / max(stepSize, 0.0001))
                            let extraSteps = (locationX - usableWidth) / stepWidth
                            calculatedValue = maxValue + Double(extraSteps) * stepSize
                        } else {
                            let rawPercent = min(max(locationX / usableWidth, 0), 1)
                            calculatedValue = Double(rawPercent) * maxValue
                        }
                        value = snapped(calculatedValue)
                    }
                    .onEnded { _ in
                        isDragging = false
                    }
            )
        }
        .frame(height: compact ? 20 : 24)
    }
}
