# Debugging

Part of the [iMCP+ documentation](../README.md).

### Connecting `imcp-server` to the app

`imcp-server` writes its log to `stderr`,
which most MCP clients save with their own logs.
If it reports that it couldn't connect to iMCP+,
make sure that iMCP+ is open and that its server is turned on;
`imcp-server` keeps trying until the app is available.
Once it relays anything from the MCP client, it doesn't reconnect:
if the connection ends, it exits,
and the client must start it again for a new session,
which iMCP+ approves again.
If it reports that the process listening at the socket path
isn't a signed copy of iMCP+,
something other than iMCP+ created the socket.
Quit and reopen iMCP+, which replaces a socket that it can't verify.

### Using the MCP Inspector

To debug interactions between iMCP+ and clients,
you can use the [inspector tool](https://github.com/modelcontextprotocol/inspector)
(requires Node.js):

1. Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" /> > "Copy server command to clipboard"
2. Open a terminal and run the following commands:

   ```console
   # Download and run inspector package on imcp-server
   npx @modelcontextprotocol/inspector [paste-copied-command]

   # Open inspector web app running locally
   open http://127.0.0.1:6274
   ```

Inspector lets you see all requests and responses between the client and the iMCP+ server,
which is helpful for understanding how the protocol works.

### Using Companion

<img align="right" width="284" src="/Assets/companion-screenshot-add-server.png" />

[Companion][companion] is a utility for testing and debugging your MCP servers
(requires macOS 15 or later).
It gives you an easy way to browse and interact with
a server's prompts, resources, and tools.
Here's how to connect it to iMCP+:

1. Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" /> > "Copy server command to clipboard"
2. [Download][companion-download] and open the Companion app
3. Click the <kbd>+</kbd> button in the toolbar to add an MCP server
4. Fill out the form:
   - Enter "iMCP" as the name
   - Select "STDIO" as the transport
   - Paste the copied iMCP+ server command
   - Click "Add Server"

<br clear="all">

[companion]: https://github.com/mattt/Companion
[companion-download]: https://github.com/mattt/Companion/releases/latest/download/Companion.zip
