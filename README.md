# AgentBar

AgentBar is a macOS menu bar app for following coding agents across **Rex, Conductor, herdr, Antigravity, and local terminals**. See which workspace needs input, jump back to the right pane, switch Claude Code accounts, and compare usage across agents.

[Install](#install) · [Agents](#agents) · [Rex](#rex) · [Accounts](#accounts) · [Usage](#usage-on-this-mac) · [Settings](#settings) · [Data sources](#data-sources-and-privacy)

<img src="docs/agents.png" alt="Agents page with a live status sidebar, source filters, and workspace cards grouped by Needs you, Idle, and Working" width="920">

*Screenshots use sample workspaces, accounts, and usage.*

## Install

Build on a Mac with the Xcode Command Line Tools. Run `xcode-select --install` if you need them. The app declares macOS 14 as its minimum. By default, the Swift compiler targets the macOS version on the build machine.

```sh
git clone https://github.com/shrimalmadhur/agentbar.git
cd agentbar
./build.sh
open build/AgentBar.app
```

The first build downloads the native [ccusage](https://github.com/ccusage/ccusage) binary for Apple silicon or Intel from npm, verifies its SHA-512 checksum against the registry metadata, and bundles it with its license. You don't need Node, Bun, or a separate ccusage installation. Normal builds reuse the cached version under `build/`.

- **Update ccusage** with `./build.sh --update-ccusage`. Quit and reopen AgentBar after rebuilding.
- **Start at login** by adding `build/AgentBar.app` under System Settings → General → Login Items.
- **Reopen the window** by clicking the grid icon in the menu bar.
- **Enable notifications** when macOS asks if you want an alert when an agent needs input.

## Agents

AgentBar checks for activity every five seconds. The sidebar counts individual agents. The source filters and section headings count workspaces, which can contain several agents. A shared workspace can appear under more than one source.

| Section | What it means |
| --- | --- |
| **Needs you** | An agent needs input, approval, or help with an error. |
| **Idle** | The workspace has no running agent or background task. |
| **Working** | An agent, subagent, or command is still running. |
| **Stale** | An idle workspace has no recorded activity or has been quiet for at least two weeks. Expand this section to see it. |

Click a card to see its branch, activity graph, agent messages when available, and running commands. Use **Open in** to return to the source app. Right-click a card to open it directly, reveal the folder in Finder, or copy its path. Clicking a notification opens the corresponding agent destination.

### Rex

Run a coding agent in a local Rex pane, then select **Rex** in the source filters. AgentBar shows the session label, task title, working directory, and reported status. Panes in the same checkout share a workspace card. Select a card and use **Open in Rex** to return to the pane. Additional Rex agents in the workspace have their own open buttons.

<img src="docs/workspace.png" alt="Rex workspace with a Codex agent, a running test command, and the Open in Rex button" width="760">

AgentBar uses the Rex CLI installed by the Mac app. It lists local sessions and terminal blocks, then requests foreground process metadata, program status, and titles. It skips plain shells, leaves stopped servers alone, and never captures terminal scrollback. Rex reports blocked and error states under **Needs you**. A recognized program without a status report can appear as **open**.

If the filter is missing, check that Rex is running locally and that the pane has a coding agent in the foreground. Remote Rex servers aren't scanned. Usage from a Rex pane appears under the coding agent that produced it, such as Codex or Claude Code.

## Accounts

The shared grid shows saved Claude Code accounts, the current Codex login, and Antigravity model groups. Each ring shows the percentage used and the time until reset. The windows depend on what the provider reports. A Codex account may have only a weekly ring.

<img src="docs/accounts.png" alt="Six account cards in a shared grid, including a weekly-only Codex account and two Antigravity model groups" width="920">

### Switch Claude Code accounts

1. Run `claude` and use `/login` to sign in.
2. In **Accounts**, click **Save Current Login** (the plus button).
3. Repeat for each account you want to keep.
4. Click an inactive Claude Code card to switch. Start a new Claude Code session to use that login.

Already running sessions keep their previous login. AgentBar refuses to overwrite an unsaved active login. Codex and Antigravity cards follow their respective CLI logins and don't switch accounts.

## Usage on this Mac

Scroll below the account cards for local history across all agents detected by ccusage. The report combines logins for each agent. Provider quota rings and historical token counts measure different things.

<img src="docs/usage.png" alt="Seven-day cost chart and model ranking with token counts, cache reads, session count, and estimated cost shares" width="780">

- **Period** offers Today, 7D, 30D, This month, Last 2 months, All Time, Last N, and Custom dates.
- **Last N** counts the current day, Monday-based week, or calendar month. Last 2 months begins on the first day of the previous month. Custom dates include both endpoints in your Mac's time zone.
- **Daily, Weekly, Monthly** change the chart grouping while keeping the date range.
- **Cost** and **Tokens** rank the **Agents**, **Models**, and **Sessions** tables by the selected measure. Select an agent from the menu or click its name in the Agents table to filter the report. Click again to clear the filter.

Costs are API-equivalent estimates in USD. Your subscription bill may differ. Models without pricing still count toward tokens. **Unattributed tokens** are included in the agent total but missing from its model breakdown. Cache reads are token counts.

### Compare with the CLI

Click **Refresh** to update the report and quota cards. To compare the same date range and binary, run these commands from the checkout.

| AgentBar period | Bundled CLI |
| --- | --- |
| All Time | `build/AgentBar.app/Contents/MacOS/ccusage daily` |
| 30D | `build/AgentBar.app/Contents/MacOS/ccusage daily --last 30` |
| Last 2 months | `build/AgentBar.app/Contents/MacOS/ccusage monthly --last 2` |
| Custom dates | `build/AgentBar.app/Contents/MacOS/ccusage daily --since 2026-10-05 --until 2026-10-21` |

Plain `bunx ccusage` corresponds to **All Time**. AgentBar uses ccusage's default online pricing lookup. Different versions, missing prices, or new activity between refreshes can change the estimate.

## Settings

Open **Settings** in the sidebar or press **⌘,**. Choose Conductor, Aurora, Ember, Ocean, Classic, or Mono to change status and activity colors.

<img src="docs/settings.png" alt="Appearance settings showing the six theme palettes" width="380">

## Data sources and privacy

AgentBar reads local activity, invokes installed CLIs, and contacts providers for quotas and account operations. Notifications can include an agent's last message. Review macOS notification previews if you share your screen.

<details>
<summary>Live activity and workspace destinations</summary>

| Source | Data used |
| --- | --- |
| Rex | Local `rex ls`, `block ls`, and `block call` for `process`, `program_status`, and `title`. Session and block IDs identify the destination. |
| Conductor | `~/Library/Application Support/com.conductor.app/conductor.db`, opened read-only, including workspace status and session messages |
| herdr | `herdr-core ls` for the Mac app and `herdr agent list` for classic herdr |
| Antigravity | Conversation summaries, presence records, and local transcripts under `~/.gemini/antigravity-cli/` and `~/.gemini/antigravity/` |
| Claude Code | `~/.claude/sessions/`, `~/.claude/jobs/`, and transcripts and subagents under `~/.claude/projects/` |
| Codex | Subagent threads in `~/.codex/state_5.sqlite`. Live top-level Codex activity requires a supported host such as Rex, Conductor, or herdr. |
| Commands and branches | Local process relationships, working directories, and Git checkout metadata |

Claude Code and Codex subagents count as running for one minute after their last update and remain visible for ten minutes. Conductor opens via its workspace URL. Classic herdr can focus a pane, while the Herdr Mac app opens at the app level. Finder is the fallback for local folders.

</details>

<details>
<summary>Logins, quota requests, and caching</summary>

Claude Code stores its login in the macOS Keychain under `Claude Code-credentials`. AgentBar uses `/usr/bin/security` to save account copies under `cc-auth`. Switching replaces only `claudeAiOauth` and preserves MCP credentials. AgentBar syncs the active login before refreshes and switches. Claude Code renews the active login. AgentBar can renew expired inactive logins.

The storage layout is compatible with [cc-auth](https://github.com/rsnodgrass/claude-code-auth) by Ryan Snodgrass. Existing saved accounts appear in AgentBar.

| Provider | Quota source |
| --- | --- |
| Claude Code | `https://api.anthropic.com/api/oauth/usage` |
| Codex | `https://chatgpt.com/backend-api/wham/usage` using `~/.codex/auth.json`. AgentBar doesn't renew the Codex login. |
| Antigravity | `agy usage --json` |

AgentBar normally reuses quota responses for ten minutes and backs off when rate limited. **Refresh** bypasses the cache. Claude Code responses live in each account's `usage.json` under `~/.claude/cc-auth/slots/`. Codex and Antigravity responses live under `~/Library/Caches/local.agentbar/`.

</details>

AgentBar is an independent project. Third-party CLI output, local database schemas, and provider endpoints can change. Check the source-specific warnings in the app if activity or quotas are missing.

## License

[MIT](LICENSE)
