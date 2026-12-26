# Connecting ChatGPT, Claude Code, Codex and llama.cpp

Part of the [iMCP+ documentation](../README.md).

### Connect to the ChatGPT desktop app

If you don't have the ChatGPT desktop app installed,
you can [download it here][chatgpt-app].

> [!NOTE]
> These steps use the labels in ChatGPT 26.930 for macOS
> and haven't been tested end to end yet.
> OpenAI documents MCP servers for
> [Codex mode](https://learn.chatgpt.com/docs/extend/mcp),
> so use iMCP+ in a Codex conversation.

1. Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
   \> "Copy server command to clipboard".
2. In ChatGPT, open Settings (<kbd>⌘</kbd><kbd>,</kbd>)
   and click "MCP servers" in the sidebar.
3. Click "Add server".
   Enter `iMCP` for "Name", choose "STDIO" for "Type",
   and paste the copied command into "Command to launch".
   Leave the other fields empty.
4. Click "Save", and then click "Restart".
5. [Approve the connection](approvals.md#approve-connections) in iMCP+.
   ChatGPT might identify itself as `codex-mcp-client`.

To test the connection,
start a new Codex conversation and send this message:

> "Use iMCP+ to play a system sound."

Your Mac plays a short sound.
If your Mac is muted, open the tool call in the conversation;
a result of `true` means that iMCP+ received the request.

<details>
<summary>Troubleshooting the ChatGPT desktop app</summary>

- **Settings doesn't show "MCP servers".**
  Update ChatGPT and switch to Codex mode.
  If ChatGPT shows "MCP server settings are unavailable"
  and an organization manages your account,
  ask your administrator whether you can add MCP servers.
- **iMCP+ doesn't show an approval dialog.**
  ChatGPT can't open iMCP+ for you.
  Make sure that iMCP+ is open and "Let AI Apps Connect" is on,
  and then click "Restart" in ChatGPT's "MCP servers" settings.
  The dialog can also open behind other windows.
  If you added a trusted credential to ChatGPT's settings,
  iMCP+ shows a notification instead of a dialog.
- **ChatGPT can't use iMCP+ tools.**
  Make sure that you're in a Codex conversation
  and that iMCP+ is turned on in ChatGPT's "MCP servers" settings.
  If you clicked "Deny", click "Restart" to see the dialog again.
  If ChatGPT presents a credential, wait 30 seconds first.
  If you turned on a service after connecting, click "Restart"
  so that ChatGPT loads its tools.
- **A service doesn't turn on in iMCP+.**
  If you denied permission when macOS asked,
  open System Settings > "Privacy & Security",
  click the category for the service, such as "Calendars",
  and turn on iMCP+.
  Then click the service icon in the iMCP+ menu again.
- **ChatGPT shows an error for the iMCP+ server.**
  The command might point to the wrong place,
  for example, if you moved iMCP+ after setting it up.
  Copy the server command again,
  open the iMCP+ server's settings in ChatGPT,
  and replace "Command to launch" with the copied command.
  Make sure that "Arguments" is empty,
  and then click "Save" and "Restart".

</details>

### Connect to other clients

Most MCP clients can start iMCP+ as a local server
that uses the STDIO transport.
Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Copy server command to clipboard",
and then enter the copied command
as the command for a new STDIO server in your client.
The copied command is the full path to the `imcp-server` executable
in your copy of iMCP+.

The commands below assume that iMCP+ is in your Applications folder.
If you installed iMCP+ somewhere else,
replace `/Applications/iMCP.app/Contents/MacOS/imcp-server`
with the copied command.

#### [Claude Code][claude-code]

To add iMCP+ for all of your projects, run this command:

```console
claude mcp add --scope user iMCP -- /Applications/iMCP.app/Contents/MacOS/imcp-server
```

<details>
<summary>Or import from Claude Desktop</summary>

If you've already configured Claude Desktop, you can import its MCP servers:

```console
claude mcp add-from-claude-desktop
```

</details>

#### [Codex][codex]

To add iMCP+ for all of your projects, run this command:

```console
codex mcp add iMCP -- /Applications/iMCP.app/Contents/MacOS/imcp-server
```

Codex saves the server in `~/.codex/config.toml`,
which the ChatGPT desktop app also uses.
If you already [added iMCP+ in ChatGPT](#connect-to-the-chatgpt-desktop-app),
Codex has it too.

The first time Codex starts iMCP+,
iMCP+ asks you to [approve the connection](approvals.md#approve-connections).
When the dialog shows a verified publisher,
select "Always allow this app"
so that Codex can connect without the dialog from then on.
You don't need to add a credential to Codex's settings.

<details>
<summary>Or edit the configuration file</summary>

Add this table to `~/.codex/config.toml`:

```toml
[mcp_servers.iMCP]
command = "/Applications/iMCP.app/Contents/MacOS/imcp-server"
```

</details>

#### [llama.cpp][llama-cpp]

You can use iMCP+ with an open model that runs on your Mac
through [llama.cpp][llama-cpp],
so your conversations and tool results stay on your Mac.
`llama-server` (or `llama serve`) starts the MCP servers
listed in a configuration file
and gives their tools to models in its web UI.
This requires llama.cpp 0.1.0 or later.

Create a file at `~/.config/llama/mcp.json` with the following contents:

```json
{
  "mcpServers": {
    "imcp": {
      "command": "/Applications/iMCP.app/Contents/MacOS/imcp-server"
    }
  }
}
```

Then start the server with the `--mcp-servers-config` option
and a model that supports tool calling:

```console
llama serve --mcp-servers-config ~/.config/llama/mcp.json \
            -hf ggml-org/Qwen3-4B-GGUF
```

Open the web UI at <http://localhost:9931>
(llama.cpp versions before 0.7.0 use port 8080).
iMCP+ tools appear with an `imcp_` prefix,
such as `imcp_weather_current`.
The web UI asks you before it runs each tool call,
unless you choose to always allow that tool.

<details>
<summary>Use the Llama app</summary>

[Llama][llama-app] is a menu bar app that runs `llama serve` for you.
It doesn't have a setting for MCP servers,
so add the `--mcp-servers-config` option to its custom server arguments:

```console
defaults write app.llama.Llama extraServerArgs -string "--mcp-servers-config $HOME/.config/llama/mcp.json"
```

Llama splits this value at each space and doesn't expand `~`,
so use the full path to the file, without spaces.
If you already set custom server arguments,
add the option to your existing value.
Quit and reopen Llama,
then open the web UI at <http://localhost:9931>.

</details>

> [!IMPORTANT]
> When the server starts,
> it waits 10 seconds for iMCP+ to list its tools.
> If you don't [approve the connection](approvals.md#approve-connections)
> from "llama.cpp" in that time,
> no iMCP+ tools appear until you restart the server.

[chatgpt-app]: https://chatgpt.com/download
[claude-code]: https://claude.com/product/claude-code
[codex]: https://github.com/openai/codex
[llama-app]: https://llama.app
[llama-cpp]: https://github.com/ggml-org/llama.cpp
