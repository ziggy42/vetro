# Vetro — UI & Interaction Design Specification

**Vetro** (Italian for *glass*) is a pure-Swift macOS application for running ARM64 Linux GUI virtual machines via Apple's `Virtualization.framework`.

Its visual philosophy pairs the **effortless clarity of GNOME Boxes** with **native macOS restraint**: strict adherence to the system Light/Dark appearance, subtle glass materials, zero spec-sheet clutter on gallery cards, and first-class visual previews of every VM — backed by security-first defaults.

---

## 1. Design Principles

1. **Zero Wasted Canvas (Adaptive Stage)**: A user with 1 VM never stares at a tiny card stranded in the top-left corner. The gallery adapts smoothly from 0 → 1 → 2 → 3–4 → 5+ VMs so every count looks intentional and balanced.
2. **Less Is More (Max 2 Lines Under Every Thumbnail)**: Gallery cards stay calm and human-readable — no hardware spec sheets (CPU/RAM/disk) or redundant default badges (`NAT`, `No Folders`, `Clipboard Off`) cluttering the canvas. Detailed hardware & security controls live cleanly in Settings.
3. **Strict macOS System Theme**: Automatically follow macOS Light and Dark modes using native semantic colors and SwiftUI materials (`.windowBackground`, `.regularMaterial`, `.ultraThinMaterial`, `.primary`, `.secondary`). Never hardcode a dark-only palette.
4. **Native macOS Ergonomics**: Standard unified toolbar, native SwiftUI `.searchable`, standard context menus, keyboard shortcuts, and simple explicit flows (create machines via `+ New Machine`, no drag-and-drop ISO complexity).

---

## 2. Color, Materials & Elevation

Use Apple semantic SwiftUI materials and colors exclusively so Light and Dark appearances look completely native.

| Token | Role | Implementation |
| --- | --- | --- |
| `canvasBackground` | Gallery window canvas | Native `.windowBackground` (never hardcoded dark) |
| `cardSurface` | VM card container | `.regularMaterial` with subtle semantic elevation tint |
| `cardBorder` | Glass rim (`1 pt`) | `Color.primary.opacity(0.10)` (hover: `Color.accentColor.opacity(0.45)`) |
| `consoleBackdrop` | Behind `VZVirtualMachineView` | Pure black (`Color.black`) for display contrast |
| `statusRunning` | Running indicator dot | `Color.green` |
| `statusPaused` | Paused indicator dot | `Color.orange` / `Color.yellow` |
| `statusStopped` | Stopped indicator dot | `Color.secondary.opacity(0.55)` |
| `exceptionTint` | Opted-in sharing / active exception | Subtle semantic amber (`Color.orange`) |
| `accentPrimary` | Primary CTA (`Open`, `Start`, `New Machine`) | macOS System Accent (`.accentColor`) |

### Elevation & Motion
- **Card shadow (rest)**: Soft adaptive shadow (`Color.black.opacity(0.10)`, `radius: 12`, `y: 4`).
- **Card hover**: Subtle lift (`scaleEffect(1.01)`, `radius: 18, y: 8`) with accent-tinted rim.
- **Spring**: `.spring(response: 0.26, dampingFraction: 0.85)`.

---

## 3. Typography (SF Pro)

| Element | Font Style | Size / Weight | Notes |
| --- | --- | --- | --- |
| Window Title (`Vetro`) | `.headline` | `15 pt` Semibold | Native unified toolbar title |
| Hero VM Name (1 VM) | `.title2` | `22 pt` Semibold | Single line, `.truncationMode(.tail)` |
| Split VM Name (2 VMs) | `.title3` | `17 pt` Semibold | Single line |
| Grid VM Name (3+ VMs) | `.headline` | `15 pt` Semibold | Single line |
| Card Line 2 (Human Status / Clipboard) | `.subheadline` / `.caption` | `12–13 pt` Regular | `.secondary`, calm single line |
| Preview Status Capsule | `.caption2` | `11 pt` Semibold | Frosted pill on preview corner |
| Sheet Section Header | `.subheadline` | `13 pt` Semibold | `.secondary` |

---

## 4. Adaptive Gallery Layout Rules

**Default Window Size**: `1120 × 740 pt` · **Minimum Window Size**: `760 × 540 pt`.

Use a `GeometryReader` providing `(width: W, height: H)` and select the layout strictly by the displayed VM count. Do **not** render any bottom helper/footer caption line in the gallery or hero stage.

### Case 0: Empty State (`count == 0`)
- Vertically & horizontally centered glass card (`maxWidth: 460 pt`, `padding: 32 pt`, `cornerRadius: 22 pt`).
- Clean icon, concise headline (`"Create your first Linux VM"`), one-line description (`"Run isolated ARM64 Linux desktops natively on Apple Silicon."`), and primary `+ New Machine` (`⌘N`) button.
- No drag-and-drop dropzone or bottom footer clutter.

### Case 1: Hero Showcase (`count == 1`)
- **Goal**: Bold, flagship showcase — zero stranded-corner empty space and no bottom footer caption.
- **Sizing Math**:
  - Card width: `cardW = min(W - 96, 860)`.
  - Preview aspect ratio: `16:10`, clamped to `previewH = min((cardW - 20) * 0.625, H - 180)` (minimum `260 pt`).
  - Outer `cornerRadius: 20 pt`, inner preview `cornerRadius: 13 pt`, bezel inset `10 pt`.
  - Centered horizontally and vertically inside the canvas.

### Case 2: Balanced Split (`count == 2`)
- When `W >= 740`: 2 equal columns (`HStack(spacing: 24)`), total stage `maxWidth = min(W - 88, 1140)`, vertically centered.
- Preview aspect ratio `16:10`, `maxHeight: min(H - 210, 360)`.
- Outer `cornerRadius: 18 pt`, inner preview `cornerRadius: 12 pt`, bezel inset `8 pt`.
- Falls back to a single scrollable column when `W < 740`.

### Case 3–4: Balanced Showcase Grid (`count == 3 || count == 4`)
- **If `count == 3` and `W >= 1060`**: Symmetrical 3-column single row (`maxWidth: min(W - 72, 1260)`, `spacing: 20 pt`), vertically centered.
- **If `count == 3` and `W < 1060`**, or **if `count == 4`**: Symmetrical 2-column grid (`maxWidth: min(W - 88, 1080)`, `spacing: 20 pt`), centered vertically when it fits, scrollable otherwise.
- Outer `cornerRadius: 16 pt`, inner preview `cornerRadius: 10 pt`, bezel inset `7 pt`.

### Case 5+: Responsive Multi-Column Gallery (`count >= 5`)
- Top-aligned `ScrollView` with `28 pt` padding.
- `LazyVGrid(columns: [GridItem(.adaptive(minimum: 260, maximum: 340), spacing: 20)], spacing: 20)`.
- Outer `cornerRadius: 16 pt`, inner preview `cornerRadius: 10 pt`, bezel inset `6 pt`.

---

## 5. Simplified VM Card Anatomy

Strictly **at most 2 lines** below the `16:10` desktop thumbnail preview — zero CPU/RAM/disk specs, no `"NAT"`, no `"No Folders"`, and no noisy default security badge strip.

```
┌──────────────────────────────────────────────┐
│  ┌────────────────────────────────────────┐  │  ← 1pt subtle glass rim
│  │ ● Running                    [16:10]   │  │  ← Live/last thumbnail preview
│  │                                        │  │     (or calm placeholder)
│  └────────────────────────────────────────┘  │
│  🐧  Ubuntu Desktop                 [Open] ⋮ │  ← Line 1: Emoji + Name + action/menu
│      Clipboard Off · Shared folder           │  ← Line 2: Calm Clipboard control & exceptions only
└──────────────────────────────────────────────┘
```

### Line-by-Line Card Rules
- **Preview (`16:10`)**:
  - **Running**: Live/recent framebuffer snapshot + subtle top-left `● Running` capsule. Clicking the card opens the VM Console.
  - **Paused**: Gently dimmed snapshot + top-left `⏸ Paused` capsule.
  - **Stopped**: Last captured frame at softened opacity (or a clean, subtle tinted placeholder with centered emoji/icon when never booted yet).
- **Line 1**: Custom emoji + VM Name (`1 line`) + trailing primary action (`Open` / `Resume` / `Start`) and subtle `⋯` menu button.
- **Line 2 (strictly ONE calm, human-useful line)**:
  - Unobtrusive **Clipboard** control/status (toggleable directly when stopped, or clean state indicator when running, reflecting whether Clipboard sharing is On/Off).
  - Only append short exception tags if the user explicitly opted into non-default isolation (e.g., `Shared folder` when folders are mounted, `Offline` when network is disabled, `Mic On` if enabled). Never display `NAT`, `No Folders`, CPU, RAM, or disk size on the card.

---

## 6. Minimal Unified Toolbar

- Native macOS unified toolbar (`.toolbarStyle(.unified)`), strictly following system Light/Dark chrome.
- **No redundant status + filter duplication**: do NOT display both a separate `"N running"` badge and a multi-segment `All / Running / Stopped` picker together. Keep the toolbar calm and minimal:
  - **Leading**: `Vetro` window title.
  - **Search (when multiple VMs exist)**: Native SwiftUI `.searchable(text:prompt:)` integrated directly into the macOS toolbar (never a custom fake search box).
  - **Trailing**: Clean `+ New Machine` (`⌘N`) button (plus at most one optional compact filter menu if helpful when `vms.count >= 5`, without duplicating running counters).

### Card Context Menu (Right-Click / `⋯`)
- `Open Console` / `Start` / `Resume`
- `Pause` (if running)
- `Shut Down` (ACPI) / `Force Stop` (if active)
- ---
- `Settings…` (`⌘,`)
- ---
- `Delete Machine…` (`.destructive`, confirmation sheet showing VM name & disk size)

---

## 7. VM Console View

Clicking a running VM (or starting a stopped VM) transitions smoothly into the **Console View** so Linux GUI apps fill the viewport.

### Minimal Top Toolbar (`44 pt` height, auto-hides in Fullscreen)
- **Leading**: `< Gallery` back button (VM stays running in background), Emoji + VM Name + live status dot.
- **Center**: Compact lifecycle controls — `Pause` / `Resume`, `Shut Down` (ACPI) with menu for `Restart` & `Force Stop`.
- **Trailing**:
  - **ISO Media** (`opticaldiscdrive`): quick Attach / Eject ISO menu.
  - **Security Shield Popover** (`lock.shield.fill` / amber `exclamationmark.shield.fill` when elevated): compact popover summarizing Clipboard, Shared Folders, Microphone, and Network with a shortcut to `Settings…`.
  - **Settings** (`gearshape`) and **Fullscreen** (`⌃⌘F`).

### Display Canvas
- Full-bleed dark backdrop hosting `VZVirtualMachineView` (`capturesSystemKeys = true`, `automaticallyReconfiguresDisplay = true`).
- Subtle centered status overlay only during transient transitions (`Starting…`, `Shutting down…` with `Force Stop` escape hatch).

---

## 8. VM Creation & Settings Sheets (Security-First UX)

Hardware specs (CPU, RAM, disk) and full security controls live cleanly inside these native macOS sheets rather than cluttering gallery cards.

### New Machine Sheet (`520 × 600 pt`)
1. **Identity**: Interactive Emoji Picker (curated Linux/workflow emoji + custom emoji input) + VM Name field.
2. **Boot ISO**: Picker listing ARM64 `.iso` images discovered in Vetro's local ISO directory (`.vetro/isos/`) + `"Choose ISO…"` (`NSOpenPanel`).
3. **Hardware**: Host-bounded CPU cores, Memory (GiB), and Sparse Disk size (GiB).
4. **Security & Isolation** *(expanded by default)*:
   - **Clipboard Sharing**: **OFF** by default (with concise note that Spice guest agent is required if enabled).
   - **Shared Folders**: **None** by default; `"Add Folder…"` defaults to **Read-Only** (`readOnly = true`) with inline path validation from `VetroCore`.
   - **Microphone**: **OFF** by default (audio output ON by default).
   - **Network**: `NAT` *(default)* or `Offline / Isolated` (`.none`).
5. **Footer**: `Cancel` · `Create Machine`.

### VM Settings Sheet (`540 × 560 pt`)
Tabbed inspector (`General`, `Hardware`, `Security & Sharing`, `Media`) showing all hardware allocations, security toggles, ISO attach/eject, and a calm banner when the VM is running (`"Restart machine for hardware or security changes to take effect."`). Destructive `Delete Machine…` lives at the bottom of `General`.

---

## 9. Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘N` | Create New Machine |
| `⌘F` | Focus Native Toolbar Search |
| `Return` | Open / Start Selected VM |
| `⌘,` | Open Settings |
| `⌘W` | Close Console (return to Gallery) or Window |
| `⌃⌘F` | Toggle Fullscreen in Console |
