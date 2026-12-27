# Rex extensions

<!-- impeccable:product-schema 1 -->

## Platform

Rex terminal panes on macOS and Linux. Mac Apps needs a graphical Mac session on the host running the pane.

## Users

People working in Rex keep tools beside a working terminal. They use keyboards and pointing devices on desktop and in narrow phone panes.

## Product Purpose

Give people direct access to files, running processes, notes, tasks, web pages and Mac windows without leaving their Rex tab. A user can choose a window, interact with its live image and return to the window list in the same pane.

## Operating Context

Each command starts from a specific pane. Its tab, host and working directory determine where the tool opens and which resources it can reach. A plain SSH login inside a pane and a terminal owned by another Rex server have different hosts.

## Capabilities and Constraints

Use Rex actions and the shared Lua UI toolkit. Keep host paths, state and permissions local. Mac Apps uses Kitty graphics and macOS screen capture and input permissions. Selecting one window limits the image and input to that target. Closing its viewer leaves the application running.

## Product Principles

- Keep the working pane available and the active target clear.
- Make frequent actions work by keyboard and click.
- Keep essential operations available at phone width.
- Explain missing access at the point where it matters.

## Evidence on Hand

The README describes the shipped workflows. The Rex toolkit, plugin tests and capture utility live in `.config/rex`.
