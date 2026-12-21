# Borepath

A compact SwiftUI app for local SSH port forwarding on macOS 14 or later. Save a tunnel once, then toggle it from the window or menu bar. Borepath uses the system OpenSSH client and has no third-party package dependencies.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Designs/mountain-pass-dark.png">
  <img src="Designs/mountain-pass.png" width="542" alt="Mountain Pass design mockup with two active tunnels, two stopped tunnels and a switch for each">
</picture>

## Install on macOS

Borepath requires **macOS 14 or later**. You don't need Xcode or an Apple Developer account to install it. Choose **Apple menu → About This Mac** to [identify your processor](https://support.apple.com/en-us/116943).

| Your Mac | Download |
| --- | --- |
| **Chip** shows Apple silicon | `Borepath-<version>-arm64.dmg` |
| **Processor** shows Intel | `Borepath-<version>-x86_64.dmg` |
| Unsure or installing on both types | `Borepath-<version>-universal.dmg` |

1. Open **Releases** on this GitHub repository. Under **Assets**, download one DMG and the matching file with `.sha256` appended to its name.
2. Check the download in Terminal. This example uses the Apple silicon build of version 1.0.0. Substitute the exact checksum filename you downloaded.

   ```sh
   cd ~/Downloads
   shasum -a 256 -c Borepath-1.0.0-arm64.dmg.sha256
   ```

   Continue only if the result says `OK`. This checks that the DMG matches the published checksum. It doesn't verify the publisher's identity.
3. Open the DMG, drag **Borepath** onto **Applications**, then eject the disk image.
4. Open **Borepath** from **Applications**.

### First launch without Apple Developer ID signing

Borepath uses an ad hoc signature. It has no Apple Developer ID signature or Apple notarization, so macOS may say it can't verify the developer or check the app for malicious software.

If you trust the source and the checksum matches, use Apple's per-app exception.

1. Dismiss the warning without moving the app to the Trash.
2. Go to **Apple menu → System Settings → Privacy & Security** and scroll to **Security**.
3. Find the message about **Borepath** and click **Open Anyway**. Authenticate if prompted, then confirm **Open**. Future launches of this copy should work normally.

The option is available for [about an hour after the failed launch](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac). If necessary, try opening Borepath again. On a managed Mac, your administrator may restrict this option.

**Stop if macOS reports malware, damage, or that the app will harm your Mac.** Keep Gatekeeper enabled and follow [Apple's advice on opening downloaded apps](https://support.apple.com/en-us/102445).

## Build from source

On a Mac with Xcode 15 or later or the corresponding Command Line Tools, run these commands from the project folder.

```sh
./scripts/build-app.sh
open dist/Borepath.app
```

The default build targets your Mac. Use `./scripts/build-app.sh --universal` for both architectures. For development, open `Package.swift` in Xcode and select the Borepath executable, or run `swift run Borepath`.

Run `./scripts/build-dmg.sh` to build all three DMGs and their individual SHA-256 checksums in `dist/`. The app at `dist/Borepath.app` stays universal. The default version comes from [Info.plist](Resources/Info.plist). To preview a specific release, run `BOREPATH_VERSION=1.2.3 ./scripts/build-dmg.sh`. Only the staged app's version changes.

## Publish a GitHub Release

The [macOS workflow](.github/workflows/macOS.yml) runs Swift tests and checks the app signature and CPU architectures inside each mounted DMG. Branch pushes, pull requests and manual runs produce **Borepath-dmg** with all three images and checksums, plus **Borepath.zip** with the universal app. These runs don't publish a release.

1. Push the project and workflow to GitHub with Actions enabled. Check the **macOS** run for the commit you want to release. You can also use **Actions → macOS → Run workflow** to test packaging.
2. From that commit, create and push a new tag in the form `vMAJOR.MINOR.PATCH`. For the first release, for example, run the following.

   ```sh
   git tag -a v1.0.0 -m "Borepath 1.0.0"
   git push origin v1.0.0
   ```

3. After the tagged build passes, the release job verifies all three checksums and publishes the `arm64`, `x86_64` and `universal` DMGs with their matching `.sha256` files and generated release notes. The tag sets the version inside each app. Use a new version tag for each release.

Only the release job requests `contents: write` for the built-in `GITHUB_TOKEN`. Repository policies must permit this. No personal access token, Apple certificate or signing secrets are required.

## Set up a tunnel

1. Check that you can connect in Terminal. For a new server, verify its host key fingerprint with the server administrator before trusting it. Borepath requires a known host and noninteractive authentication, such as a key loaded in your SSH agent. It has no password prompt.
2. Choose **New Tunnel** or press ⌘N. Enter a name and an SSH host or alias. Leave the user and SSH port blank to inherit your OpenSSH settings.
3. Choose the local port and the destination as seen from the SSH server. Use `127.0.0.1` for a service on the SSH server itself.
4. Choose **Add Tunnel**, then turn on the switch. Use the row’s **•••** menu to copy the local address. Stop the tunnel before editing or deleting it.

For example, to reach PostgreSQL through a server named `bastion`, enter `5433` as the local port, `db.internal` as the destination host, and `5432` as its port. Connect your database client to `127.0.0.1:5433`.

The window fits up to six normal rows before scrolling. You can close it and use the menu bar to manage tunnels. Quitting Borepath stops the SSH processes. Saved tunnels start off on the next launch.

### What the switch means

Borepath starts a separate foreground `/usr/bin/ssh` process per tunnel. It binds its local forward to `127.0.0.1`. A fixed OpenSSH local command signals readiness after authentication and listener setup. An active tunnel means the local listener is ready. The destination is contacted when a client connects. If SSH exits, choose **Details** for its diagnostic and a retry button.

SSH aliases, identity files and jump hosts come from your normal SSH configuration. Use a dedicated alias without additional forwarding directives if you want only the listed forward. OpenSSH also applies forwards configured for that host. See the [OpenSSH configuration reference](https://man.openbsd.org/ssh_config) for details.

Profiles are saved in `~/Library/Application Support/Borepath/tunnels.json`. This file contains names, hosts, users and ports. Borepath never saves passwords or private keys.

## Designs

The SwiftUI app implements **Mountain Pass**. The other three layouts explore different ways to work with the same tunnels. The images are design previews with sample data.

| Design | Main interaction |
| --- | --- |
| [Mountain Pass](Designs/mountain-pass.png) · [Dark appearance](Designs/mountain-pass-dark.png) | See each local and remote address beside its switch |
| [Menu Bar](Designs/menu-bar.png) | Expand a compact row to see its destination |
| [Route Inspector](Designs/route-inspector.png) | Select a tunnel to trace the route through the SSH server |
| [Port Grid](Designs/port-grid.png) | Identify a tunnel by its local port number |

[New Tunnel form](Designs/new-tunnel.png) · [Icon and illustration sources](Artwork/README.md)

## Verification

Run `swift test` for validation, persistence and subprocess lifecycle tests. The core suite also runs on Linux with Swift 6 in Swift 5 language mode.

On a machine with `/usr/sbin/sshd` that supports running a private daemon under the current user, run `BOREPATH_INTEGRATION=1 swift test` to include the loopback integration test. It generates temporary keys, disables shell sessions, and permits only a forward back to its own loopback endpoint. It checks that a conflicting bind fails, bytes traverse the tunnel, and the listener disappears after stopping.

On macOS, also check that the packaged app shows its Dock icon and both header appearances, that closing and reopening the window from the menu bar preserves a running connection, and that ⌘Q releases the local port.
