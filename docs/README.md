# Vetro Guest Guide

## Detaching from `vetro shell` / `vetro run`

To leave a serial session cleanly without stopping the VM (in `vetro shell`) or
to trigger a clean stop (in `vetro run`):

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
sessions, consider setting up SSH in the guest (prefer key-based authentication
and keep in mind that exposing SSH increases the guest's attack surface) and
connecting to the IP shown by `vetro list`.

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
sudo mkdir -p /mnt/shared
sudo mount -t virtiofs vetro /mnt/shared
```

* To auto-mount on boot in Linux, add this line to `/etc/fstab`:

```text
vetro /mnt/shared virtiofs defaults,nofail 0 0
```

## Installer ISO

Most OS installers switch boot order to the virtual disk automatically. If the
guest boots back into the installer after installation finishes, eject the
installer image in **Settings** or with `vetro set <vm> --eject-iso`.
