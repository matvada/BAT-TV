#!/usr/bin/env python3
"""Regression gate for the OM6 SwiftUI overlay.

Checks that the controls remain bounded to a viewport even when BLE diagnostic
content grows. Mathematical geometry is also tested by a compiled Swift helper.
A physical iPhone test is still required for final usability approval.
"""
from pathlib import Path
import re

root = Path(__file__).resolve().parents[1]
osmo = (root / "iPhone/COURTSIDE/OsmoBeta.swift").read_text()
view = (root / "iPhone/COURTSIDE/ContentView.swift").read_text()
project = (root / "iPhone/BAT-tv.xcodeproj/project.pbxproj").read_text()

begin = osmo.index("struct OsmoBetaPanel: View")
end = osmo.index("private enum OsmoPreviewGeometry", begin)
panel = osmo[begin:end]

def require(ok: bool, message: str):
    if not ok:
        raise AssertionError(message)

# Explicit fixed header MUST precede ScrollView, so it remains accessible
# even after the BLE candidate list and status strings grow unexpectedly.
header = panel.find(".accessibilityIdentifier(\"om6-fixed-header\")")
scroll = panel.find("ScrollView(.vertical)")
close = panel.find('Button(expanded ? "Chiudi ×" : "Apri")')
stop = panel.find('Button("STOP")')
require(-1 not in (header, scroll, close, stop), "Missing fixed header / scroll / STOP / Close")
require(close < header < scroll and stop < header, "Close/STOP must stay outside the scroll content")
require('accessibilityIdentifier("om6-scroll-content")' in panel, "Scroll area must be identifiable")
require('accessibilityIdentifier("om6-bounded-panel")' in panel, "Bounded panel must be identifiable")
require('.frame(width: panelSize.width, height: panelSize.height' in panel, "Panel dimensions must be bounded")
require('OsmoViewportLayout.panelSize(' in panel, "Panel must use tested viewport geometry")

# GeometryReader uses the current safe-area viewport; no unconstrained
# VStack can grow past the window as the results list expands.
require('GeometryReader { viewport in' in view, "No viewport geometry reader")
require('availableWidth: max(0, viewport.size.width - 24)' in view,
        "Panel width is not constrained")
require('availableHeight: max(0, viewport.size.height - 24)' in view,
        "Panel height is not constrained")
require('accessibilityIdentifier("om6-safe-viewport")' in view,
        "Safe viewport needs accessibility identifier")

require('path = OsmoViewportLayout.swift;' in project,
        "Bounded geometry helper must be compiled into the iPhone app")

print("PASS: fixed Close/STOP, scroll-only body, bounded safe-area frame and shared Swift geometry")
