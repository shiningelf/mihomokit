# MihomoKit

MihomoKit bundles an Arch Linux Mihomo core package, the project's managed configuration template and Geo data, `mihomoctl`, and optional Waybar / Omarchy status-bar integrations behind one interactive entry point.

## Supported systems

The core installer currently targets Arch Linux and x86_64, with pacman and systemd. The CLI works with any Mihomo installation that exposes a loopback REST API. The native status widget targets Omarchy. A generic Waybar module is included as a configuration snippet. KDE and GNOME panel widgets are not included.

## Start

Clone the project and run the menu as your normal desktop user:

```sh
git clone https://github.com/shiningelf/mihomokit.git
cd mihomokit
./install.sh
```

The menu requests administrator access only for system-level Mihomo operations.

## First installation

Choose **Install Mihomo base system**. MihomoKit installs the package, configuration template, GeoIP / GeoSite data and service files from this project. It then asks for the Dashboard/API password twice with hidden input, validates the generated config, enables and starts Mihomo, and waits for the authenticated local API to respond. The installer immediately asks whether to add a subscription; answer `y` to enter its name and URL, or press Enter to skip and add it later from the main menu. The CLI is installed automatically and receives the same credential. The installer offers to download the Dashboard UI after the core is ready.

The core is started with an empty provider list when necessary, so first-time setup does not depend on a subscription already existing. Node selection remains manual.

## Main menu

- **Install Mihomo base system** installs the bundled Arch package and resources, initializes managed config, sets the API password, enables and starts the service, asks whether to add a subscription, installs the CLI, and offers the Dashboard UI download.
- **Add or manage subscriptions** adds, edits, removes, lists, and refreshes providers.
- **Manage running Mihomo** shows service/API status, manually selects a node, changes runtime mode or TUN, validates and reloads config, starts or stops the service, and opens the dashboard.
- **Install / repair mihomoctl and bar integration** installs the CLI and selects the available Omarchy or Waybar integration.
- **Check / update components** checks the core, repository and bundled versions, managed template, Geo data files, CLI, plugin, and API. Individual updates preserve the active config by default.
- **Reset Dashboard / API password** validates and reloads the changed config, then synchronizes the CLI credential.
- **Uninstall Mihomo** removes the package, `/etc/mihomo` configuration/data, and systemd overrides after confirmation. Encrypted subscriptions in `~/.config/mihomokit/` remain for reinstall.

## Updates

For Arch systems, the core updater checks the official `core`, `extra`, and `multilib` package repositories first and uses pacman for a full system upgrade. If Mihomo is not available there, it falls back to the verified package bundled in this project. `scripts/update-core.sh` refreshes that bundled package from the upstream Mihomo release and verifies its published SHA-256 digest before replacing the local package and manifest.

GeoIP / GeoSite updates are requested from the running Mihomo API using the configured Geo sources. Config template updates show a diff, back up the previous managed base template, and leave the active `config.yaml` untouched. CLI and desktop integration updates come from the project Git checkout. The updater refuses to fast-forward while local project edits are present.

## Credentials

The API secret is stored in `/etc/mihomo/kit/api-secret` with root-only permissions. MihomoKit writes the same secret to `~/.config/mihomoctl/config` with mode `600` inside a mode `700` directory. The Dashboard and CLI therefore use one password. Password input is hidden and is not part of shell history.

Subscription URLs are stored separately at `~/.config/mihomokit/subscriptions.cred`, encrypted with the local systemd credential key. MihomoKit migrates old `subscriptions.tsv` entries, verifies the encrypted copy, then removes the plaintext store. The persistent `/etc/mihomo/config.yaml` has URL placeholders only; the URL-bearing runtime config is generated under `/run/mihomokit/` and removed when the service stops. The system service loads its template, API password and encrypted subscriptions through systemd credentials, allowing the service to run as a non-root user without opening the root-only directory. Applying subscription or password changes restarts the service to refresh its credentials. The encrypted subscription file survives Mihomo uninstall/reinstall on the same OS installation. Reinstalling the operating system requires preserving `/var/lib/systemd/credentials.secret` as well, or the subscriptions must be entered again.

## Desktop integration

On Omarchy, MihomoKit installs `integrations/omarchy/user.mihomo` as a native Quickshell widget and enables it on the right side of the bar. The widget displays the selected node, mode, and TUN state. Its card supports manual node selection grouped by subscription in an accordion: the selected node's subscription opens by default, and other subscriptions stay folded until opened. Plugin files are tracked in Git and replaced from the project without creating local backup copies; changed files trigger an Omarchy Shell restart to apply the update.

When Waybar is detected, MihomoKit copies a sample config and stylesheet to `~/.config/mihomokit/waybar`. It does not rewrite the user's Waybar config. Merge the sample module into the active config and add `custom/mihomo` to a module list. The selector uses wofi or rofi if installed, then falls back to a supported terminal with fzf. Other desktop panel integrations are not currently provided, while the CLI remains usable.

## Manual CLI

```text
mihomoctl status
mihomoctl current
mihomoctl nodes
mihomoctl delay
mihomoctl switch
mihomoctl switch 'node name'
mihomoctl dashboard
mihomoctl mode rule|global|direct
mihomoctl tun on|off
mihomoctl waybar
```

Node switching is always manual. Mode and TUN commands change runtime state and may reset after a Mihomo service restart. They do not edit the core configuration.

## Project layout

```text
bin/                  mihomokit menu, mihomoctl, credential initializer
lib/                  privileged core and config operations
config/               managed config template
packages/             bundled Arch x86_64 Mihomo package
resources/             bundled GeoIP and GeoSite data
integrations/omarchy/ native Omarchy plugin
integrations/waybar/  generic Waybar snippet and stylesheet
scripts/              runtime config renderer and bundled-core updater
```
