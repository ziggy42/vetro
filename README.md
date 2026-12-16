# Vetro

Run Linux VMs on macOS, as simple as possible.

* built directly on Apple's [Virtualization framework](https://developer.apple.com/documentation/virtualization)
* includes a CLI designed for humans and agents
* no dependencies
* no background daemons
* ~2 MB download
* Apple Silicon and macOS 26+ only

This is feature complete, for me. If you need more, fork it.

![Vetro Manager and an agent running inside the agents park VM](docs/images/hero.png)

## Install

```bash
brew tap ziggy42/vetro https://github.com/ziggy42/vetro
brew install --cask ziggy42/vetro/vetro
xattr -dr com.apple.quarantine /Applications/Vetro.app
```

Vetro is not signed with an Apple Developer ID (yet?), so macOS may warn on
first launch. `xattr` removes the warning.

## CLI

```console
$ vetro create "agents park" --iso ubuntu-26.04-desktop-arm64.iso --emoji 🤖
$ vetro start 🤖
$ vetro list
NAME            STATE    IP ADDRESS     ID
🤖 agents park  running  192.168.64.16  BE0EFD0B…
🐧 Ubuntu       stopped  -              2F70490F…
$ vetro shell 🤖
```

Add `--json` to any command for machine-readable output. Run `vetro --help`
for everything else, and see the [guest guide](docs/README.md) for serial
console, clipboard, shared folders, and mic setup.

## License

Apache License 2.0. See [LICENSE](LICENSE).
