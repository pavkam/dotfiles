---
name: Rex extensions
description: Shared terminal controls for Rex panes
colors:
  input: "#101820"
  raised: "#25272a"
  selection: "#2d3738"
  selection-inactive: "#272b2d"
components:
  input:
    backgroundColor: "{colors.input}"
  selected-row:
    backgroundColor: "{colors.selection}"
  inactive-row:
    backgroundColor: "{colors.selection-inactive}"
  dialog:
    backgroundColor: "{colors.raised}"
---

# Rex extensions

## Overview

Rex viewers share the components in `.config/rex/lib/ui`. A focused search field, a scrollable list and a clickable footer let people switch tools in a narrow pane without moving their hands from the keyboard.

## Colors

Use the roles in `theme.lua`. The terminal supplies the palette. Cyan identifies shortcuts and focus. Green marks enabled options, amber marks disabled options and warnings, and red marks destructive actions. Always pair status color with words. The tokens above are the truecolor fills. The toolkit chooses their 256-color and 16-color equivalents.

## Typography

Inherit the terminal font and size. Use bold for section labels and the selected name. Reserve underline for matches, links and accelerators. Use cell widths for truncation and pointer targets.

## Layout

Give the main task the full width. Below 60 columns keep one line per entry, retain the text that distinguishes similar items and trim secondary information first. Keep loading messages still. The footer reserves room for Actions and the way back. A live image fits the available cells and keeps controls outside its click area.

## Components

Use the shared search field and list for pickers. A click or Enter opens the selected item. Preserve selection by identity across refreshes. Escape clears a search before closing the pane. In a live view Escape returns to the picker.

Keep both ends of long window titles visible. Use the normal text color for identifiers and titles that distinguish otherwise identical windows. When installed apps have the same name, show their locations in the detail column.

Keep the Remote desktop button above the window list while that list loads or fails. Name the Mac on the sign-in form. Mark the active field with a chevron and use a fixed mask for a filled password. The live heading distinguishes a whole remote desktop from a single window. Keep Spotlight and Disconnect tappable at phone width.

Use the shared Actions menu for secondary commands. F1 and Ctrl+P open the same searchable list, at most half the pane height. Keep captions compact in the footer and give each command a full name in Actions. Respect reduced motion and keep pointer targets aligned with the visible state.
