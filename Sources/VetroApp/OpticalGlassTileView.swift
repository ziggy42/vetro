import SwiftUI

/// Precision-beveled optical glass slab rendered in pure SwiftUI Canvas with
/// living skylight refraction, adapting cleanly to macOS Light and Dark modes.
struct OpticalGlassTileView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.controlActiveState) private var controlActiveState

  private var isPaused: Bool {
    reduceMotion || controlActiveState != .key
  }

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: isPaused)) {
      timeline in
      let phase =
        isPaused
        ? 0.36
        : 0.5 + 0.5
          * sin(timeline.date.timeIntervalSinceReferenceDate / 10.5 * 2 * .pi)
      Canvas { context, size in
        drawTile(
          in: &context,
          size: size,
          drift: CGFloat(phase - 0.5),
          isDark: colorScheme == .dark
        )
      }
      .frame(width: 296, height: 224)
    }
    .accessibilityHidden(true)
  }

  private func path(_ points: [CGPoint], closed: Bool = false) -> Path {
    Path {
      $0.addLines(points)
      if closed { $0.closeSubpath() }
    }
  }

  private func drawTile(
    in context: inout GraphicsContext,
    size: CGSize,
    drift: CGFloat,
    isDark: Bool
  ) {
    let c = VetroTheme.rgb
    let cx = size.width * 0.5
    let cy = size.height * 0.43
    let top = CGPoint(x: cx, y: cy - 53)
    let right = CGPoint(x: cx + 92, y: cy)
    let bottom = CGPoint(x: cx, y: cy + 53)
    let left = CGPoint(x: cx - 92, y: cy)
    let topBot = CGPoint(x: top.x, y: top.y + 26)
    let rightBot = CGPoint(x: right.x, y: right.y + 26)
    let bottomBot = CGPoint(x: bottom.x, y: bottom.y + 26)
    let leftBot = CGPoint(x: left.x, y: left.y + 26)

    let topFace = path([top, right, bottom, left], closed: true)
    let leftFace = path([left, bottom, bottomBot, leftBot], closed: true)
    let rightFace = path([bottom, right, rightBot, bottomBot], closed: true)
    let baseShadow = path([topBot, rightBot, bottomBot, leftBot], closed: true)
    let silhouette = path(
      [top, right, rightBot, bottomBot, leftBot, left],
      closed: true
    )

    // 1. Grounded dual shadows and shimmering caustic pool.
    for s in [
      (CGFloat(18), 4 + drift * 9, CGFloat(15), isDark ? 0.58 : 0.12),
      (CGFloat(6), 1.5 + drift * 3, CGFloat(5), isDark ? 0.48 : 0.10),
    ] {
      context.drawLayer { layer in
        layer.addFilter(.blur(radius: s.0))
        layer.translateBy(x: s.1, y: s.2)
        layer.fill(baseShadow, with: .color(.black.opacity(s.3)))
      }
    }

    let rect = CGRect(
      x: (bottomBot.x + rightBot.x) * 0.5 + 8 + drift * 18 - 68,
      y: (bottomBot.y + rightBot.y) * 0.5 + 11 + abs(drift) * 3 - 24,
      width: 136,
      height: 48
    )
    let caustic = Gradient(colors: [
      c(0.42, 0.84, 0.99, isDark ? 0.26 : 0.22),
      c(0.76, 0.62, 0.99, isDark ? 0.22 : 0.19),
      c(0.99, 0.74, 0.58, isDark ? 0.18 : 0.17),
    ])
    context.drawLayer { layer in
      layer.addFilter(.blur(radius: 16))
      layer.fill(
        Path(ellipseIn: rect),
        with: .linearGradient(
          caustic,
          startPoint: CGPoint(x: rect.minX, y: rect.midY),
          endPoint: CGPoint(x: rect.maxX, y: rect.midY)
        )
      )
    }

    // 2. Left & right beveled side faces.
    let leftColors =
      isDark
      ? [c(0.25, 0.28, 0.36, 0.90), c(0.15, 0.17, 0.23, 0.94)]
      : [c(0.84, 0.87, 0.92, 0.94), c(0.75, 0.79, 0.86, 0.96)]
    context.fill(
      leftFace,
      with: .linearGradient(
        Gradient(colors: leftColors),
        startPoint: left,
        endPoint: bottomBot
      )
    )

    let rightColors =
      isDark
      ? [c(0.32, 0.36, 0.45, 0.92), c(0.20, 0.23, 0.31, 0.94)]
      : [c(0.94, 0.96, 0.99, 0.95), c(0.83, 0.87, 0.93, 0.96)]
    context.fill(
      rightFace,
      with: .linearGradient(
        Gradient(colors: rightColors),
        startPoint: bottom,
        endPoint: rightBot
      )
    )

    // 3. Prismatic dispersion along bottom bevels.
    let shift = drift * 26
    let prismStart = CGPoint(x: bottomBot.x - 10 + shift, y: bottomBot.y)
    let prismEnd = CGPoint(x: rightBot.x + 10 + shift, y: rightBot.y)
    let prism = Gradient(stops: [
      .init(color: c(0.36, 0.82, 0.99, isDark ? 0.62 : 0.58), location: 0.06),
      .init(color: c(0.74, 0.60, 0.99, isDark ? 0.54 : 0.50), location: 0.48),
      .init(color: c(0.99, 0.72, 0.54, isDark ? 0.52 : 0.50), location: 0.92),
    ])
    let rightEdge = path([bottomBot, rightBot])
    let prismFill = GraphicsContext.Shading.linearGradient(
      prism,
      startPoint: prismStart,
      endPoint: prismEnd
    )
    context.drawLayer { layer in
      layer.clip(to: rightFace)
      layer.addFilter(.blur(radius: 4))
      layer.stroke(rightEdge, with: prismFill, lineWidth: 10)
    }
    context.stroke(rightEdge, with: prismFill, lineWidth: 1.5)
    context.drawLayer { layer in
      layer.clip(to: leftFace)
      layer.addFilter(.blur(radius: 3.5))
      layer.stroke(
        path([leftBot, bottomBot]),
        with: .color(c(0.44, 0.80, 0.99, isDark ? 0.22 : 0.18)),
        lineWidth: 6
      )
    }

    // 4. Top optical face, internal refraction line, and gliding skylight sheen.
    let topColors =
      isDark
      ? [
        c(0.31, 0.35, 0.44, 0.91),
        c(0.22, 0.25, 0.33, 0.89),
        c(0.16, 0.19, 0.26, 0.93),
      ]
      : [
        c(0.995, 0.998, 1.0, 0.97),
        c(0.945, 0.960, 0.982, 0.95),
        c(0.885, 0.910, 0.948, 0.96),
      ]
    context.fill(
      topFace,
      with: .linearGradient(
        Gradient(colors: topColors),
        startPoint: top,
        endPoint: bottom
      )
    )

    let mid = isDark ? 0.08 : 0.34
    let broad = Gradient(stops: [
      .init(color: .clear, location: 0.08),
      .init(color: .white.opacity(mid), location: 0.32),
      .init(color: .white.opacity(isDark ? 0.26 : 0.86), location: 0.47),
      .init(color: .white.opacity(mid * 0.45), location: 0.60),
      .init(color: .clear, location: 0.78),
    ])
    let glint = Gradient(stops: [
      .init(color: .clear, location: 0.40),
      .init(color: .white.opacity(isDark ? 0.24 : 0.72), location: 0.50),
      .init(color: .clear, location: 0.60),
    ])
    context.drawLayer { layer in
      layer.clip(to: topFace)
      layer.stroke(
        path([leftBot, topBot, rightBot]),
        with: .color(isDark ? .white.opacity(0.08) : .black.opacity(0.055)),
        lineWidth: 0.85
      )
      layer.fill(
        topFace,
        with: .linearGradient(
          broad,
          startPoint: CGPoint(x: left.x + 8 + drift * 52, y: top.y - 6),
          endPoint: CGPoint(x: right.x - 8 + drift * 52, y: bottom.y + 6)
        )
      )
      layer.fill(
        topFace,
        with: .linearGradient(
          glint,
          startPoint: CGPoint(x: left.x + 18 + drift * 64, y: top.y),
          endPoint: CGPoint(x: right.x - 18 + drift * 64, y: bottom.y)
        )
      )
    }

    // 5. Machined bevel edges and gliding specular crest.
    context.stroke(
      silhouette,
      with: .color(isDark ? .white.opacity(0.20) : .black.opacity(0.13)),
      style: StrokeStyle(lineWidth: 0.9, lineJoin: .round)
    )
    let peakLoc = min(0.84, max(0.16, 0.5 + Double(drift) * 0.55))
    let crest = Gradient(stops: [
      .init(color: .white.opacity(isDark ? 0.18 : 0.52), location: 0.0),
      .init(color: .white.opacity(isDark ? 0.68 : 0.98), location: peakLoc),
      .init(color: .white.opacity(isDark ? 0.22 : 0.62), location: 1.0),
    ])
    context.stroke(
      path([left, bottom, right]),
      with: .linearGradient(crest, startPoint: left, endPoint: right),
      style: StrokeStyle(lineWidth: 1.25, lineJoin: .round)
    )
    context.stroke(
      path([left, top, right]),
      with: .color(.white.opacity(isDark ? 0.28 : 0.94)),
      style: StrokeStyle(lineWidth: 1.0, lineJoin: .round)
    )
    context.stroke(
      path([bottom, bottomBot]),
      with: .color(.white.opacity(isDark ? 0.36 : 0.82)),
      lineWidth: 1.0
    )
  }
}
