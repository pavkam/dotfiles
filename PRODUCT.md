# Rex extensions

<!-- impeccable:product-schema 1 -->

## Platform

Rex terminal panes on macOS and Linux. Mac Apps runs on a Mac hosting the pane. People often reach that Mac from a phone without physical access to its screen.

## Users

People working in Rex keep tools beside a working terminal. They use keyboards and pointing devices on desktop and in narrow phone panes.

## Product Purpose

Give people direct access to files, running processes, notes, tasks, web pages and Mac apps without leaving their Rex tab. A user can choose an open window or sign in to a private remote desktop, interact with the live image and return to the picker.

## Operating Context

Each command starts from a specific pane. Its tab, host and working directory determine where the tool opens and which resources it can reach. A plain SSH login inside a pane and a terminal owned by another Rex server have different hosts.

## Capabilities and Constraints

Use Rex actions and the shared Lua UI toolkit. Keep host paths, state and permissions local. Mac Apps uses Kitty graphics. On an unlocked Mac, capture and input permissions allow a single window to be streamed. Remote desktop relies on Apple Screen Sharing to authenticate a Mac user and provide a separate desktop. The physical screen can remain locked. Access to the whole remote desktop must be explicit.

## Product Principles

- Keep the working pane available and the active target clear.
- Make frequent actions work by keyboard and click.
- Keep essential operations available at phone width.
- Explain missing access at the point where it matters.

## Evidence on Hand

The README describes the shipped workflows. The Rex toolkit, plugin tests and capture utility live in `.config/rex`.
