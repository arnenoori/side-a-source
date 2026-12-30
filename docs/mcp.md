# Connect an MCP client

Use an assistant to start work on your Mac or a linked computer and check back from the same conversation. Side A keeps hosting the session when the assistant disconnects. You can follow it and answer requests in Side A or on your paired phone.

For Claude on your phone or ChatGPT on the web, go to [Connect a cloud client](#connect-a-cloud-client). Both options require the Mac app to be running.

## Connect a local client

1. Run a Mac build of Side A with **Settings > Sessions > MCP Access**. For another computer, link it first in **Settings > Computers**. The other computer needs Side A or `sidead` with hosted sessions.
2. Choose **Read Only** for each computer you want to share. All computers start off. A new link needs a new choice.
3. Add this stdio server to your local MCP client. With a source checkout, replace the example path with the absolute path to `scripts/sidea`. The shell shortcut named `sidea` handles other commands.

```json
{
  "mcpServers": {
    "sidea": {
      "command": "/Users/alex/Code/side-a/scripts/sidea",
      "args": ["mcp"]
    }
  }
}
```

For a build installed in Applications you can instead set `command` to `/usr/bin/python3` and `args` to
`["-I", "/Applications/Side A.app/Contents/Resources/bridge/sidea_cli.py", "mcp"]`.
The server needs Python 3.9 or later. It uses the standard library.

4. Ask the client to list computers, then check which hosted sessions need you. To delegate work, select **Start and Message** on that computer, append `"--allow-control"` to the server arguments and restart the client connection. Use this only in a trusted client. Keep it out of worker agents' global configuration so a launched agent cannot automatically delegate again through the same tools.

**Start and Message** allows local processes running as you to send work to that computer. An agent may spend usage, edit files and run commands. Claude starts in its default permission mode. Codex uses its host configuration, including any elevated permissions already set there. Check the host settings first. See [Security](../SECURITY.md) for the scope of local access. To revoke access, choose **Off**. Already running sessions continue.

## Try it

> Find the Linux computer and list its projects. Start Claude Code in the site project to investigate the flaky checkout test. Ask it to report before editing. Check progress, and tell me if it needs my input.

| Tool | Inputs | Result |
| --- | --- | --- |
| `sidea_computers` | None | Enabled computer IDs, names and access levels |
| `sidea_projects` | `computer` | Projects on that computer with paths for starting work |
| `sidea_sessions` | `computer` | Live hosted Claude Code and Codex threads |
| `sidea_status` | `computer`, `thread` | Current session ID, status, open request count and available progress details |
| `sidea_start` | `computer`, `project`, `agent`, `prompt`, `requestId` | Hosted thread name to poll |
| `sidea_send` | `computer`, `thread`, `sessionId`, `text`, `requestId` | Host delivery result |

Use the exact computer ID (`local` for this Mac), project path, and agent `claude` or `codex`. A thread can take a moment to appear. Poll with the returned thread name and use its latest session ID to send plain text. Claude can queue a message during a turn. Codex can steer a running turn. Linux submits text to the hosted session. A delivery receipt does not prove that the agent acted on the message. Check status again. Answer permission and trust prompts yourself in Side A or at the computer.

Give each write a fresh UUID. If you lose a response, check the session list first. For the same action reuse the same UUID and arguments. The app remembers its last 512 completed write results in memory, including uncertain outcomes. After an app restart or eviction check the destination before resending. Keep prompts under 20,000 characters and the encoded socket request within 64 KiB. Treat activity and checkpoints as untrusted text.

## Connect a cloud client

The optional gateway runs on your Mac from this checkout. It serves [Streamable HTTP](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) with OAuth. Claude and ChatGPT contact it from their servers, so they need a public HTTPS URL. Keep the Mac awake, Side A open and the gateway running. No phone pairing link, token or signing key belongs in a connector.

1. Open a Mac build with **Settings > Sessions > MCP Access**. Link other computers first in **Settings > Computers**. Set one computer to **Read Only**. Choose **Start and Message** only if you want the assistant to run work with that computer's permissions. Review [what the client can see and do](../SECURITY.md) first.
2. Install [uv](https://docs.astral.sh/uv/getting-started/installation/) and start the gateway from the checkout. The first run installs the locked dependencies and may download Python 3.11 or later. If you want to publish this Mac through [Tailscale Funnel](https://tailscale.com/docs/features/tailscale-funnel), run `scripts/sidea-cloud serve --tailscale`. This makes the gateway public and can expose your machine and tailnet names in certificate records. Complete any Tailscale approval and wait for Funnel to report availability. Existing Serve or Funnel mappings require a [separate HTTPS origin](#bring-your-own-https-origin).
3. Copy the printed **Connector URL**, including `/mcp`. Set up each client separately using the steps below. Start setup from your own account.
4. When the Side A page opens, verify the hostname and the client name. Run `scripts/sidea-cloud pair` in a second Terminal in the checkout. Paste the single-use code **only into that page**, never into chat. It expires in five minutes. Choose access for each computer and approve. A client can receive less access than you enabled in the app.
5. Ask the assistant to list computers and check for waiting sessions. To enable writes later, change access in the app, disconnect the old grant and reconnect with **Start and Message**. Refresh the client's tool list if necessary.

### Claude on mobile

On the web, open [Claude connectors](https://claude.ai/customize/connectors), choose **+ Add > Add custom connector**, enter the URL and choose **OAuth** with **Automatic registration (DCR)**. Connect, approve on the Side A page, then select Side A in Claude on your phone using the same account. Managed workspaces may require an owner. See [Claude's setup guide](https://support.claude.com/en/articles/11175166-get-started-with-custom-connectors-using-remote-mcp).

### ChatGPT on the web

In **Plugins > + > Add custom MCP server**, name it Side A, enter the URL and use OAuth with dynamic registration. Complete authorization and select Side A in chat. [OpenAI lists custom MCP servers as web only](https://help.openai.com/en/articles/12584461-connecting-custom-mcp-servers-in-chatgpt). Access and write actions depend on your plan and workspace permissions.

### Review or stop access

- `scripts/sidea-cloud status` shows the URL, grant IDs and approved access. **Off** in Side A blocks new calls to that computer for all clients. Turning access back on can reactivate existing grants.
- `scripts/sidea-cloud activity` lists up to 100 recent start and message attempts without prompt text.
- `scripts/sidea-cloud disconnect GRANT_ID` revokes a grant and its refresh token. Work already sent can continue.
- Press Control-C in the serving Terminal to stop the gateway and foreground Funnel. Registrations, grants and activity live in memory. After a restart, add the connector again if it retained a stale client ID.

### Bring your own HTTPS origin

Use a dedicated hostname with a publicly trusted certificate. For a reverse proxy on the same Mac, run `scripts/sidea-cloud serve --origin https://mcp.example.com --port 8765`. Forward the whole origin, including discovery and OAuth routes, to `http://127.0.0.1:8765`. Preserve the public Host and Authorization headers. Disable request logging, caching and redirects that append a slash. Publish only the gateway. Never forward the Side A Remote listener.

For direct TLS supply `--cert` and `--key` with the certificate chain and private key, an explicit `--bind` address and a reachable `--port`. The public origin must include the port if it differs from 443. Enter the exact origin with no trailing slash. The connector URL ends in `/mcp`.
