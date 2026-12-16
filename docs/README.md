# Vetro Guest Guide

## Serial Console (`vetro shell`)

`vetro shell` attaches over the virtual serial console (`hvc0`), so it works
even on offline/isolated VMs. To leave a serial session without stopping the
VM:

* Press `Enter`, then `~`, then `.` — follows
  [OpenSSH escape sequences](https://man.openbsd.org/ssh#ESCAPE_CHARACTERS) and
  works on every keyboard layout.
* On layouts where `]` is a direct key, `Ctrl-]` also detaches immediately.

`Ctrl-C` and `Ctrl-D` are forwarded directly to the guest rather than closing
the local terminal connection.

## Getting a Nicer Shell

### Resize & colors over serial (`hvc0`)

Apple's `Virtualization.framework` serial console does not forward terminal
window resizes automatically. If text wraps early or tools look cramped, run
inside the guest:

```bash
export TERM=xterm-256color
resize
```

If `resize` is not installed, set dimensions manually (run `stty size` on macOS
to check your rows and columns):

```bash
stty rows <R> cols <C>
```

### Serial login prompt

If `vetro shell` connects to a blank screen with no login prompt, make sure the
guest has a serial getty enabled on `hvc0` (on systemd guests, enable
`serial-getty@hvc0`):

```bash
sudo systemctl enable --now serial-getty@hvc0
```

### Full-featured terminal via SSH

If you need automatic window resizing, truecolor, or multiple concurrent
sessions, consider setting up SSH in the guest and connecting to the IP shown by
`vetro list`.

## Clipboard Sharing

* Stop the VM and enable **Settings → Sharing → Clipboard**, or run
  `vetro set <vm> --clipboard`.
* Install and enable
  [`spice-vdagent`](https://gitlab.freedesktop.org/spice/linux/vd_agent) inside
  the guest using its package manager.

## Shared Folders (VirtioFS)

* Stop the VM and add host folders under **Settings → Sharing → Shared Folders**
  (folders default to Read-Only).
* On Linux guests with VirtioFS support (Linux 5.4+), mount the `vetro` tag
  exported by Vetro:

```bash
sudo mkdir -p /mnt/vetro
sudo mount -t virtiofs vetro /mnt/vetro
```

* To auto-mount on boot in Linux, add this line to `/etc/fstab`:

```text
vetro /mnt/vetro virtiofs defaults,nofail 0 0
```

## Microphone Input

* Stop the VM and enable **Settings → Sound → Microphone**, or run
  `vetro set <vm> --mic`.
* Vetro requests macOS microphone permission when starting a machine with
  microphone input enabled. Because Vetro is ad-hoc signed, updating the app
  changes its code signature and macOS can silently revoke the previous grant;
  toggle Vetro off and back on in **System Settings → Privacy & Security →
  Microphone**, or reset it once with:

```bash
tccutil reset Microphone io.github.ziggy42.vetro
```

* If the guest sees the input device but records silence, check that capture is
  unmuted in the guest (for example via `wpctl status` or `alsamixer`).

## Installer ISO

Vetro inspects ISO 9660 headers and warns upfront if an image is `x86_64` or
32-bit `x86` — only `arm64` / `aarch64` images boot on Apple Silicon.

Most OS installers switch boot order to the virtual disk automatically. If the
guest boots back into the installer after installation finishes, eject the
installer image in **Settings** or with `vetro set <vm> --eject-iso`.
