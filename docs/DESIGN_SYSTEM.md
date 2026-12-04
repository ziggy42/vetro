# Vetro Design System — "Optical Glass"

**Vetro** (*glass*) is a pure-Swift, native macOS application for running isolated desktop virtual machines. This specification defines one cohesive visual language across Vetro's **App Icon**, **Color & Surface System**, **Window Chrome**, **Control Grammar**, **Typography**, and **Motion** — 100% native SwiftUI, zero external dependencies.

---

## 1. Design North Star: Optical Glass

Vetro's aesthetic draws from precision optics (Leica, Braun, blown glass) and modern native macOS craft (Things 3, Linear, Bear, Craft, Apple Freeform) — **never** muddy neon "glassmorphism" and **never** stark developer wireframes.

1. **Almost Invisible Until Light Hits an Edge**: Surfaces stay quiet and achromatic; hierarchy comes from subtle tonal separation, crisp dual shadows, and hairline specular rims rather than heavy borders or hard divider lines.
2. **One Continuous Canvas (Gallery)**: The Gallery window is a single uninterrupted surface from the top edge under the traffic lights to the bottom edge — no harsh horizontal divider slicing off the toolbar.
3. **One Shape Law**: **Containers are concentric rounded rectangles. Floating chrome actions are circles & capsules. Form sheets use pure native macOS system controls.**
4. **Color Means Something**: 98% of the UI is calm optical neutral. System accent blue signals primary action/focus; green signals running; amber signals paused/transitioning states and Settings security notices; the whisper-thin optical prism dispersion is reserved *exclusively* for the App Icon and Empty State Glass Tile.

---

## 2. Color & Surface System (Light & Dark Native)

Rather than placing `#FFFFFF` cards onto a `#FFFFFF` window (which forces harsh borders), Vetro uses a disciplined **4-step Optical Surface Ladder** across Light and Dark modes.

| Token | Role | Light Mode | Dark Mode |
| --- | --- | --- | --- |
| `surface.canvas` | Gallery window background (flows seamlessly under toolbar) | `#F4F5F7` *(cool porcelain)* | `#14161A` *(smoked obsidian)* |
| `surface.card` | Solid elevated VM card surface *(no wasted material blur)* | `#FFFFFF` | `#1E2128` |
| `surface.cardHover` | Hovered VM card surface | `#FFFFFF` *(lifted shadow)* | `#242831` *(brightened rim)* |
| `surface.recess` | Unbooted preview well / subtle grouped inset | `#E9ECF1` | `#0E1014` |
| `surface.console` | Backdrop behind `VZVirtualMachineView` | `#000000` *(always pure black)* | `#000000` |
| `surface.overlay` | True translucent overlays over real content (hover pill, paused screen, pointer hint) | `.regularMaterial` / `.ultraThinMaterial` | `.regularMaterial` / `.ultraThinMaterial` |
| `stroke.card` | Card hairline rim (`1 pt` vertical gradient) | Top `black @ 6%` → bottom `black @ 11%` (+ `white` inner top gleam) | Top `white @ 18%` → bottom `white @ 6%` |
| `stroke.focus` | Hovered or keyboard-selected card rim | `.accentColor @ 45%` | `.accentColor @ 55%` |
| `text.primary` | Window titles, VM names | `.primary` (`#181A1F`) | `.primary` (`#F3F5F8`) |
| `text.secondary` | Calm Line 2 status, exception text (`Shared folder`, `Offline`, `Mic on`), form labels | `.secondary` (`#5E6470`) | `.secondary` (`#949BA8`) |
| `text.tertiary` | Quiet empty hints, inactive captions | `.tertiary` (`#8E95A2`) | `.tertiary` (`#636A77`) |
| `accent.primary` | Primary CTA (`+ New Machine`, `Open`), native switches, focus | System `.accentColor` (`#0071E3`) | System `.accentColor` (`#0A84FF`) |
| `semantic.running` | Live running status dot | `Color.green` | `Color.green` |
| `semantic.caution` | Paused/transitioning status dots & Settings security notices *only* | `Color.orange` | `Color.orange` |
| `brand.prism` | *Reserved solely for App Icon & Empty State Glass Tile* | Cyan `#0EA5E9` · Iris `#8B5CF6` · Gold `#F59E0B` @ 35–55% | Cyan `#38BDF8` · Iris `#A78BFA` · Peach `#FDBA74` @ 45–65% |

### Curated Optical-Neutral Unbooted Placeholders
Replace random HSV UUID rainbow gradients with a curated 4-step neutral optical wash (varying gently by VM UUID hash so adjacent unbooted cards feel quietly distinct without ever breaking the 98%-neutral palette):
- **Light Mode**: Cool Mist (`#ECEFF4 → #E2E7EF`), Pearl Quartz (`#EFEFF3 → #E5E7EE`), Soft Slate (`#EAEEF3 → #DFE5ED`), Warm Alabaster (`#F0F0EE → #E6E7E4`).
- **Dark Mode**: Smoked Slate (`#191D24 → #12151B`), Deep Graphite (`#1C1E24 → #13151A`), Cool Charcoal (`#171C23 → #10141A`), Obsidian Mist (`#1B1D22 → #131418`).

### Elevation & Shadow Scale
- **Resting Card**: Light `black @ 7%, radius 14, y 5` + tight contact `black @ 4%, radius 2, y 1` · Dark `black @ 34%, radius 18, y 8`.
- **Hovered Card**: Light `black @ 11%, radius 22, y 9` · Dark `black @ 48%, radius 26, y 12`.

---

## 3. Window Chrome & Toolbar Architecture

Vetro separates its two window roles cleanly (supporting multi-window + native macOS window tabbing):

### A. Gallery Window — Seamless Borderless Canvas
- **Zero hard horizontal toolbar divider** cutting across the window.
- Implementation: `.windowToolbarStyle(.unified)` + `.toolbarBackground(.hidden, for: .windowToolbar)` (with `window.toolbar?.showsBaselineSeparator = false`) directly over `surface.canvas`.
- **Contents**:
  - **Left**: Traffic lights + `Vetro` (`14.5 pt` Semibold).
  - **Center**: Empty (breathes seamlessly into the porcelain/obsidian canvas).
  - **Right**: Native SwiftUI `.searchable` (shown when `vms.count >= 2`) + prominent accent capsule **`+ New Machine`** (`⌘N`).
- When scrolling 5+ VMs, cards glide softly beneath a gentle top scroll-edge fade (`.scrollEdgeEffectStyle(.soft, for: .top)` on macOS 26+, subtle top fade mask fallback on macOS 15).

### B. VM Console Window — Grounded Non-Overlapping Chrome
- Guest operating systems place their top panel directly at `y = 0`. Never extend guest video behind a translucent toolbar!
- Uses a compact, grounded native titlebar (`~38–40 pt`, supporting native macOS tabbing `tabbingMode = .preferred`) separated cleanly from the `#000000` guest display by a single `0.5 pt` hairline — zero guest bar clipping.
- **Layout** (plain identity left, empty drag middle, one unified action cluster right):
  - **Left**: Standalone circular `<` button (focus/open Gallery) + plain title text `🐧 Ubuntu Desktop` *(no pill around non-interactive text; quiet secondary `Paused` label only when paused; never repeat `"Vetro"` or a redundant green dot while running)*.
  - **Center**: *Completely empty* (clean window-drag handle, zero clash with the guest desktop's centered clock).
  - **Right**: **One grouped `ToolbarItemGroup`** housing `⏸` (Pause/Resume), `⏻▾` (Shut Down / Restart / Force Stop), and `⚙` (Settings, including ISO attach/eject) — forming a single unified glass capsule cluster on macOS 26+ rather than scattered loose circles.

---

## 4. Unified Shape & Control Grammar

> **Containers are concentric rounded rectangles. Floating chrome actions are circles & capsules. Form sheets use pure native macOS system controls.**

### Floating Window Chrome (Gallery & Console)
- **Icon-Only Actions**: Circular (`<`, card `⋯`) or grouped inside one capsule `ToolbarItemGroup` (`⏸`, `⏻▾`, `⚙`).
- **Labelled Primary Actions**: Capsule (`.buttonBorderShape(.capsule)`) — `+ New Machine`, card `Open` / `Start`.
- **Search & Inline Switches**: Native macOS `.searchable` capsule and native `Toggle(.switch)`.

### Form Sheets (`NewVMSheet`, `VMSettingsSheet`)
- Use **100% native macOS system controls** (`FormStyle(.grouped)`, standard system push buttons for `Cancel`, `Choose ISO…`, `Create & Start`) so primary and secondary sheet actions never clash in border geometry.

### Containers (Concentric Continuous Rounded Rectangles)
Every nested container obeys `innerRadius = outerRadius - inset` with `style: .continuous`:

| Element | Outer Radius | Inset / Padding | Inner Radius |
| --- | --- | --- | --- |
| **Hero VM Card (1 VM)** | `20 pt` | `8 pt` bezel | `12 pt` (`16:10` preview) |
| **Split / Grid VM Card (2+ VMs)** | `16 pt` | `6 pt` bezel | `10 pt` (`16:10` preview) |
| **Grouped Sheet Well** | `12 pt` | `12–16 pt` | — |
| **Emoji Badge** | `8 pt` | — | — |

### Spacing & Card Footer Restraint
Strict `4 pt` base grid (`4 / 8 / 12 / 16 / 20 / 24 / 32 / 48 pt`).
Card footer stays strictly **at most 2 lines** below the `16:10` preview:
- **Line 1**: Emoji + VM Name + trailing `Open` / `Start` capsule & circular `⋯`.
- **Line 2**: Calm status dot/text + opted-in exception labels in `text.secondary` (`Shared folder`, `Offline`, `Mic on`) + trailing native `Clipboard` switch (no competing orange pill hues, no CPU/RAM/disk/NAT spec clutter).

---

## 5. Typography Scale (100% SF Pro)

Keep every view to at most 3–4 clear sizes:

| Role | Style | Size / Weight | Color |
| --- | --- | --- | --- |
| Window / Console Title | `.headline` | `14.5 pt` Semibold | `text.primary` |
| Hero Card Title (1 VM) | `.title2` | `20 pt` Semibold | `text.primary` |
| Split Card Title (2 VMs) | `.title3` | `16.5 pt` Semibold | `text.primary` |
| Grid Card Title (3+ VMs) | `.headline` | `14.5 pt` Semibold | `text.primary` |
| Empty State Title | `.title3` | `16 pt` Medium | `text.primary` |
| Card Line 2 / Form Body | `.subheadline` | `13 pt` Regular | `text.secondary` |
| Hover Pill / Console Pointer Hint | `.caption` | `12 pt` Medium | High-contrast over `surface.overlay` |

---

## 6. Motion & Tactility Rules

- **Still by Default (`0%` idle CPU)**: Gallery, Console chrome, Cards, and Settings sheets remain completely still at rest.
- **Tactile Feedback**: `.spring(response: 0.24, dampingFraction: 0.85)` for card hover lift (`scale 1.008`), press feedback, and layout transitions.
- **Earned Ambient Motion (Single Signature Moment)**: Only the Empty State **Optical Glass Tile** runs a throttled `1/24s` `TimelineView` skylight drift — automatically paused whenever the window is inactive or `accessibilityReduceMotion` is enabled.

---

## 7. App Icon Direction (3 Concepts)

All 3 concepts obey macOS squircle geometry, read cleanly down to `16×16` Finder size, and belong unmistakably to Vetro's **Optical Glass** system:

1. **Concept 1 — "Optical Slab"** *(Direct sibling to the Empty State)*:
   - Deep obsidian-slate macOS squircle hosting a bold (~70% width) precision-beveled isometric optical glass slab with strong top/side facet contrast, diagonal light sheen, razor-thin cyan/iris/gold edge dispersion, and soft caustic glow underneath.
2. **Concept 2 — "Daylight Pane"** *(Sculpted Apple first-party optical craft)*:
   - Bright pearl-porcelain macOS squircle holding a deeply sculpted, elevated architectural glass pane with crisp beveled facets, a clean diagonal refraction light fold, and a refined prismatic bottom edge so it reads as solid precision glass (never a flat white sheet).
3. **Concept 3 — "Nested Glass"** *(Abstract containment metaphor)*:
   - Deep smoked sapphire-slate squircle containing two concentric continuous glass panes — an outer beveled crystal frame enclosing a purely abstract, OS-agnostic luminous `16:10` inner optical viewport pane (zero fake dots or logos).
