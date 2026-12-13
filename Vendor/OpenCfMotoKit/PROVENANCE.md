# OpenCfMoto protocol engine

Source: Kevinparra535/opencfmoto-ios, Git tree 43d063e29fa8df249174722e31d6a5831df8c1a5.
License: AGPL-3.0-or-later; original SPDX identifiers, LICENSE, NOTICE and CREDITS retained.

This core-only Swift package is used by the contributor's working 552X EasyConn legacy output.
App/EasyConnLegacyBridge.swift selects the legacy profile only for explicitly selected 552X legacy presets.
Existing vehicle presets continue to use the native engine. Supporting sources and original test fixtures
are retained to keep this dependency reproducible. The package supports iOS 15/macOS 13;
the host application's deployment target is unchanged.
