#!/usr/bin/env python3
"""Backend helper for Share Connect (discovery, SMB share listing, GVfs mounting, server nesting)."""

import concurrent.futures
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.parse

PLUGIN_DIR = os.path.dirname(os.path.abspath(__file__))
XDG_CONFIG_HOME = os.environ.get("XDG_CONFIG_HOME", os.path.expanduser("~/.config"))
XDG_DATA_HOME = os.environ.get("XDG_DATA_HOME", os.path.expanduser("~/.local/share"))
HYPR_BINDINGS_PATH = os.path.join(XDG_CONFIG_HOME, "hypr", "bindings.lua")
FOLIO_PLUGIN_ID = "share-connect"
FOLIO_PLUGIN_DEST = os.path.join(XDG_DATA_HOME, "folio", "plugins", FOLIO_PLUGIN_ID)
FOLIO_PLUGIN_SRC = os.path.join(PLUGIN_DIR, "folio-plugin", FOLIO_PLUGIN_ID)
FOLIO_OWNER_MARKER = ".share-connect-managed"
CONFIG_DIR = os.path.join(XDG_CONFIG_HOME, "share-connect")
CONFIG_PATH = os.path.join(CONFIG_DIR, "servers.json")
LEGACY_CONFIG_PATHS = (
    os.path.join(XDG_CONFIG_HOME, "network-shares", "servers.json"),
    os.path.join(XDG_CONFIG_HOME, "folio", "network-servers.json"),
)
RUNTIME_DIR = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
GVFS_DIR = os.path.join(RUNTIME_DIR, "gvfs")
NETWORK_ROOT = os.path.join(RUNTIME_DIR, "network")


def _import_gio():
    import gi

    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib

    return Gio, GLib


def read_config():
    for path in (CONFIG_PATH, *LEGACY_CONFIG_PATHS):
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                return {
                    "recent_servers": list(data.get("recent_servers") or []),
                    "shares": list(data.get("shares") or []),
                }
        except Exception:
            pass
    return {"recent_servers": [], "shares": []}


def write_config(cfg):
    os.makedirs(CONFIG_DIR, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".servers.", dir=CONFIG_DIR)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(cfg, f, indent=2)
            f.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, CONFIG_PATH)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def record_recent(cfg, host):
    if not host:
        return
    rec = [host] + [h for h in cfg.get("recent_servers", []) if h.lower() != host.lower()]
    cfg["recent_servers"] = rec[:12]


def server_display_name(host):
    h = (host or "").strip()
    if h.lower().endswith(".local"):
        h = h[:-6]
    return h or "Server"


MAX_DISCOVERED_SERVERS = 64
MAX_LISTED_SHARES = 200
MAX_LABEL_LEN = 128


def is_valid_host(host):
    """Validate hostname or IPv4/IPv6 literal (rejects control chars, whitespace, path/shell chars, leading '-')."""
    if not host or len(host) > 253:
        return False
    if host.startswith("-"):
        return False
    return bool(re.match(r"^[A-Za-z0-9._:\[\]-]+$", host))


def safe_folder_name(name):
    cleaned = re.sub(r"[/\\\x00:\r\n]+", "_", (name or "").strip()).lstrip(".")
    cleaned = cleaned[:MAX_LABEL_LEN]
    if not cleaned or cleaned in (".", ".."):
        return "Share"
    return cleaned


def server_dir_path(host):
    root = os.path.abspath(NETWORK_ROOT)
    candidate = os.path.abspath(os.path.join(root, safe_folder_name(server_display_name(host))))
    if os.path.dirname(candidate) != root:
        return os.path.join(root, "Server")
    return candidate


def mount_key(uri):
    """Normalized identity tuple (scheme, host_lower, share_path_lower) ignoring user@/trailing slash/case."""
    try:
        p = urllib.parse.urlsplit(uri or "")
        scheme = (p.scheme or "").lower()
        host = (p.hostname or "").lower()
        path = urllib.parse.unquote((p.path or "").strip("/")).lower()
        return (scheme, host, path)
    except Exception:
        return ("", (uri or "").lower(), "")


def list_gvfs_entries_fast():
    """List directory entry names in gvfsd-fuse root (in-memory, never touches remote servers)."""
    if not os.path.isdir(GVFS_DIR):
        return []
    try:
        return os.listdir(GVFS_DIR)
    except OSError:
        return []


def match_gvfs_entry(share_obj, gvfs_entries):
    """Find matching /run/user/$UID/gvfs/<entry> path without doing any remote I/O."""
    scheme = (share_obj.get("scheme") or "").lower()
    host = (share_obj.get("host") or "").lower()
    mount_ip = (share_obj.get("mount_ip") or "").lower()
    share = (share_obj.get("share") or "").strip("/").lower()
    enc_share = urllib.parse.quote(share, safe="").lower()
    host_short = host[:-6] if host.endswith(".local") else host

    host_tokens = set()
    for h in (host, mount_ip, f"{host_short}.local" if host_short else "", host_short):
        if h:
            host_tokens.add(h)

    for entry in gvfs_entries:
        low = entry.lower()
        if scheme == "smb":
            if not low.startswith("smb-share:"):
                continue
            host_ok = any(
                (f"server={ht}," in low or low.endswith(f"server={ht}"))
                for ht in host_tokens
            )
            share_ok = (f"share={share}," in low or low.endswith(f"share={share}")
                        or f"share={enc_share}," in low or low.endswith(f"share={enc_share}"))
            if host_ok and share_ok:
                return os.path.join(GVFS_DIR, entry)
        elif scheme == "sftp":
            if low.startswith("sftp:") and any(f"host={ht}" in low for ht in host_tokens):
                return os.path.join(GVFS_DIR, entry)
        elif scheme == "nfs":
            if low.startswith("nfs:") and any(f"host={ht}" in low for ht in host_tokens):
                return os.path.join(GVFS_DIR, entry)
        elif scheme in ("dav", "davs"):
            if low.startswith("dav:") and any(f"host={ht}" in low for ht in host_tokens):
                return os.path.join(GVFS_DIR, entry)
        elif scheme in ("ftp", "ftps"):
            if low.startswith("ftp:") and any(f"host={ht}" in low for ht in host_tokens):
                return os.path.join(GVFS_DIR, entry)
    return ""


def parse_gvfs_smb_entry(entry):
    """Parse 'smb-share:server=nas.local,share=media,user=alice' -> (server, share) or (None, None)."""
    if not entry.startswith("smb-share:"):
        return None, None
    kv = {}
    for part in entry[len("smb-share:"):].split(","):
        if "=" in part:
            k, v = part.split("=", 1)
            kv[k.lower()] = urllib.parse.unquote(v)
    server = kv.get("server")
    share = kv.get("share")
    if server and share:
        return server, share
    return None, None


def sync_server_symlinks(host, mounted_map):
    """
    Ensure /run/user/$UID/network/<Server>/ contains clean symlinks for every mounted share.
    mounted_map: dict of { share_label: gvfs_local_path }
    Returns the server directory path if at least one symlink exists, else "".
    """
    root_abs = os.path.abspath(NETWORK_ROOT)
    gvfs_prefix = os.path.abspath(GVFS_DIR) + os.sep
    sdir = server_dir_path(host)
    if os.path.dirname(os.path.abspath(sdir)) != root_abs:
        return ""

    if not mounted_map:
        if os.path.isdir(sdir) and not os.path.islink(sdir):
            try:
                shutil.rmtree(sdir)
            except OSError:
                pass
        return ""

    os.makedirs(root_abs, mode=0o700, exist_ok=True)
    os.makedirs(sdir, mode=0o700, exist_ok=True)
    desired = {}
    for label, target_path in mounted_map.items():
        if not target_path:
            continue
        target_abs = os.path.abspath(target_path)
        if not target_abs.startswith(gvfs_prefix):
            continue
        link_name = safe_folder_name(label)
        desired[link_name] = target_abs

    # Remove stale symlinks that are no longer mounted
    try:
        for existing in os.listdir(sdir):
            full = os.path.join(sdir, existing)
            if existing not in desired:
                try:
                    if os.path.islink(full):
                        os.unlink(full)
                except OSError:
                    pass
    except OSError:
        pass

    # Create or update symlinks
    for link_name, target_path in desired.items():
        full = os.path.join(sdir, link_name)
        try:
            if os.path.islink(full):
                if os.readlink(full) == target_path:
                    continue
                os.unlink(full)
            elif os.path.exists(full):
                continue
            os.symlink(target_path, full)
        except OSError:
            pass

    return sdir


def list_active_mounts():
    Gio, _ = _import_gio()
    mounts = []
    try:
        vm = Gio.VolumeMonitor.get()
        for m in vm.get_mounts():
            root = m.get_root()
            if not root:
                continue
            uri = root.get_uri() or ""
            scheme = urllib.parse.urlsplit(uri).scheme.lower()
            if scheme not in ("smb", "sftp", "nfs", "dav", "davs", "ftp", "ftps"):
                continue
            mounts.append(
                {
                    "uri": uri.rstrip("/"),
                    "name": m.get_name() or uri,
                    "path": root.get_path() or "",
                    "scheme": scheme,
                }
            )
    except Exception:
        pass
    return mounts


def decode_avahi_name(raw):
    out = bytearray()
    i = 0
    n = len(raw)
    while i < n:
        if raw[i] == "\\" and i + 3 < n and raw[i + 1 : i + 4].isdigit():
            val = int(raw[i + 1 : i + 4])
            if 0 <= val <= 255:
                out.append(val)
                i += 4
                continue
        if raw[i] == "\\" and i + 1 < n:
            out.extend(raw[i + 1].encode("utf-8"))
            i += 2
            continue
        out.extend(raw[i].encode("utf-8"))
        i += 1
    return out.decode("utf-8", errors="replace").strip()


def _browse_one(svc_type, proto):
    try:
        proc = subprocess.run(
            ["avahi-browse", "-t", "-r", "-p", svc_type],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=2.5,
        )
        return proto, proc.stdout
    except Exception:
        return proto, ""


def discover_avahi():
    my_host = socket.gethostname().lower()
    results = []
    seen = set()

    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        futs = [
            pool.submit(_browse_one, "_smb._tcp", "smb"),
            pool.submit(_browse_one, "_sftp-ssh._tcp", "sftp"),
        ]
        outputs = [f.result() for f in futs]

    for proto, stdout in outputs:
        for line in stdout.splitlines():
            parts = line.split(";")
            if len(parts) < 9 or parts[0] != "=":
                continue
            ip_proto = parts[2]
            if ip_proto not in ("IPv4", "IPv6"):
                continue
            svc_name = decode_avahi_name(parts[3])[:MAX_LABEL_LEN]
            host = parts[6].strip()
            ip = parts[7].strip()
            if not is_valid_host(host):
                continue
            if ip and not is_valid_host(ip):
                ip = ""
            low = host.lower()
            short = low[:-6] if low.endswith(".local") else low
            if short == my_host or low == my_host:
                continue
            key = (proto, low)
            if key in seen:
                if ip_proto == "IPv4" and ip:
                    for item in results:
                        if item["scheme"] == proto and item["host"].lower() == low:
                            item["ip"] = ip
                continue
            if len(results) >= MAX_DISCOVERED_SERVERS:
                continue
            seen.add(key)
            results.append(
                {
                    "host": host,
                    "name": svc_name or host,
                    "ip": ip,
                    "scheme": proto,
                }
            )

    results.sort(key=lambda x: (0 if x["scheme"] == "smb" else 1, x["host"].lower()))
    return results


def cmd_folio_poll():
    """Fast, zero-network-I/O poll for Folio's Network sidebar (groups shares under each server)."""
    cfg = read_config()
    gvfs_entries = list_gvfs_entries_fast()

    # Group saved shares by server host (case-insensitive)
    servers_order = []
    servers_map = {}
    matched_gvfs_entries = set()

    for s in cfg["shares"]:
        uri = (s.get("uri") or "").strip()
        if not uri:
            continue
        host = (s.get("host") or "").strip()
        if not host:
            host = urllib.parse.urlsplit(uri).hostname or uri
        key = host.lower()
        if key not in servers_map:
            servers_order.append(key)
            servers_map[key] = {"host": host, "shares": []}
        servers_map[key]["shares"].append(s)

    # Track which gvfs entries match saved shares so we can also surface active ad-hoc SMB mounts
    for key in servers_order:
        for s in servers_map[key]["shares"]:
            gpath = match_gvfs_entry(s, gvfs_entries)
            if gpath:
                matched_gvfs_entries.add(os.path.basename(gpath))

    # Also group any active mounted GVfs SMB shares not yet in saved config
    for entry in gvfs_entries:
        if entry in matched_gvfs_entries:
            continue
        srv, sh = parse_gvfs_smb_entry(entry)
        if not srv or not sh:
            continue
        # Match against an existing saved server by host or mount_ip
        target_key = None
        for k in servers_order:
            if k == srv.lower() or any((s.get("mount_ip") or "").lower() == srv.lower() for s in servers_map[k]["shares"]):
                target_key = k
                break
        if target_key is None:
            target_key = srv.lower()
            servers_order.append(target_key)
            servers_map[target_key] = {"host": srv, "shares": []}
        servers_map[target_key]["shares"].append(
            {
                "uri": f"smb://{srv}/{urllib.parse.quote(sh, safe='')}",
                "scheme": "smb",
                "host": servers_map[target_key]["host"],
                "mount_ip": srv if re.match(r"^\d+\.\d+\.\d+\.\d+$", srv) else "",
                "share": sh,
                "label": sh,
            }
        )

    items = []
    active_server_dirs = set()

    for key in servers_order:
        group = servers_map[key]
        host = group["host"]
        shares = group["shares"]
        display = server_display_name(host)
        schemes = sorted({(s.get("scheme") or "smb").upper() for s in shares})
        proto_str = "/".join(schemes)

        mounted_map = {}
        for s in shares:
            gpath = match_gvfs_entry(s, gvfs_entries)
            if gpath:
                label = s.get("label") or s.get("share") or display
                mounted_map[label] = gpath

        total = len(shares)
        mounted_count = len(mounted_map)

        # Single non-SMB root share (e.g. sftp://box/) can open directly via Folio's native mount
        if total == 1 and (shares[0].get("scheme") or "").lower() != "smb":
            s = shares[0]
            items.append(
                {
                    "id": f"server:{key}",
                    "name": display,
                    "icon": "server.svg",
                    "subtitle": "Connected" if mounted_count else proto_str,
                    "details": [
                        ["Server", host],
                        ["Protocol", proto_str],
                        ["Address", s.get("uri", "")],
                        ["Status", "Connected" if mounted_count else "Not connected"],
                    ],
                    "open": {"mount": s.get("uri", "")},
                }
            )
            continue

        # SMB (or multi-share) server: nest mounted shares as symlinks under /run/user/$UID/network/<Server>/
        sdir = sync_server_symlinks(host, mounted_map)
        if sdir:
            active_server_dirs.add(os.path.basename(sdir))

        if mounted_count == total and sdir:
            open_action = {"path": sdir}
            subtitle = f"{mounted_count} connected" if total > 1 else "Connected"
            status_str = f"{mounted_count} of {total} connected"
        else:
            open_action = {"run": ["./open-server", host]}
            if mounted_count > 0:
                subtitle = f"{mounted_count}/{total} connected"
                status_str = f"{mounted_count} of {total} connected"
            else:
                subtitle = f"{total} shares" if total > 1 else proto_str
                status_str = "Not connected"

        share_names = ", ".join((s.get("label") or s.get("share") or "") for s in shares[:6])
        if total > 6:
            share_names += f" (+{total - 6} more)"

        items.append(
            {
                "id": f"server:{key}",
                "name": display,
                "icon": "server.svg",
                "subtitle": subtitle,
                "details": [
                    ["Server", host],
                    ["Protocol", proto_str],
                    ["Shares", share_names],
                    ["Status", status_str],
                ],
                "open": open_action,
            }
        )

    # Clean up empty/removed server symlink dirs in NETWORK_ROOT
    if os.path.isdir(NETWORK_ROOT):
        try:
            for d in os.listdir(NETWORK_ROOT):
                if d not in active_server_dirs:
                    full = os.path.join(NETWORK_ROOT, d)
                    if os.path.isdir(full):
                        shutil.rmtree(full, ignore_errors=True)
        except OSError:
            pass

    items.append(
        {
            "id": "__connect__",
            "name": "Connect…",
            "icon": "connect.svg",
            "subtitle": "SMB, SFTP, NFS, WebDAV",
            "details": [
                ["Action", "Browse server shares or manage connections"],
                ["Servers", str(len(servers_order))],
            ],
            "open": {"run": ["./connect"]},
        }
    )

    return {"items": items}


def cmd_discover():
    cfg = read_config()
    discovered = discover_avahi()
    mounts = list_active_mounts()
    mounts_by_key = {mount_key(m["uri"]): m for m in mounts}

    host_aliases = {}
    for d in discovered:
        h = (d.get("host") or "").lower()
        ip = (d.get("ip") or "").lower()
        if h and ip:
            host_aliases.setdefault(h, set()).add(ip)
            host_aliases.setdefault(ip, set()).add(h)

    def find_mount_for_uri(uri):
        k = mount_key(uri)
        if k in mounts_by_key:
            return mounts_by_key[k]
        scheme, host, path = k
        for alias in host_aliases.get(host, ()):
            ak = (scheme, alias, path)
            if ak in mounts_by_key:
                return mounts_by_key[ak]
        return None

    saved = []
    matched_mount_keys = set()
    for s in cfg["shares"]:
        uri = (s.get("uri") or "").rstrip("/")
        if not uri:
            continue
        m = find_mount_for_uri(uri)
        if m:
            matched_mount_keys.add(mount_key(m["uri"]))
        saved.append(
            {
                "uri": uri,
                "mountUri": m["uri"] if m else uri,
                "host": s.get("host", ""),
                "share": s.get("share", ""),
                "scheme": s.get("scheme", "smb"),
                "label": s.get("label") or s.get("share") or s.get("host") or uri,
                "mounted": m is not None,
                "path": m["path"] if m else "",
                "ephemeral": False,
            }
        )

    for m in mounts:
        mk = mount_key(m["uri"])
        if mk not in matched_mount_keys:
            parsed = urllib.parse.urlsplit(m["uri"])
            saved.append(
                {
                    "uri": m["uri"],
                    "mountUri": m["uri"],
                    "host": parsed.hostname or "",
                    "share": urllib.parse.unquote(parsed.path.strip("/")),
                    "scheme": m["scheme"],
                    "label": m["name"],
                    "mounted": True,
                    "path": m["path"],
                    "ephemeral": True,
                }
            )

    # Group saved & mounted shares under their server
    grouped_order = []
    grouped_map = {}
    for item in saved:
        host = item["host"] or item["uri"]
        k = host.lower()
        if k not in grouped_map:
            grouped_order.append(k)
            grouped_map[k] = {
                "host": host,
                "name": server_display_name(host),
                "scheme": item["scheme"],
                "shares": [],
                "mountedCount": 0,
                "savedCount": 0,
                "folderPath": "",
            }
        g = grouped_map[k]
        g["shares"].append(item)
        if item["mounted"]:
            g["mountedCount"] += 1
        if not item["ephemeral"]:
            g["savedCount"] += 1

    saved_servers = []
    for k in grouped_order:
        g = grouped_map[k]
        mounted_map = {s["label"]: s["path"] for s in g["shares"] if s["mounted"] and s["path"]}
        if g["scheme"] == "smb" or len(g["shares"]) > 1:
            g["folderPath"] = sync_server_symlinks(g["host"], mounted_map)
        elif g["shares"] and g["shares"][0]["mounted"]:
            g["folderPath"] = g["shares"][0]["path"]
        saved_servers.append(g)

    return {
        "status": "ok",
        "discovered": discovered,
        "recent": cfg["recent_servers"],
        "saved": saved,
        "savedServers": saved_servers,
        "shortcut": _find_shortcut_in_bindings(_plugin_id_from_manifest()),
    }


def parse_smbclient_disk_shares(stdout_text):
    shares = []
    seen = set()
    for line in stdout_text.splitlines():
        parts = line.split("|", 2)
        if len(parts) < 2 or parts[0] != "Disk":
            continue
        name = parts[1].strip()[:MAX_LABEL_LEN]
        comment = (parts[2].strip() if len(parts) > 2 else "")[:MAX_LABEL_LEN]
        if not name or name.endswith("$"):
            continue
        if name.lower() in seen:
            continue
        seen.add(name.lower())
        shares.append({"name": name, "comment": comment})
        if len(shares) >= MAX_LISTED_SHARES:
            break
    shares.sort(key=lambda s: s["name"].lower())
    return shares


def clean_smb_stderr(stderr_text):
    lines = []
    for line in (stderr_text or "").splitlines():
        s = line.strip()
        if not s or "Can't load /etc/samba/smb.conf" in s:
            continue
        lines.append(s)
    return " ".join(lines)


def resolve_ipv4_fast(host):
    """Resolve host to IPv4 only (avoids 5s mDNS AAAA negative-cache stall on IPv4-only .local NASes)."""
    if not host:
        return host
    try:
        infos = socket.getaddrinfo(host, 445, socket.AF_INET, socket.SOCK_STREAM)
        if infos:
            return infos[0][4][0]
    except Exception:
        pass
    return host


def run_smbclient_list(host, user="", password="", domain="", guest=False):
    if not is_valid_host(host):
        return [], False, True, "Invalid server address."
    authfile = None
    target_addr = resolve_ipv4_fast(host)
    if not is_valid_host(target_addr):
        return [], False, True, "Invalid server address."
    try:
        cmd = [
            "smbclient",
            "--configfile=/dev/null",
            "--option=client min protocol=SMB2",
            "--option=name resolve order=host",
            "--use-kerberos=off",
            "-p", "445",
            "-t", "6",
            "-g", "-L", f"//{target_addr}",
        ]
        if guest or not user:
            cmd.append("-N")
        else:
            auth_dir = RUNTIME_DIR if os.path.isdir(RUNTIME_DIR) else None
            fd, authfile = tempfile.mkstemp(prefix=".smb-auth.", dir=auth_dir)
            os.chmod(authfile, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                if "\\" in user and not domain:
                    domain, user = user.split("\\", 1)
                safe_domain = domain.replace("\r", "").replace("\n", "")
                safe_user = user.replace("\r", "").replace("\n", "")
                safe_pass = password.replace("\r", "").replace("\n", "")
                if safe_domain:
                    f.write(f"domain={safe_domain}\n")
                f.write(f"username={safe_user}\n")
                f.write(f"password={safe_pass}\n")
            cmd.extend(["-A", authfile])

        proc = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10)
        shares = parse_smbclient_disk_shares(proc.stdout)
        err_clean = clean_smb_stderr(proc.stderr)
        combined_err = (proc.stderr + "\n" + proc.stdout).upper()
        auth_err = any(
            tok in combined_err
            for tok in (
                "NT_STATUS_LOGON_FAILURE",
                "NT_STATUS_ACCESS_DENIED",
                "NT_STATUS_WRONG_PASSWORD",
                "NT_STATUS_ACCOUNT_RESTRICTION",
                "NT_STATUS_ACCOUNT_LOCKED_OUT",
                "NT_STATUS_PASSWORD_EXPIRED",
                "NT_STATUS_NO_SUCH_USER",
                "NT_STATUS_LOGON_TYPE_NOT_GRANTED",
            )
        )
        conn_err = (not auth_err) and (
            proc.returncode != 0
            or any(
                tok in combined_err
                for tok in (
                    "NT_STATUS_UNSUCCESSFUL",
                    "NT_STATUS_CONNECTION_REFUSED",
                    "NT_STATUS_HOST_UNREACHABLE",
                    "NT_STATUS_IO_TIMEOUT",
                    "NT_STATUS_BAD_NETWORK_NAME",
                    "NT_STATUS_NOT_FOUND",
                    "NT_STATUS_CONNECTION_RESET",
                )
            )
        )
        return shares, auth_err, conn_err, err_clean
    except subprocess.TimeoutExpired as exc:
        partial = exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        shares = parse_smbclient_disk_shares(partial)
        if shares:
            return shares, False, False, ""
        return [], False, True, f"Timed out connecting to {host}."
    finally:
        if authfile:
            try:
                os.unlink(authfile)
            except OSError:
                pass


def gio_browse_smb_shares(host, user=""):
    """Try listing shares via GVfs smb-browse (uses saved GNOME Keyring credentials)."""
    candidates = [host]
    ipv4 = resolve_ipv4_fast(host)
    if ipv4 and ipv4.lower() != host.lower():
        candidates.append(ipv4)

    for candidate in candidates:
        try:
            auth = f"{urllib.parse.quote(user, safe='')}@{candidate}" if user else candidate
            proc = subprocess.run(
                ["gio", "list", f"smb://{auth}/"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=3,
            )
            if proc.returncode != 0:
                continue
            shares = []
            for line in proc.stdout.splitlines():
                name = line.strip()
                if name and not name.endswith("$"):
                    shares.append({"name": name, "comment": ""})
            if shares:
                shares.sort(key=lambda s: s["name"].lower())
                return shares
        except Exception:
            continue
    return []


def cmd_list_shares(req):
    host = (req.get("host") or "").strip()
    user = (req.get("user") or "").strip()
    password = req.get("password") or ""
    domain = (req.get("domain") or "").strip()
    guest = bool(req.get("guest"))

    if not host or not is_valid_host(host):
        return {"status": "error", "error": "Invalid server address."}

    cfg = read_config()
    host_names = {host.lower()}
    resolved_ip = resolve_ipv4_fast(host)
    if resolved_ip:
        host_names.add(resolved_ip.lower())

    saved_for_host = {
        (s.get("share") or "").lower()
        for s in cfg["shares"]
        if (s.get("scheme") or "").lower() == "smb"
        and (s.get("host") or "").lower() in host_names
    }
    mounts = list_active_mounts()
    mounted_shares = set()
    for m in mounts:
        if m["scheme"] == "smb":
            p = urllib.parse.urlsplit(m["uri"])
            if (p.hostname or "").lower() in host_names:
                mounted_shares.add(urllib.parse.unquote(p.path.strip("/")).lower())

    def annotate(share_list):
        out = []
        for s in share_list:
            low = s["name"].lower()
            out.append(
                {
                    "name": s["name"],
                    "comment": s.get("comment", ""),
                    "saved": low in saved_for_host,
                    "mounted": low in mounted_shares,
                }
            )
        return out

    record_recent(cfg, host)
    write_config(cfg)

    if guest or not user:
        shares, auth_err, conn_err, raw_err = run_smbclient_list(host, guest=True)
        if shares:
            return {"status": "ok", "host": host, "shares": annotate(shares)}
        if not guest:
            gio_shares = gio_browse_smb_shares(host)
            if gio_shares:
                return {"status": "ok", "host": host, "shares": annotate(gio_shares)}
        if auth_err:
            if guest:
                return {"status": "auth_required", "error": "Guest access is not allowed on this server."}
            return {"status": "auth_required", "error": ""}
        if conn_err:
            detail = f" ({raw_err})" if raw_err else ""
            return {"status": "error", "error": f"Could not connect to {host}{detail}"}
        return {"status": "auth_required", "error": ""}

    shares, auth_err, conn_err, raw_err = run_smbclient_list(
        host, user=user, password=password, domain=domain, guest=False
    )
    if shares:
        return {"status": "ok", "host": host, "user": user, "shares": annotate(shares)}
    if auth_err:
        if "ACCOUNT_LOCKED_OUT" in raw_err.upper():
            return {"status": "auth_required", "error": "Account is locked on server."}
        if "PASSWORD_EXPIRED" in raw_err.upper():
            return {"status": "auth_required", "error": "Password has expired on server."}
        return {"status": "auth_required", "error": "Invalid username or password."}
    if conn_err:
        detail = f" ({raw_err})" if raw_err else ""
        return {"status": "error", "error": f"Could not connect to {host}{detail}"}
    return {"status": "ok", "host": host, "user": user, "shares": []}


def _make_mount_op(Gio, state, user="", password="", domain="", remember=True, guest=False):
    op = Gio.MountOperation()

    def on_ask_password(mount_op, message, default_user, default_domain, flags):
        state["attempts"] += 1
        if state["attempts"] > 1:
            state["auth_failed"] = True
            mount_op.reply(Gio.MountOperationResult.ABORTED)
            return

        if guest:
            if flags & Gio.AskPasswordFlags.ANONYMOUS_SUPPORTED:
                mount_op.set_anonymous(True)
                mount_op.reply(Gio.MountOperationResult.HANDLED)
                return
            state["needs_auth"] = True
            mount_op.reply(Gio.MountOperationResult.ABORTED)
            return

        if not user and not password:
            state["needs_auth"] = True
            mount_op.reply(Gio.MountOperationResult.ABORTED)
            return

        eff_user = user
        eff_domain = domain
        if "\\" in eff_user and not eff_domain:
            eff_domain, eff_user = eff_user.split("\\", 1)

        if flags & Gio.AskPasswordFlags.NEED_USERNAME:
            mount_op.set_username(eff_user or default_user or "")
        if flags & Gio.AskPasswordFlags.NEED_DOMAIN:
            mount_op.set_domain(eff_domain or default_domain or "WORKGROUP")
        if flags & Gio.AskPasswordFlags.NEED_PASSWORD:
            mount_op.set_password(password)
        if flags & Gio.AskPasswordFlags.SAVING_SUPPORTED:
            mount_op.set_password_save(
                Gio.PasswordSave.PERMANENTLY if remember else Gio.PasswordSave.FOR_SESSION
            )
        mount_op.reply(Gio.MountOperationResult.HANDLED)

    def on_ask_question(mount_op, message, choices):
        # Fail closed on untrusted host-key or confirmation prompts (prevents silent SFTP MITM)
        state["host_key_prompt"] = (message or "").strip()
        mount_op.reply(Gio.MountOperationResult.ABORTED)

    op.connect("ask-password", on_ask_password)
    op.connect("ask-question", on_ask_question)
    return op


def fast_mount_uri(uri):
    """
    For .local SMB URIs, swap the hostname to its resolved IPv4 (13ms) for the actual GVfs mount call
    so libsmbclient skips the 5-second-per-share IPv6 AAAA negative-cache stall.
    Returns (mount_uri, resolved_ip).
    """
    try:
        p = urllib.parse.urlsplit(uri)
        scheme = (p.scheme or "").lower()
        host = p.hostname or ""
        if scheme == "smb" and host.lower().endswith(".local"):
            ip = resolve_ipv4_fast(host)
            if ip and ip != host:
                netloc = ip
                if p.username:
                    user_enc = urllib.parse.quote(urllib.parse.unquote(p.username), safe="")
                    netloc = f"{user_enc}@{netloc}"
                if p.port:
                    netloc = f"{netloc}:{p.port}"
                fast = urllib.parse.urlunsplit((p.scheme, netloc, p.path, p.query, p.fragment))
                return fast, ip
    except Exception:
        pass
    return uri, ""


def mount_batch(uris, user="", password="", domain="", remember=True, guest=False, timeout_sec=10):
    """Mount a list of URIs concurrently in one GLib.MainLoop. Returns dict {orig_uri: result_dict}."""
    Gio, GLib = _import_gio()
    results = {}
    pending = []

    # Check active GVfs mounts by normalized (scheme, host/ip, share) so we never create duplicate mounts
    active_by_key = {}
    for m in list_active_mounts():
        if m.get("path"):
            active_by_key[mount_key(m["uri"])] = m["path"]

    for orig_uri in uris:
        m_uri, m_ip = fast_mount_uri(orig_uri)
        existing = active_by_key.get(mount_key(m_uri)) or active_by_key.get(mount_key(orig_uri)) or ""
        if not existing:
            for check_uri in (m_uri, orig_uri):
                gp = Gio.File.new_for_uri(check_uri).get_path()
                if gp and os.path.isdir(gp):
                    existing = gp
                    break
        if existing:
            results[orig_uri] = {"status": "ok", "path": existing, "uri": orig_uri, "mount_ip": m_ip}
        else:
            pending.append((orig_uri, m_uri, m_ip, Gio.File.new_for_uri(m_uri)))

    if not pending:
        return results

    loop = GLib.MainLoop()
    remaining = [len(pending)]
    # Keep strong references to every MountOperation, Cancellable, and timeout ID until loop exits!
    keep_alive = []
    timeout_ids = []

    for orig_uri, m_uri, m_ip, gfile in pending:
        state = {
            "status": "error",
            "error": "Mount failed.",
            "attempts": 0,
            "needs_auth": False,
            "auth_failed": False,
            "uri": orig_uri,
            "mount_ip": m_ip,
        }
        op = _make_mount_op(Gio, state, user=user, password=password, domain=domain, remember=remember, guest=guest)
        cancellable = Gio.Cancellable()
        timed_out = [False]
        keep_alive.extend([op, cancellable, gfile])

        def make_timeout(canc, flag):
            def on_to():
                flag[0] = True
                canc.cancel()
                return False

            return on_to

        tid = GLib.timeout_add_seconds(timeout_sec, make_timeout(cancellable, timed_out))
        timeout_ids.append((tid, timed_out))

        def make_cb(u, st, t_id, t_flag):
            def on_done(source, result):
                if not t_flag[0]:
                    t_flag[0] = True
                    GLib.source_remove(t_id)
                try:
                    source.mount_enclosing_volume_finish(result)
                    local_path = source.get_path() or ""
                    if local_path:
                        st["status"] = "ok"
                        st["path"] = local_path
                    else:
                        st["status"] = "error"
                        st["error"] = "Mounted, but GVfs provided no local folder."
                except GLib.Error as err:
                    if err.matches(Gio.io_error_quark(), Gio.IOErrorEnum.ALREADY_MOUNTED):
                        local_path = source.get_path() or ""
                        if local_path:
                            st["status"] = "ok"
                            st["path"] = local_path
                        else:
                            st["status"] = "error"
                            st["error"] = err.message
                    elif st.get("host_key_prompt"):
                        st["status"] = "error"
                        st["error"] = "Unknown SSH host key — verify the host first (e.g. via ssh) before mounting."
                    elif st["auth_failed"]:
                        st["status"] = "auth_required"
                        st["error"] = "Invalid username or password."
                    elif st["needs_auth"]:
                        st["status"] = "auth_required"
                        st["error"] = ""
                    elif err.matches(Gio.io_error_quark(), Gio.IOErrorEnum.CANCELLED):
                        st["status"] = "error"
                        st["error"] = "Connection timed out."
                    else:
                        st["status"] = "error"
                        st["error"] = err.message or "Could not mount share."
                finally:
                    results[u] = st
                    remaining[0] -= 1
                    if remaining[0] <= 0:
                        loop.quit()

            return on_done

        gfile.mount_enclosing_volume(Gio.MountMountFlags.NONE, op, cancellable, make_cb(orig_uri, state, tid, timed_out))

    loop.run()
    for tid, t_flag in timeout_ids:
        if not t_flag[0]:
            GLib.source_remove(tid)

    return results


def _rebuild_server_symlinks_for_host(cfg, host):
    mounts = list_active_mounts()
    mounts_by_key = {mount_key(m["uri"]): m for m in mounts}
    resolved_ip = resolve_ipv4_fast(host)
    mounted_map = {}
    for s in cfg["shares"]:
        if (s.get("host") or "").lower() != host.lower():
            continue
        uri = s.get("uri") or ""
        m = mounts_by_key.get(mount_key(uri))
        if not m and resolved_ip:
            scheme, _, path = mount_key(uri)
            m = mounts_by_key.get((scheme, resolved_ip.lower(), path))
        if not m and s.get("mount_ip"):
            scheme, _, path = mount_key(uri)
            m = mounts_by_key.get((scheme, s["mount_ip"].lower(), path))
        if m and m["path"]:
            label = s.get("label") or s.get("share") or host
            mounted_map[label] = m["path"]
    return sync_server_symlinks(host, mounted_map)


def cmd_mount(req):
    targets = req.get("targets") or []
    user = (req.get("user") or "").strip()
    password = req.get("password") or ""
    domain = (req.get("domain") or "").strip()
    remember = bool(req.get("remember", True))
    guest = bool(req.get("guest", False))

    if not targets:
        return {"status": "error", "error": "No shares selected."}

    # Probe the first target alone first so bad credentials never trigger N failed logins (e.g. Synology auto-block)
    first_uri = (targets[0].get("uri") or "").strip()
    first_res = mount_batch(
        [first_uri],
        user=user,
        password=password,
        domain=domain,
        remember=remember,
        guest=guest,
        timeout_sec=10,
    ).get(first_uri, {"status": "error", "error": "Mount failed."})

    if first_res["status"] == "auth_required":
        return first_res

    all_results = {first_uri: first_res}

    # Mount any remaining targets concurrently now that auth is verified
    if len(targets) > 1:
        rest_uris = [(t.get("uri") or "").strip() for t in targets[1:] if (t.get("uri") or "").strip()]
        if rest_uris:
            rest_results = mount_batch(
                rest_uris,
                user=user,
                password=password,
                domain=domain,
                remember=remember,
                guest=guest,
                timeout_sec=12,
            )
            all_results.update(rest_results)

    cfg = read_config()
    mounted_items = []
    errors = []
    touched_hosts = set()

    for t in targets:
        uri = (t.get("uri") or "").strip()
        scheme = (t.get("scheme") or "smb").lower()
        host = (t.get("host") or "").strip()
        share = (t.get("share") or "").strip()
        label = (t.get("label") or share or host or uri).strip()

        res = all_results.get(uri, {"status": "error", "error": "Mount failed."})
        if res["status"] == "ok":
            mounted_items.append((t, res.get("path") or ""))
            if host:
                record_recent(cfg, host)
                touched_hosts.add(host)
            mk = mount_key(uri)
            cfg["shares"] = [s for s in cfg["shares"] if mount_key(s.get("uri") or "") != mk]
            cfg["shares"].append(
                {
                    "uri": uri,
                    "scheme": scheme,
                    "host": host,
                    "mount_ip": res.get("mount_ip") or "",
                    "share": share,
                    "label": label,
                }
            )
        else:
            errors.append(f"{label}: {res.get('error', 'Mount failed')}")

    write_config(cfg)

    if not mounted_items:
        return {"status": "error", "error": "; ".join(errors) or "Could not mount share."}

    # Build server symlink folders for touched SMB / multi-share hosts
    server_dirs = {}
    for h in touched_hosts:
        sdir = _rebuild_server_symlinks_for_host(cfg, h)
        if sdir:
            server_dirs[h.lower()] = sdir

    # Choose the cleanest destination folder for Folio:
    # - Multiple shares selected on one server -> open the server folder showing all nested shares!
    # - Single SMB share -> open its symlink inside the server folder (so parent column is the server!)
    # - Single non-SMB share -> open its local GVfs path directly
    first_target, first_gvfs_path = mounted_items[0]
    first_host = (first_target.get("host") or "").strip()
    first_scheme = (first_target.get("scheme") or "smb").lower()
    first_label = (first_target.get("label") or first_target.get("share") or first_host).strip()

    open_path = first_gvfs_path
    if first_host and first_host.lower() in server_dirs:
        sdir = server_dirs[first_host.lower()]
        if len(mounted_items) > 1:
            open_path = sdir
        elif first_scheme == "smb":
            candidate = os.path.join(sdir, safe_folder_name(first_label))
            open_path = candidate if os.path.exists(candidate) else sdir

    if len(mounted_items) == 1:
        notice = f"Connected to {first_label}"
    else:
        notice = f"Connected to {len(mounted_items)} shares on {server_display_name(first_host)}"
    if errors:
        notice += f" ({len(errors)} failed)"

    return {
        "status": "ok",
        "path": open_path,
        "notice": notice,
        "mounted": [t.get("label") or t.get("share") for t, _ in mounted_items],
        "errors": errors,
    }


def cmd_mount_server(req):
    """Mount all saved shares for a server (used when clicking a server row in Folio's sidebar)."""
    host = (req.get("host") or "").strip()
    if not host:
        return {"status": "error", "error": "Missing server host."}
    cfg = read_config()
    targets = [s for s in cfg["shares"] if (s.get("host") or "").lower() == host.lower()]
    if not targets:
        return {"status": "error", "error": f"No saved shares for {host}."}

    res = cmd_mount(
        {
            "targets": targets,
            "user": req.get("user", ""),
            "password": req.get("password", ""),
            "domain": req.get("domain", ""),
            "remember": req.get("remember", True),
            "guest": req.get("guest", False),
        }
    )
    if res["status"] == "ok":
        # Clicking a server row always lands on the server folder (showing all its shares)
        sdir = server_dir_path(host)
        if os.path.isdir(sdir) and (len(targets) > 1 or (targets[0].get("scheme") or "").lower() == "smb"):
            res["path"] = sdir
    return res


def _unmount_uris(uris):
    Gio, GLib = _import_gio()
    if not uris:
        return {"status": "ok", "unmounted": 0}

    vm = Gio.VolumeMonitor.get()
    all_mounts = vm.get_mounts()
    to_unmount = []
    seen_roots = set()

    for uri in uris:
        mount = None
        try:
            mount = Gio.File.new_for_uri(uri).find_enclosing_mount(None)
        except GLib.Error:
            tk = mount_key(uri)
            for m in all_mounts:
                r = m.get_root()
                if r and mount_key(r.get_uri()) == tk:
                    mount = m
                    break
        if mount is not None:
            r = mount.get_root()
            ruri = (r.get_uri() if r else uri).lower()
            if ruri not in seen_roots:
                seen_roots.add(ruri)
                to_unmount.append(mount)

    if not to_unmount:
        return {"status": "error", "error": "Share is not currently mounted."}

    loop = GLib.MainLoop()
    cancellable = Gio.Cancellable()
    remaining = [len(to_unmount)]
    errors = []
    unmounted = [0]

    for m in to_unmount:
        def on_done(source, result):
            try:
                source.unmount_with_operation_finish(result)
                unmounted[0] += 1
            except GLib.Error as err:
                errors.append(err.message)
            finally:
                remaining[0] -= 1
                if remaining[0] <= 0:
                    loop.quit()

        m.unmount_with_operation(Gio.MountUnmountFlags.NONE, None, cancellable, on_done)

    timed_out = [False]

    def on_timeout():
        timed_out[0] = True
        cancellable.cancel()
        return False

    timeout_id = GLib.timeout_add_seconds(10, on_timeout)
    loop.run()
    if not timed_out[0]:
        GLib.source_remove(timeout_id)

    if unmounted[0] > 0:
        return {"status": "ok", "unmounted": unmounted[0], "errors": errors}
    return {"status": "error", "error": "; ".join(errors) or "Could not unmount."}


def cmd_unmount(req):
    uri = (req.get("uri") or "").strip()
    if not uri:
        return {"status": "error", "error": "Missing URI."}
    res = _unmount_uris([uri])
    host = urllib.parse.urlsplit(uri).hostname or ""
    if host:
        _rebuild_server_symlinks_for_host(read_config(), host)
    return res


def cmd_unmount_server(req):
    host = (req.get("host") or "").strip()
    if not host:
        return {"status": "error", "error": "Missing server host."}
    host_names = {host.lower()}
    resolved_ip = resolve_ipv4_fast(host)
    if resolved_ip:
        host_names.add(resolved_ip.lower())
    cfg = read_config()
    for s in cfg["shares"]:
        if (s.get("host") or "").lower() in host_names and s.get("mount_ip"):
            host_names.add(s["mount_ip"].lower())

    uris = []
    for m in list_active_mounts():
        p = urllib.parse.urlsplit(m["uri"])
        if (p.hostname or "").lower() in host_names:
            uris.append(m["uri"])
    for s in cfg["shares"]:
        if (s.get("host") or "").lower() in host_names and s.get("uri"):
            uris.append(s["uri"])
    res = _unmount_uris(uris)
    sync_server_symlinks(host, {})
    return res


def cmd_remove(req):
    uri = (req.get("uri") or "").strip()
    if not uri:
        return {"status": "error", "error": "Missing URI."}
    cfg = read_config()
    tk = mount_key(uri)
    host = ""
    kept = []
    for s in cfg["shares"]:
        if mount_key(s.get("uri") or "") == tk:
            host = s.get("host") or host
        else:
            kept.append(s)
    cfg["shares"] = kept
    write_config(cfg)
    if host:
        _rebuild_server_symlinks_for_host(cfg, host)
    return {"status": "ok"}


def cmd_remove_server(req):
    host = (req.get("host") or "").strip()
    if not host:
        return {"status": "error", "error": "Missing server host."}
    cfg = read_config()
    cfg["shares"] = [s for s in cfg["shares"] if (s.get("host") or "").lower() != host.lower()]
    write_config(cfg)
    sync_server_symlinks(host, {})
    return {"status": "ok"}


def _plugin_id_from_manifest():
    try:
        with open(os.path.join(PLUGIN_DIR, "manifest.json"), "r", encoding="utf-8") as f:
            data = json.load(f)
        pid = (data.get("id") or "").strip()
        if pid:
            return pid
    except Exception:
        pass
    return os.path.basename(PLUGIN_DIR)


def _find_shortcut_in_bindings(plugin_id):
    if not os.path.isfile(HYPR_BINDINGS_PATH):
        return ""
    try:
        with open(HYPR_BINDINGS_PATH, "r", encoding="utf-8") as f:
            lines = f.readlines()
    except OSError:
        return ""

    # Match o.bind("KEY", ..., "omarchy-shell shell summon <plugin_id>")
    pat = re.compile(r'^\s*o\.(?:bind|rebind)\(\s*"([^"]+)"\s*,.*omarchy-shell\s+shell\s+(?:summon|toggle)\s+([^\s"\']+)')
    for line in lines:
        if line.lstrip().startswith("--"):
            continue
        m = pat.match(line)
        if not m:
            continue
        bound_id = m.group(2)
        if bound_id == plugin_id or bound_id.endswith(".share-connect") or bound_id.endswith(".connect-server"):
            return m.group(1).strip()
    return ""


def _list_smb_keyring_entries():
    if not shutil.which("secret-tool"):
        return []
    try:
        proc = subprocess.run(
            ["secret-tool", "search", "--all", "protocol", "smb"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=3,
        )
    except Exception:
        return []

    entries = []
    cur = {}
    for raw in (proc.stdout + "\n" + proc.stderr).splitlines():
        line = raw.strip()
        if line.startswith("[/"):
            if cur.get("server"):
                entries.append(cur)
            cur = {"protocol": "smb", "server": "", "user": ""}
        elif line.startswith("attribute.server ="):
            cur["server"] = line.split("=", 1)[1].strip()
        elif line.startswith("attribute.user ="):
            cur["user"] = line.split("=", 1)[1].strip()
    if cur.get("server"):
        entries.append(cur)

    # Deduplicate by (server, user)
    seen = set()
    uniq = []
    for e in entries:
        k = (e["server"].lower(), e["user"].lower())
        if k not in seen:
            seen.add(k)
            uniq.append(e)
    return uniq


def _is_owned_folio_plugin(dest):
    """Verify dest is a real directory (not a symlink) explicitly managed by Share Connect."""
    if not dest or os.path.islink(dest) or not os.path.isdir(dest):
        return False
    manifest_path = os.path.join(dest, "manifest.json")
    marker_path = os.path.join(dest, FOLIO_OWNER_MARKER)
    if (
        os.path.islink(manifest_path)
        or not os.path.isfile(manifest_path)
        or os.path.islink(marker_path)
        or not os.path.isfile(marker_path)
    ):
        return False
    try:
        with open(marker_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return isinstance(data, dict) and data.get("managedBy") == FOLIO_PLUGIN_ID
    except Exception:
        return False


def cmd_settings_info(req):
    plugin_id = (req.get("pluginId") or "").strip() or _plugin_id_from_manifest()
    cfg = read_config()
    keyring_entries = _list_smb_keyring_entries()
    return {
        "status": "ok",
        "pluginId": plugin_id,
        "shortcut": _find_shortcut_in_bindings(plugin_id),
        "bindingsPath": HYPR_BINDINGS_PATH,
        "folioAvailable": os.path.isfile(os.path.join(FOLIO_PLUGIN_SRC, "manifest.json")),
        "folioInstalled": _is_owned_folio_plugin(FOLIO_PLUGIN_DEST),
        "savedCount": len(cfg.get("shares") or []),
        "recentCount": len(cfg.get("recent_servers") or []),
        "keyringCount": len(keyring_entries),
        "keyringEntries": keyring_entries,
    }


def cmd_set_shortcut(req):
    plugin_id = (req.get("pluginId") or "").strip() or _plugin_id_from_manifest()
    if not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]*$", plugin_id):
        return {"status": "error", "error": "Invalid plugin ID."}

    raw_key = (req.get("shortcut") or "").strip()
    shortcut = ""
    if raw_key:
        # Normalize spaces around + and validate against safe Hyprland key token characters
        parts = [p.strip().upper() for p in raw_key.split("+") if p.strip()]
        if not parts:
            return {"status": "error", "error": "Enter a shortcut like SUPER + SHIFT + K."}
        for p in parts:
            if not re.match(r"^[A-Za-z0-9_]+$", p):
                return {"status": "error", "error": f"Invalid key token: {p}"}
        shortcut = " + ".join(parts)

    os.makedirs(os.path.dirname(HYPR_BINDINGS_PATH), exist_ok=True)
    orig_text = ""
    if os.path.isfile(HYPR_BINDINGS_PATH):
        with open(HYPR_BINDINGS_PATH, "r", encoding="utf-8") as f:
            orig_text = f.read()
        backup_path = f"{HYPR_BINDINGS_PATH}.bak.{int(time.time())}"
        shutil.copy2(HYPR_BINDINGS_PATH, backup_path)
    else:
        backup_path = ""

    # Remove any previous Share Connect binding line
    bind_pat = re.compile(r'^\s*o\.(?:bind|rebind)\(.*omarchy-shell\s+shell\s+(?:summon|toggle)\s+([^\s"\']+)')
    new_lines = []
    for line in orig_text.splitlines():
        m = bind_pat.match(line)
        if m and (m.group(1) == plugin_id or m.group(1).endswith(".share-connect") or m.group(1).endswith(".connect-server")):
            continue
        new_lines.append(line)

    if shortcut:
        while new_lines and new_lines[-1].strip() == "":
            new_lines.pop()
        if new_lines:
            new_lines.append("")
        new_lines.append(
            f'o.bind("{shortcut}", "Share Connect", "omarchy-shell shell summon {plugin_id}")'
        )

    new_text = "\n".join(new_lines) + ("\n" if new_lines else "")
    with open(HYPR_BINDINGS_PATH, "w", encoding="utf-8") as f:
        f.write(new_text)

    # Reload Hyprland and check for config errors; roll back if anything failed
    if shutil.which("hyprctl"):
        subprocess.run(["hyprctl", "reload"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
        err_proc = subprocess.run(["hyprctl", "configerrors"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
        cfg_err = (err_proc.stdout or "").strip()
        if cfg_err:
            if backup_path and os.path.isfile(backup_path):
                shutil.copy2(backup_path, HYPR_BINDINGS_PATH)
                subprocess.run(["hyprctl", "reload"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5)
            return {"status": "error", "error": f"Hyprland rejected shortcut: {cfg_err}"}

    return {"status": "ok", "shortcut": shortcut}


def cmd_toggle_folio(req):
    enable = bool(req.get("enable"))
    dest = FOLIO_PLUGIN_DEST
    dest_exists = os.path.lexists(dest)
    dest_owned = _is_owned_folio_plugin(dest)

    if enable:
        if not os.path.isfile(os.path.join(FOLIO_PLUGIN_SRC, "manifest.json")):
            return {"status": "error", "error": "Bundled Folio companion plugin not found."}

        # Preserve any existing plugin or custom directory not owned by Share Connect
        if dest_exists and not dest_owned:
            return {
                "status": "error",
                "error": f"Existing plugin at {dest} is not managed by Share Connect; refusing to overwrite it.",
            }

        parent = os.path.dirname(dest)
        os.makedirs(parent, exist_ok=True)
        # Ensure Folio's strict non-group-writable permissions on parent directories
        for d in (os.path.dirname(parent), parent):
            try:
                os.chmod(d, 0o755)
            except OSError:
                pass

        # Prepare the full replacement in a sibling staging directory before switching into place
        staging = tempfile.mkdtemp(prefix=".share-connect-stage.", dir=parent)
        backup = ""
        try:
            shutil.copytree(FOLIO_PLUGIN_SRC, staging, dirs_exist_ok=True, symlinks=False)
            marker_path = os.path.join(staging, FOLIO_OWNER_MARKER)
            with open(marker_path, "w", encoding="utf-8") as f:
                json.dump({"managedBy": FOLIO_PLUGIN_ID, "version": 1}, f)
                f.write("\n")

            os.chmod(staging, 0o755)
            for name in os.listdir(staging):
                p = os.path.join(staging, name)
                if os.path.isdir(p):
                    os.chmod(p, 0o755)
                elif name in ("poll", "connect", "open-server"):
                    os.chmod(p, 0o755)
                else:
                    os.chmod(p, 0o644)

            if not _is_owned_folio_plugin(staging):
                raise RuntimeError("Staged Folio plugin failed verification.")

            if dest_exists:
                backup = os.path.join(parent, f".share-connect-prev.{os.getpid()}.{int(time.time() * 1000)}")
                os.rename(dest, backup)
                try:
                    os.rename(staging, dest)
                    staging = ""
                except Exception:
                    # Roll back previous installation so destination is never left missing
                    if os.path.lexists(backup) and not os.path.lexists(dest):
                        os.rename(backup, dest)
                        backup = ""
                    raise
                shutil.rmtree(backup, ignore_errors=True)
                backup = ""
            else:
                os.rename(staging, dest)
                staging = ""

            return {"status": "ok", "folioInstalled": True}
        except Exception as exc:
            if staging and os.path.lexists(staging):
                shutil.rmtree(staging, ignore_errors=True)
            if backup and os.path.lexists(backup) and not os.path.lexists(dest):
                try:
                    os.rename(backup, dest)
                except OSError:
                    pass
            return {"status": "error", "error": f"Could not install Folio plugin: {exc}"}
    else:
        if not dest_exists:
            return {"status": "ok", "folioInstalled": False}
        if not dest_owned:
            return {
                "status": "error",
                "error": f"Existing plugin at {dest} is not managed by Share Connect; refusing to remove it.",
            }
        shutil.rmtree(dest)
        return {"status": "ok", "folioInstalled": False}


def cmd_remove_recent(req):
    host = (req.get("host") or "").strip()
    if not host:
        return {"status": "error", "error": "Missing server host."}
    cfg = read_config()
    cfg["recent_servers"] = [h for h in cfg["recent_servers"] if h.lower() != host.lower()]
    write_config(cfg)
    return {"status": "ok"}


def cmd_clear_recent():
    cfg = read_config()
    cfg["recent_servers"] = []
    write_config(cfg)
    return {"status": "ok"}


def cmd_clear_saved():
    cfg = read_config()
    hosts = {(s.get("host") or "").strip() for s in cfg.get("shares") or [] if s.get("host")}
    cfg["shares"] = []
    write_config(cfg)
    for h in hosts:
        sync_server_symlinks(h, {})
    return {"status": "ok"}


def cmd_clear_keyring(req):
    if not shutil.which("secret-tool"):
        return {"status": "error", "error": "secret-tool is not installed."}
    server = (req.get("server") or "").strip()
    if server:
        if not is_valid_host(server):
            return {"status": "error", "error": "Invalid server name."}
        subprocess.run(
            ["secret-tool", "clear", "--", "protocol", "smb", "server", server],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=5,
        )
        return {"status": "ok", "cleared": 1}

    entries = _list_smb_keyring_entries()
    cleared = 0
    for e in entries:
        srv = e.get("server") or ""
        if not srv or not is_valid_host(srv):
            continue
        subprocess.run(
            ["secret-tool", "clear", "--", "protocol", "smb", "server", srv],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=5,
        )
        cleared += 1
    return {"status": "ok", "cleared": cleared}


def _safe_ipc_write(path, content):
    """Write only to a non-symlink file inside an owner-only 0700 share-connect-ipc.* dir in XDG_RUNTIME_DIR."""
    if not path:
        return False
    runtime_real = os.path.realpath(RUNTIME_DIR)
    parent = os.path.dirname(os.path.abspath(path))
    parent_real = os.path.realpath(parent)
    base_dir = os.path.basename(parent_real)
    fname = os.path.basename(path)
    if (
        os.path.dirname(parent_real) != runtime_real
        or not base_dir.startswith("share-connect-ipc.")
        or fname not in ("result.json", "done")
    ):
        return False
    try:
        st = os.lstat(parent_real)
        if st.st_uid != os.getuid() or (st.st_mode & 0o077) != 0:
            return False
        flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(os.path.join(parent_real, fname), flags, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        return True
    except OSError:
        return False


def cmd_write_ipc(req):
    rf = (req.get("resultFile") or "").strip()
    df = (req.get("doneFile") or "").strip()
    res = req.get("result")
    wrote_res = False
    wrote_done = False
    if rf and res is not None:
        wrote_res = _safe_ipc_write(rf, json.dumps(res))
    if df:
        wrote_done = _safe_ipc_write(df, "1")
    return {"status": "ok", "wroteResult": wrote_res, "wroteDone": wrote_done}


def main():
    if len(sys.argv) < 2:
        print(json.dumps({"status": "error", "error": "Missing command"}))
        sys.exit(1)

    cmd = sys.argv[1]
    if cmd == "folio-poll":
        out = cmd_folio_poll()
    elif cmd == "discover":
        out = cmd_discover()
    else:
        raw_in = sys.stdin.readline().strip()
        req = json.loads(raw_in) if raw_in else {}
        if cmd == "list-shares":
            out = cmd_list_shares(req)
        elif cmd == "mount":
            out = cmd_mount(req)
        elif cmd == "mount-server":
            out = cmd_mount_server(req)
        elif cmd == "unmount":
            out = cmd_unmount(req)
        elif cmd == "unmount-server":
            out = cmd_unmount_server(req)
        elif cmd == "remove":
            out = cmd_remove(req)
        elif cmd == "remove-server":
            out = cmd_remove_server(req)
        elif cmd == "settings-info":
            out = cmd_settings_info(req)
        elif cmd == "set-shortcut":
            out = cmd_set_shortcut(req)
        elif cmd == "toggle-folio":
            out = cmd_toggle_folio(req)
        elif cmd == "remove-recent":
            out = cmd_remove_recent(req)
        elif cmd == "clear-recent":
            out = cmd_clear_recent()
        elif cmd == "clear-saved":
            out = cmd_clear_saved()
        elif cmd == "clear-keyring":
            out = cmd_clear_keyring(req)
        elif cmd == "write-ipc":
            out = cmd_write_ipc(req)
        else:
            out = {"status": "error", "error": f"Unknown command: {cmd}"}

    print(json.dumps(out))


if __name__ == "__main__":
    main()
