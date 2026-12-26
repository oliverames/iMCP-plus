# Approving connections

Part of the [iMCP+ documentation](../README.md).

### Approve connections

<img align="right" width="372" src="/Assets/imcp-screenshot-approve-connection.png" alt="Screenshot of the iMCP+ dialog that asks whether to allow an app to connect, with Don't Allow and Allow buttons" />

The first time an AI app connects,
iMCP+ asks whether to allow it to connect
and names the services that the app can use.
Click "Allow" to connect, or "Don't Allow" to refuse.
"Allow" turns on a second after the dialog opens,
and pressing Return doesn't click it,
so that a click or a key press meant for another window
doesn't approve a client as the dialog opens.
If you don't answer within two minutes, iMCP+ denies the connection.
After you deny a client that presents a credential
or that iMCP+ identifies by its code signature,
iMCP+ denies connections from that client
without asking for 30 seconds.
iMCP+ shows up to three dialogs at once,
and refuses connections while "Let AI Apps Connect" is off.

Any app can report any name,
so iMCP+ doesn't trust a client by its name.
Instead, iMCP+ trusts a client by the code signature of the app that started it,
such as Claude Code, Claude, or Codex,
and trusts other clients by a credential that iMCP+ created for them.

For a client that passes the signature checks,
the dialog names the signing identifier
and the publisher that iMCP+ verified,
or the team when the certificate names no organization;
the team is in the publisher's tooltip.
To skip the dialog next time, select "Always allow this app".
iMCP+ stores the client's signing identifier and team in your Keychain,
and trusts later versions of the same app.
You don't need to add anything to the client's settings.
`imcp-server` finds the app that started it
and the app that holds the other ends of its standard input and output,
and iMCP+ accepts only an app whose running code matches a valid signature
from a certificate that Apple issued to a team,
with the hardened runtime and without entitlements for debugging
or for loading libraries named in its environment.
iMCP+ refuses parts of macOS, interpreters and shells by their signing identifiers,
and Electron apps whose fuses let them run as Node.js
or load code from outside their checked `app.asar`.
iMCP+ checks the signature each time the client connects.
A client that updated on disk but hasn't restarted
gets the credential flow until it restarts.
If iMCP+ can't verify a client's signature,
the dialog asks about an unverified app and offers a credential instead.
The reason is in iMCP+'s log,
with the signing identifier, team, and publisher that iMCP+ compared,
but no paths, arguments, or credentials.
To read it, run this command in Terminal:

```console
log show --last 1h --style compact --predicate 'subsystem == "com.amesconsulting.imcp.mac" AND category == "server" AND (eventMessage CONTAINS "signature check" OR eventMessage CONTAINS "identify its client")'
```

The dialog gives the name that the app reports,
or, if the app presents a credential that you haven't approved yet,
the name of the client that iMCP+ created the credential for;
for a credential that iMCP+ didn't create or has removed, it says so.

> [!IMPORTANT]
> A command-line client such as Claude Code or Codex
> runs the MCP servers in its settings for whatever program starts it,
> so any app on your Mac that can start that client can use iMCP+ through it
> after you trust the client.
> For an app such as Claude,
> other software that runs as you outside App Sandbox
> can use iMCP+ through the app's signature.
> The approval dialog says so for each client that iMCP+ verifies.
> A credential has the same limit,
> because such an app can also read the client's settings.
> Trust by signature saves you from copying a secret
> and shows you which team made the client.
> It doesn't protect iMCP+ from other software that runs as you
> outside App Sandbox.

Clients that don't pass, such as an MCP server started from a terminal
or by a script, pair with a six-digit code.
`imcp-server` keeps its own credential for each client in
`~/Library/Application Support/imcp-server/clients/` (a file only you can read,
which you never see or copy),
and sends it to iMCP+ with a one-time pairing offer after it checks that iMCP+ is genuine.
The approval window shows the six-digit code from that offer.
If iMCP+ hasn't answered within 0.75 seconds,
`imcp-server` also writes the code to the client's MCP log,
so you can compare the two codes before you allow the client.
To skip the dialog next time, select "Always allow this client",
which trusts that credential.
A missing, mismatched, replayed, or expired offer fails closed:
iMCP+ allows that connection once only.
A credential already in the client's settings still works:
if the settings set `IMCP_CLIENT_CREDENTIAL`,
for example because an earlier version of iMCP+
[set up Claude Desktop](../README.md#connect-to-claude-desktop),
`imcp-server` sends that value instead of making a pairing offer of its own.
iMCP+ stores only a hash of each credential, in your Keychain,
and shows a notification each time a trusted client connects.
You can remove trusted clients in
<img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Settings" > "AI Apps",
which revokes their credentials or signatures and closes their connections.

> [!NOTE]
> Earlier versions of iMCP+ trusted clients by name.
> Those clients need your approval again;
> select "Always allow this app" to trust each one by its code signature,
> or "Always allow this client" to trust it by a credential
> if iMCP+ can't verify its signature.

<br clear="all">
