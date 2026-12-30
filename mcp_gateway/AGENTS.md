# Side A MCP gateway

An optional process on the Mac, separate from the phone relay. Read [the setup guide](../docs/mcp.md).
Keep the local administration socket private. Never accept a public issuer, credentials or grants from forwarding headers. Only the six broker tools may reach the app socket.
Run `uv run --project mcp_gateway --locked --group test python -m unittest discover -s mcp_gateway` outside the sandbox. Use a temporary root, ephemeral ports, disposable certificates and fake computers. Never contact a real agent, connector or tunnel from a test.
