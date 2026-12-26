# Share Connect

Easily mount network file shares (SMB, SFTP, NFS, WebDAV, FTP) on [Omarchy](https://omarchy.org/) without cluttering your top bar. With the press of a keybinding plus Folio integration, you can quickly connect to auto-discovered servers on your network (or manually specified), and pick the shares you want.

Runs as a native Omarchy Shell overlay with a built-in global shortcut setting, works with any file manager, and includes a one-click [Folio](https://github.com/omacom/folio) sidebar integration that nests shares under each server.

![Share Connect overlay showing discovered LAN servers and server-nested mounted shares](preview.png)

## Why Share Connect?

| Capability | How Share Connect handles it |
| --- | --- |
| **Folio sidebar integration** | One-click toggle in Settings adds a **Network** section to Folio's sidebar with one clean row per server (instead of cluttering the sidebar with dozens of individual shares) and a **Connect…** button. |
| **Server-nested folders** | Mounted shares are grouped under `/run/user/$UID/network/<Server>/<Share>`, so clicking a server in Folio's column view shows all its shares side by side — and every other app and terminal can browse them at the same predictable path. |
| **Global hotkey (built-in)** | Set, change, or clear a global Hyprland shortcut (such as `SUPER + SHIFT + K`) directly inside the panel's Settings view. It backs up `bindings.lua`, validates with Hyprland before keeping changes, and shows up automatically in Omarchy's keybindings cheatsheet (`Super + K`). |
| **Zero bar clutter** | Summonable native Omarchy overlay panel — doesn't take up a permanent slot on your top bar. |
| **Automatic LAN discovery** | Automatically finds SMB (`_smb._tcp`) and SFTP (`_sftp-ssh._tcp`) servers on your network using Avahi (mDNS), or type any address manually. |
| **Auto-list shares & Select All** | Select any SMB server to list all its available shares automatically — no need to remember or manually type share names one by one. Check individual shares, double-click to open one immediately, or hit **Select All** to mount everything in parallel. |
| **Multi-protocol** | Works with **SMB / Samba / NAS**, **SFTP / SSH**, **NFS**, **WebDAV**, and **FTP** — and opens mounted folders in whatever default file manager you use (`xdg-open`). |
| **Fast `.local` NAS mounting** | Resolves IPv4 first so IPv4-only NAS devices (like Synology and TrueNAS) connect in fractions of a second instead of stalling on 5-second-per-share IPv6 mDNS lookups. |
| **Keyring credentials, no root** | Masked inline sign-in inside the same card with a **Remember password** toggle backed by GNOME Keyring. Passwords are never written to config files or command-line arguments, and **no root privileges are required** (everything mounts in user space via GVfs). |
| **In-app cleanup & management** | Unmount single shares or an entire server, forget individual recent servers, or clear recent history, saved shares, and saved SMB keyring passwords right from the Settings (`󰒓`) view. |

## Installation

Install from the [Omarchy Plugin Marketplace](https://omarchyplugins.com/) or add it directly with `omarchy plugin`:

```bash
omarchy plugin add https://github.com/agent2x0r/omarchy-share-connect.git --enable
```

Open Share Connect for the first time:

```bash
omarchy-shell shell summon io.github.agent2x0r.share-connect
```

Once open, click the **Settings (`󰒓`)** icon in the top-right corner of the card to:
1. **Set a global shortcut** (for example `SUPER + SHIFT + K`) — saved directly to `~/.config/hypr/bindings.lua` and immediately visible in `Super + K`.
2. **Enable the Folio sidebar integration** with one toggle (press **`F5`** in Folio to see the new **Network** section).

*(Prefer to configure manually? Add `o.bind("SUPER + SHIFT + K", "Share Connect", "omarchy-shell shell summon io.github.agent2x0r.share-connect")` to `~/.config/hypr/bindings.lua`, or copy `folio-plugin/share-connect` to `~/.local/share/folio/plugins/share-connect` with `0755` permissions on the folder and scripts.)*

## Managing & Clearing Saved Settings

You can manage everything directly inside **Share Connect**:
- **Unmount or remove shares:** In **Saved & Mounted**, use the eject (`󰇪`) or trash (`󰆴`) icons on any individual share or on the server header to act on the whole server at once.
- **Forget recent servers:** Click `×` next to any entry under **Recent**, or clear all of them in **Settings (`󰒓`)**.
- **Clear saved passwords:** Click **Clear** next to **Saved SMB passwords** in **Settings (`󰒓`)**, or run `secret-tool clear protocol smb server <host>` from a terminal.

Under the hood:
- Saved servers and shares live in `~/.config/share-connect/servers.json` (`0600` permissions — hostnames and URIs only, never passwords).
- Passwords live in your desktop keyring (`org.gnome.keyring.NetworkPassword`) managed by GVfs.
- Server-nested share folders live in `/run/user/$UID/network/<Server>/<Share>` (ephemeral `tmpfs`, cleaned automatically on unmount or reboot).

## Dependencies

Most of these ship with Omarchy by default:

- `python` + `python-gobject` (native GVfs mounting via `Gio`)
- `gvfs`, `gvfs-smb` (plus `gvfs-nfs` / `gvfs-dav` if you mount NFS or WebDAV)
- `smbclient` (for listing SMB server shares)
- `avahi` (`avahi-browse`, optional — enables automatic LAN server discovery)
- `libsecret` (`secret-tool`, optional — lets Settings list and clear saved SMB passwords)
- `xdg-utils` (`xdg-open`, opens mounted folders when summoned standalone)
- `jq` (only needed if you enable the optional Folio sidebar companion)

## Removal

```bash
omarchy plugin remove io.github.agent2x0r.share-connect
rm -rf ~/.local/share/folio/plugins/share-connect
```

To also remove saved server history and any Hyprland shortcut you added:
- Delete `~/.config/share-connect`
- Remove the `Share Connect` line from `~/.config/hypr/bindings.lua` (or click **Clear** in Settings before uninstalling)

## License

[MIT](LICENSE)
