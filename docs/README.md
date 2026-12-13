# Vetro Guest Guide

Quick, copy-paste-ready tips for ARM64 Linux guests running in Vetro.

## Detaching from `vetro shell` / `vetro run`

To leave a serial session cleanly without stopping the VM (in `vetro shell`) or
to trigger a clean stop (in `vetro run`):

- Press **`Enter`**, then **`~`**, then **`.`** — works on every keyboard
  layout, just like SSH.
- On US keyboards, **`Ctrl-]`** also detaches immediately.

`Ctrl-C` and `Ctrl-D` are forwarded directly to Linux rather than closing the
local terminal connection.

## Getting a Nicer Shell

### Resize & colors over serial (`hvc0`)

Apple's `Virtualization.framework` serial console does not forward terminal
window resizes automatically. If text wraps early or tools look cramped, run
inside the guest:

```bash
export TERM=xterm-256color
resize
```

If `resize` isn't installed (`xterm` package), set dimensions manually (run
`stty size` in a macOS terminal to check your rows and columns):

```bash
stty rows <R> cols <C>
```

### Enable serial login on Linux Desktop images

Server images enable `hvc0` automatically. On Ubuntu Desktop and other desktop
images, enable the serial login prompt once inside the guest:

```bash
sudo systemctl enable --now serial-getty@hvc0
```

### Full-featured terminal via SSH (live resize)

For automatic window resizing, truecolor, and multiple tabs, install SSH in the
guest and connect over Vetro's NAT network:

```bash
# Inside the guest (Ubuntu / Debian)
sudo apt update && sudo apt install -y openssh-server
```

Then grab the VM's IP on macOS and connect:

```bash
vetro list
ssh <user>@<ip>
```

## Clipboard Sharing

1. Stop the VM and enable **Settings → Sharing → Clipboard**, or run:
   ```bash
   vetro set <vm> --clipboard
   ```
2. On Linux Desktop guests, install and start `spice-vdagent`:
   ```bash
   sudo apt install -y spice-vdagent
   ```

## Shared Folders (VirtioFS)

1. Stop the VM and add host folders under **Settings → Sharing → Shared
   Folders** (folders default to **Read-Only**).
2. Mount them inside the guest:
   ```bash
   sudo mkdir -p /mnt/shared
   sudo mount -t virtiofs vetro /mnt/shared
   ```
3. *(Optional)* Auto-mount on boot by adding this line to `/etc/fstab`:
   ```text
   vetro /mnt/shared virtiofs defaults,nofail 0 0
   ```

## Ejecting the Installer ISO

After finishing OS installation, eject the ISO so the VM boots straight from
its disk:

- **GUI**: Open **Settings → Details → Installer Image** and click **Eject**.
- **CLI**:
  ```bash
  vetro set <vm> --eject-iso
  ```
