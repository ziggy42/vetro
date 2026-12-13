import SwiftUI

/// Bare floating Sliding Panes empty-state graphic mirroring Vetro's App Icon:
/// two overlapping 16:10 optical glass panes suspended over a whisper-soft
/// studio glow. Rests completely still (0% idle CPU) and responds smoothly to
/// mouse hover with 3D depth parallax, skylight tracking, and live frosted
/// Snell's Law overlap refraction.
struct OpticalGlassTileView: View {
  var pointer: CGPoint = .zero

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private let paneSize = CGSize(width: 148, height: 92)
  private let cornerRadius: CGFloat = 15
  private let paneOffset = CGSize(width: 44, height: 38)

  var body: some View {
    let isDark = colorScheme == .dark
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    let px = reduceMotion ? 0.0 : max(-1.0, min(1.0, pointer.x))
    let py = reduceMotion ? 0.0 : max(-1.0, min(1.0, pointer.y))

    let halfX = paneOffset.width / 2
    let halfY = paneOffset.height / 2
    let rearOffset = CGSize(
      width: -halfX - px * 4.5,
      height: -halfY - py * 3.5
    )
    let frontOffset = CGSize(
      width: halfX + px * 8.5,
      height: halfY + py * 7.0
    )
    let relativeRear = CGSize(
      width: rearOffset.width - frontOffset.width,
      height: rearOffset.height - frontOffset.height
    )

    let glowRGB: (Double, Double, Double) =
      isDark ? (0.22, 0.74, 0.97) : (0.055, 0.647, 0.914)
    let glowPeak = isDark ? 0.085 : 0.04
    let glowColor = { (fraction: Double) in
      VetroTheme.rgb(glowRGB.0, glowRGB.1, glowRGB.2, glowPeak * fraction)
    }

    ZStack {
      // 1. Rear satin 16:10 pane (upper-left).
      rearPane(shape: shape, isDark: isDark)
        .offset(rearOffset)

      // 2. Soft elliptical caustic glow beneath the front crystal pane.
      Ellipse()
        .fill(VetroTheme.rgb(0.22, 0.74, 0.97, isDark ? 0.20 : 0.14))
        .frame(width: 96, height: 26)
        .blur(radius: 16)
        .offset(
          x: frontOffset.width + 20 + px * 5,
          y: frontOffset.height + paneSize.height / 2 + 4 + py * 3
        )

      // 3. Front translucent crystal pane with live frosted rear overlap.
      frontPane(
        shape: shape,
        isDark: isDark,
        pointer: CGPoint(x: px, y: py),
        relativeRear: relativeRear
      )
      .offset(frontOffset)
    }
    .frame(width: 340, height: 260)
    .rotation3DEffect(
      .degrees(Double(-py) * 4.0),
      axis: (x: 1, y: 0, z: 0),
      perspective: 0.45
    )
    .rotation3DEffect(
      .degrees(Double(px) * 4.0),
      axis: (x: 0, y: 1, z: 0),
      perspective: 0.45
    )
    .background {
      // Whisper-soft ambient studio glow outside the 3D layer so it feathers
      // invisibly to 0.000 alpha well before any edge.
      RadialGradient(
        stops: [
          .init(color: glowColor(1.0), location: 0.0),
          .init(color: glowColor(0.45), location: 0.35),
          .init(color: glowColor(0.10), location: 0.70),
          .init(color: glowColor(0.0), location: 1.0),
        ],
        center: UnitPoint(
          x: 0.5 + Double(px) * 0.03,
          y: 0.48 + Double(py) * 0.03
        ),
        startRadius: 0,
        endRadius: 112
      )
      .frame(width: 360, height: 280)
      .allowsHitTesting(false)
    }
    .frame(width: 264, height: 186)
    .accessibilityHidden(true)
  }

  private func diag(_ colors: [Color]) -> LinearGradient {
    LinearGradient(
      colors: colors,
      startPoint: .topLeading,
      endPoint: .bottomTrailing
    )
  }

  private func rearFill(isDark: Bool) -> LinearGradient {
    let c = VetroTheme.rgb
    return diag(
      isDark
        ? [c(0.29, 0.33, 0.42, 1), c(0.15, 0.18, 0.24, 1)]
        : [c(0.82, 0.86, 0.92, 1), c(0.71, 0.77, 0.85, 1)]
    )
  }

  private func rearPane(shape: RoundedRectangle, isDark: Bool) -> some View {
    let rim =
      isDark
      ? [Color.white.opacity(0.42), Color.white.opacity(0.12)]
      : [Color.white.opacity(0.95), VetroTheme.rgb(0.36, 0.44, 0.56, 0.32)]
    return
      shape
      .fill(rearFill(isDark: isDark))
      .frame(width: paneSize.width, height: paneSize.height)
      .overlay(shape.strokeBorder(diag(rim), lineWidth: 1.05))
      .shadow(
        color: .black.opacity(isDark ? 0.42 : 0.09),
        radius: isDark ? 15 : 11,
        x: 2,
        y: isDark ? 8 : 5
      )
  }

  private func frontPane(
    shape: RoundedRectangle,
    isDark: Bool,
    pointer: CGPoint,
    relativeRear: CGSize
  ) -> some View {
    let c = VetroTheme.rgb
    let glaze =
      isDark
      ? [
        c(0.76, 0.91, 1.0, 0.22),
        c(0.20, 0.48, 0.66, 0.28),
        c(0.12, 0.30, 0.45, 0.40),
      ]
      : [
        c(1.0, 1.0, 1.0, 0.56),
        c(0.88, 0.95, 1.0, 0.44),
        c(0.76, 0.89, 0.98, 0.40),
      ]
    let outerRim =
      isDark
      ? [
        Color.white.opacity(0.92),
        c(0.40, 0.79, 0.98, 0.85),
        c(0.42, 0.68, 0.92, 0.68),
      ]
      : [
        Color.white.opacity(0.98),
        c(0.38, 0.57, 0.74, 0.64),
        c(0.28, 0.47, 0.65, 0.56),
      ]
    let innerRim =
      isDark
      ? [Color.white.opacity(0.24), c(0.38, 0.78, 0.98, 0.20)]
      : [Color.white.opacity(0.82), c(0.46, 0.64, 0.80, 0.28)]
    let sheenPeak = min(
      0.78,
      max(0.16, 0.44 + Double(pointer.x + pointer.y) * 0.09)
    )

    return ZStack {
      shape.fill(VetroTheme.canvasBackground)

      // Frosted, Snell's-Law-shifted (+3 pt) live copy of the rear pane.
      shape
        .fill(rearFill(isDark: isDark))
        .frame(width: paneSize.width, height: paneSize.height)
        .offset(x: relativeRear.width + 3.0, y: relativeRear.height + 3.0)
        .blur(radius: 7.5)
        .opacity(isDark ? 0.90 : 0.88)

      shape.fill(diag(glaze))

      // Top-left skylight bloom tracking the pointer gently on hover.
      RadialGradient(
        colors: [
          Color.white.opacity(isDark ? 0.30 : 0.72),
          Color.white.opacity(isDark ? 0.08 : 0.20),
          .clear,
        ],
        center: UnitPoint(
          x: 0.16 + Double(pointer.x) * 0.14,
          y: 0.14 + Double(pointer.y) * 0.12
        ),
        startRadius: 2.5,
        endRadius: 80
      )

      // Subtle diagonal skylight sheen shifting smoothly with pointer hover.
      LinearGradient(
        stops: [
          .init(color: .clear, location: 0.06),
          .init(
            color: .white.opacity(isDark ? 0.10 : 0.24),
            location: sheenPeak
          ),
          .init(color: .clear, location: 0.88),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
      )
    }
    .frame(width: paneSize.width, height: paneSize.height)
    .clipShape(shape)
    .overlay(shape.strokeBorder(diag(outerRim), lineWidth: 1.4))
    .overlay(
      RoundedRectangle(cornerRadius: cornerRadius - 2.2, style: .continuous)
        .inset(by: 2.5)
        .strokeBorder(diag(innerRim), lineWidth: 0.8)
    )
    .shadow(
      color: .black.opacity(isDark ? 0.52 : 0.13),
      radius: isDark ? 16 : 13,
      x: 4,
      y: isDark ? 10 : 8
    )
    .shadow(
      color: .black.opacity(isDark ? 0.28 : 0.06),
      radius: 3.5,
      x: 1,
      y: 2
    )
  }
}
