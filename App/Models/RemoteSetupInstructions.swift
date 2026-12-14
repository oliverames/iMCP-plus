/// Text a person pastes into a coding agent to be walked through remote access.
/// The steps name the same controls as Settings, so change them together.
enum RemoteSetupInstructions: CaseIterable {
    case tailscale
    case cloudflare

    var title: String {
        switch self {
        case .tailscale: "Tailscale"
        case .cloudflare: "Cloudflare Tunnel"
        }
    }

    var text: String {
        """
        Help me set up remote access to iMCP+, a Mac app that serves my Mac's apps to AI clients over MCP, \
        using \(title). Project and documentation: https://github.com/oliverames/iMCP-plus#readme

        Rules:
        - I do every sign-in, approval and permission prompt myself. Do not click Allow, Approve or Turn On for me \
        unless I ask you to in this chat.
        - Never ask me to paste a password, token or pairing code into this chat, and never print one. When a \
        secret is needed, tell me which field to type it into.
        - Do not edit iMCP+'s files or preferences, and do not install other tunnel software. iMCP+ brings its own.
        - Check each step worked before going on. If something differs from these steps, say what you see and stop.

        Steps:
        \(steps)

        Then:
        1. Read the connector address from Settings > Remote Access.
        2. Check that an unauthenticated request is refused: run `curl -s -o /dev/null -w '%{http_code}' -X POST \
        <connector address>`. It should print 401.
        3. Add the connector to the AI app I want to use. A cloud app such as Claude on the web signs in with \
        OAuth: I type the six-digit code from its consent page into the window on my Mac. A client that sends a \
        header needs a token, which I create in Settings > Advanced > Create Token… and paste into that client myself.
        4. Ask the connected app to list its tools, and tell me how to turn remote access off again.
        """
    }

    private var steps: String {
        switch self {
        case .tailscale:
            """
            1. Confirm iMCP+ is in /Applications and running.
            2. I open Settings > Remote Access and choose "Sign In…", then log in to Tailscale in the browser. \
            A free Personal plan is enough, and the Tailscale app is not needed on this Mac.
            3. "Public address with Funnel" must be on for cloud apps. If Settings says Funnel needs approval, \
            walk me through what it shows. If only my own devices connect, leave Funnel off.
            4. If Settings says it is waiting for approval, a tailnet admin approves the new device.
            """
        case .cloudflare:
            """
            1. Confirm iMCP+ is in /Applications and running.
            2. I need a Cloudflare account with an active domain, meaning its name servers point to Cloudflare. \
            Help me check that first.
            3. I open Settings > Remote Access > Advanced and choose "Set Up…" beside \
            "Use your own Cloudflare domain".
            4. I choose "Sign In with Browser". If I use an API token instead, it needs \(permissions), and I type \
            it into iMCP+ myself.
            5. Suggest an unused name such as imcp.mydomain.com. iMCP+ creates one tunnel and one proxied DNS \
            record for it, so check that no record with that name exists.
            6. I choose "Turn On". Wait until Settings shows the tunnel is on.
            """
        }
    }

    private var permissions: String {
        CloudflareChecklist.requiredPermissions
            .map { "\($0.scope) > \($0.name) > \($0.access)" }
            .joined(separator: ", ")
    }
}
