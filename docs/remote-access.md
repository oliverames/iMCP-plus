# Connecting from your other devices

Part of the [iMCP+ documentation](../README.md).

### Connect from your other devices

iMCP+ can serve clients on your other devices
over your [Tailscale][tailscale] network.
iMCP+ and its permissions stay on your Mac,
and the client connects with an access token.
iMCP+ joins your tailnet as its own device,
so you don't need the Tailscale app on the Mac.

To have a coding agent walk you through it, copy the Tailscale or Cloudflare Tunnel
instructions under Settings > Remote Access.

1. In iMCP+'s Settings, choose Remote Access.
2. Click "Sign In…", and log in to Tailscale in your browser
   with the account that you use on your other devices.
   The sign-in sheet starts with Tailscale and Funnel on.
   iMCP+ appears in your tailnet as a new device,
   with a name made from your Mac's name,
   such as `my-mac-imcp`.
   Settings then shows the connector address,
   the public Funnel URL such as `https://my-mac-imcp.example.ts.net/mcp`
   when Funnel is on,
   or the tailnet URL `http://my-mac-imcp.example.ts.net:4627/mcp` for your own devices.
3. In Settings > Advanced > Access tokens, click "Create Token…",
   enter a name for the client,
   and choose its access:
   read-only tools, all tools, or the tools that you select.
4. Copy the token.
   iMCP+ keeps only a hash of the token,
   so it can't show the token again.
5. On the other device,
   add an HTTP server with the URL
   and the header `Authorization: Bearer <token>`.
   For example, in [Claude Code][claude-code]:

   ```console
   claude mcp add --transport http iMCP http://my-mac-imcp.example.ts.net:4627/mcp \
       --header "Authorization: Bearer <token>"
   ```

A token can use only the services and tools that are on in iMCP+.
When you turn off a service or tool,
no token can use it, whatever the token's access allows.
You can change a token's name and access at any time;
connected clients get the new list of tools.
To replace a lost or leaked token,
choose Replace: the token keeps its name and access,
and the old token stops working.
To remove a client's access, delete its token.

To keep the Mac on your tailnet only, without a public address,
turn off "Public address with Funnel" in Settings > Remote Access.
To remove iMCP+ from your tailnet,
click "Log out of Tailscale…", or remove the device in the admin console.

<details>
<summary>How remote access works</summary>

iMCP+ runs its own Tailscale node,
with its own identity and tailnet address.
The node's address belongs only to iMCP+,
so no other app on the Mac can listen on it
or answer in iMCP+'s place.
The node keeps its keys in iMCP+'s container
and stays logged in between launches,
until you log out or its key expires.
It runs only while remote access is on.

iMCP+ listens only on the node's tailnet IPv4 address,
on port 4627 unless you choose another one.
Tailscale encrypts all traffic between devices with WireGuard,
so the server uses plain HTTP inside the tailnet.
The node can't get TLS certificates,
so iMCP+ doesn't serve HTTPS.

For each connection,
iMCP+ asks its node which device and user the peer address belongs to.
iMCP+ accepts only untagged devices
that belong to the same Tailscale user as its node,
and then requires a valid access token on every request.
A token is bound to the first device that uses it,
and other devices can't use it.
A session belongs to the token that started it,
and deleting or replacing a token ends its sessions.

The endpoint implements the
[Streamable HTTP transport][mcp-streamable-http]
of MCP revision 2025-11-25, with sessions.
It checks the `Host` and `Origin` headers
against the node's tailnet address and MagicDNS name.
Remote clients don't see the connection approval dialog;
the access token takes its place.

</details>

[claude-code]: https://claude.com/product/claude-code
[mcp-streamable-http]: https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#streamable-http
[tailscale]: https://tailscale.com
