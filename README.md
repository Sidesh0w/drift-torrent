# Drift Torrent

![Drift Torrent Transfers window](assets/drift-torrent-main.png)

[Download the latest release](../../releases/latest)

A SwiftUI macOS torrent client using a separate libtorrent engine process.

The app supports a default download folder, global download and upload limits, a seed ratio limit, and automatic removal of completed torrents. Removal keeps downloaded files. Existing transfers retain their original download folder.

The bundle targets Apple Silicon and macOS 26 or later. The engine requires libtorrent 2.1, Boost headers, and OpenSSL. The bundled libraries are libtorrent 2.1.3 and OpenSSL 4.1.1. License notices are in Licenses.

App.swift contains the interface and engine connection. Engine.cpp contains the engine process. MakeIcon.swift draws the flat icon. The dependency and relocation scripts record the original packaging approach and require path and version adjustments in another build environment.
