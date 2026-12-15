# Vetro Design System — "Optical Glass"

**Vetro** (*glass*) is a pure-Swift, native macOS application for running isolated ARM64 virtual machines. This specification defines one cohesive visual language across Vetro's **App Icon**, **Color & Surface System**, **Window Chrome**, **Control Grammar**, **Typography**, and **Motion** — 100% native SwiftUI, zero external dependencies.

---

## 1. Design North Star: Optical Glass

Vetro's aesthetic draws from precision optics (Leica, Braun, blown glass) and modern native macOS craft (Things 3, Transmission, Linear, Apple System Settings) — **never** muddy neon "glassmorphism" and **never** stark developer wireframes.

1. **Almost Invisible Until Light Hits an Edge**: Surfaces stay quiet and achromatic; hierarchy comes from subtle tonal separation, rounded inset hover pills, and hairline specular rims rather than heavy borders or divider lines.
2. **One Continuous Canvas (Manager)**: The Manager window is a single uninterrupted surface from the top edge under the traffic lights to the bottom edge — zero toolbar hairline and zero row dividers.
3. **One Shape Law**: **List rows and grouped wells are concentric rounded rectangles. Floating chrome actions are circles & capsules. Form sheets use pure native macOS system controls.**
4. **Color Means Something**: 98% of the UI is calm optical neutral. System accent blue signals primary action/focus; green signals running; amber signals paused/transitioning states and Settings security notices; cool-crystal optical refraction is reserved *exclusively* for the App Icon and Empty State Sliding Panes.

---

## 2. Color & Surface System (Light & Dark Native)

| Token | Role | Light Mode | Dark Mode |
| --- | --- | --- | --- |
| `surface.canvas` | Manager window background (flows seamlessly under toolbar) | `#F4F5F7` *(cool porcelain)* | `#14161A` *(smoked obsidian)* |
| `surface.rowHover` | Style A inset hover pill (`12 pt` radius) | `primary @ 4%` | `primary @ 5.5%` |
| `surface.rowActive` | Running / paused row pill wash | `green` / `orange @ 8%` | `green` / `orange @ 11%` |
| `surface.console` | Backdrop behind `VZVirtualMachineView` | `#000000` *(always pure black)* | `#000000` |
| `surface.overlay` | Translucent overlays over real content (paused screen, input hint) | `.regularMaterial` / `.ultraThinMaterial` | `.regularMaterial` / `.ultraThinMaterial` |
| `text.primary` | Window titles, VM names | `.primary` (`#181A1F`) | `.primary` (`#F3F5F8`) |
| `text.secondary` | Calm Line 2 status, host-sharing flags (`Clipboard on`, `Shared folder`, `Mic on`), form labels | `.secondary` (`#5E6470`) | `.secondary` (`#949BA8`) |
| `text.tertiary` | Quiet empty hints, inactive captions | `.tertiary` (`#8E95A2`) | `.tertiary` (`#636A77`) |
| `accent.primary` | Primary CTA (`+ New Machine`, `Open`, hover `▶ Start`), native switches | System `.accentColor` (`#0071E3`) | System `.accentColor` (`#0A84FF`) |
| `semantic.running` | Live running status dot & active squircle rim | `Color.green` | `Color.green` |
| `semantic.caution` | Paused/transitioning status dots & Settings security notices *only* | `Color.orange` | `Color.orange` |
| `brand.crystal` | *Reserved solely for App Icon & Empty State Sliding Panes* | Ice `#E0F2FE` · Sky `#38BDF8` · Slate `#94A3B8` | Ice `#BAE6FD` · Sky `#38BDF8` · Slate `#455064` |

---

## 3. Window Chrome, Console & Dock Architecture

Vetro follows standard multi-window macOS conventions (with `tabbingMode = .disallowed` across all windows and zero menu bar icon clutter):

### A. Manager Window — Seamless Borderless Canvas
- Compact default (`480 × 380 pt`, freely resizable) with **zero toolbar hairline** and seamless Windowed + Full Screen canvas blend: `.windowToolbarStyle(.unified(showsTitle: false))`, `.toolbar(removing: .title)`, `.toolbarBackground(VetroTheme.canvasBackground, for: .windowToolbar)`, `.toolbarBackgroundVisibility(.visible, for: .windowToolbar)`, `.scrollEdgeEffectStyle(.none, for: .top)`, `.containerBackground(VetroTheme.canvasBackground, for: .window)`, and a lightweight KVO-free `ManagerWindowAccessor` (`window.backgroundColor = VetroTheme.canvasNSColor`, `window.titlebarSeparatorStyle = .none`, `window.isRestorable = false`), while `.navigationTitle("Vetro")` populates the Window menu and Mission Control.
- **Right**: Accent-blue **`+ New Machine`** (`⌘N`) capsule with `.sharedBackgroundVisibility(.hidden)` (zero double-platter) and `.padding(.trailing, 8)` to balance the left traffic lights.
- **Keyboard-first navigation & silent `.iso`/`.img` drop**: Mouse hover highlights rows cleanly (`▶ Start` / `Open` fires on one click, double-clicking a row opens/starts, single-clicking clears any keyboard focus ring with zero sticky mouse selection); `↑`/`↓` activates a refined `1.25 pt` inset accent keyboard focus ring (`Return` starts/opens, `⌘,` opens Settings, `⌘⌫` requests Delete, `Esc` clears); dragging an `.iso`/`.img` file over the window reveals an inset `12 pt` Optical Glass accent halo and opens `NewVMSheet` pre-validated with auto-suggested OS name & emoji (**zero** resting chrome).
- Closing the Manager window keeps running machines alive silently in the Dock; clicking the Dock icon or choosing `Window → Show Machines` (`⌘0`) brings the Manager back immediately.
- **Quitting never interrupts a machine**: running and paused machines are saved to disk and reappear as plain `Paused` (with `▶ Resume`) on next launch, continuing exactly where they left off. People only ever see `Stopped`, `Running`, and `Paused`, plus brief `Starting…` / `Pausing…` / `Resuming…` / `Stopping…` transitions; a confirmation appears only for a machine that cannot be saved.

### B. Dedicated VM Console Window — Grounded Non-Overlapping Chrome
- Opened per VM (`WindowGroup(for: UUID.self)`, `1120 × 752 pt` default, `.fullScreenPrimary`).
- Guest operating systems place their top panel at `y = 0`, so guest video never extends behind a translucent toolbar in windowed mode (`titlebarSeparatorStyle = .line`); Full Screen uses `[.fullScreen, .autoHideMenuBar, .autoHideDock, .autoHideToolbar]` for edge-to-edge display.
- **Layout**: Plain `🐧 Ubuntu Desktop` title on the left (quiet subtitle reserved strictly for `Paused` and transitional states — never `Stopped`), completely empty center drag area, and a calm two-control right-side cluster (`[⏻▾ | ⚙]` — Power menu grouping Pause/Resume, Restart, Shut Down, and Force Stop + Settings).
- **Overlays**: Calm dark backdrop + `Starting…` spinner during startup/restart, and an interactive frosted Paused overlay with a clickable accent **`▶ Resume`** capsule; Console windows auto-close when a machine stops or fails to start.

### C. Native macOS Dock Menu (`applicationDockMenu`)
- Always ONE Vetro icon in the Dock regardless of how many Console windows are open (with native macOS window listing and App Exposé).
- Right-clicking the Dock icon surfaces quick actions for every machine (`Open` / `Resume` active VMs, `Start` stopped VMs) plus `New Machine…`.

---

## 4. Unified Shape & Control Grammar

> **Containers are concentric rounded rectangles. Floating chrome actions are circles & capsules. Form sheets use pure native macOS system controls.**

### Manager List — Style A (Borderless Inset-Hover Rows)
Rows live inside a centered readable column (`maxWidth: 640 pt`, zero toolbar hairline, zero row divider lines):

| Element | Radius | Details |
| --- | --- | --- |
| **VM List Row Pill** | `12 pt` | `64 pt` height, transparent at rest; subtle hover pill, `1.25 pt` keyboard selection ring, or emerald/amber active wash |
| **Optical Glass Squircle** | `10–12 pt` | `38 × 38 pt` icon container on every row (illuminated rim when active) and `48 × 48 pt` sheet emoji picker |
| **Grouped Sheet Well** | `12 pt` | Flat native macOS `.formStyle(.grouped)` sections (`Identity`, `Installer Image` in New Machine, `Hardware`, `Sharing`, `Network`, `Sound`, and `Details` in Settings — zero `DisclosureGroup`, restoring native inset row dividers between every item and zero summary filler text) inside `480 × 540 pt` (`NewVMSheet`) and `480 × 640 pt` (`VMSettingsSheet`), with plain section headers and zero-jargon `Shared` / `Isolated` networking |

Each row stays strictly **2 lines**:
- **Line 1**: `38 × 38 pt` Optical Glass squircle + VM Name + fixed `74 × 26 pt` App-Store tinted-to-solid hover `▶ Start` / solid `Open` capsule & circular `⋯`.
- **Line 2**: Calm status dot/text + opted-in host-sharing labels in `text.secondary` (`Clipboard on`, `Shared folder`, `Mic on`).

---

## 5. Typography Scale (100% SF Pro)

| Role | Style | Size / Weight | Color |
| --- | --- | --- | --- |
| Window / Console Title | `.headline` | `14.5 pt` Semibold | `text.primary` |
| VM Row Title | `.headline` | `14 pt` Semibold | `text.primary` |
| Empty State Title | `.title3` | `16.5 pt` Semibold | `text.primary` |
| Row Line 2 / Form Body | `.subheadline` | `12.5–13 pt` Regular | `text.secondary` |
| Console Input Hint | `.caption` | `12 pt` Medium | High-contrast over `surface.overlay` |

---

## 6. Motion & Tactility Rules

- **Still by Default (`0%` idle CPU)**: Manager rows, Console chrome, and Settings sheets remain completely still at rest (no hover lift or bounce).
- **Hover-Only Interactive Optics (`0%` idle CPU)**: The Empty State **Sliding Panes** graphic (`OpticalGlassTileView`, `172 × 108 pt` panes) stays completely still at rest and responds smoothly to mouse hover across the empty canvas with opposite depth parallax, subtle `±4°` 3D tilt, skylight bloom tracking, and live frosted Snell's Law overlap refraction — disabled automatically under `accessibilityReduceMotion`.

---

## 7. App Icon & Empty State — Sliding Panes

- **App Icon (`Resources/AppIcon.png`)**: Deep obsidian-slate macOS squircle framing two overlapping `16:10` architectural glass panes — a rear satin smoked-slate pane behind a translucent cool-crystal front pane with frosted Snell's Law overlap, top-left skylight catchlight, double-bevel rim, and soft exterior caustic glow.
- **Empty State (`OpticalGlassTileView.swift`)**: Bare, squircle-free lockup of the same two `16:10` overlapping panes floating directly on `surface.canvas`, adapting natively to Light (`#F4F5F7`, daylight silver-slate + frosted ice) and Dark (`#14161A`, satin smoked-slate + cool crystal) modes.
