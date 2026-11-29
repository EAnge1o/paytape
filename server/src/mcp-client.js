// Minimal MCP client over stdio (newline-delimited JSON-RPC 2.0) — used by
// demo.js to drive the paytape MCP server the same way a real coding agent
// would. Zero dependencies.
import { spawn } from "node:child_process";

export class McpClient {
  constructor(command, args, env = {}) {
    this.proc = spawn(command, args, {
      env: { ...process.env, ...env },
      stdio: ["pipe", "pipe", "pipe"],
    });
    this.nextId = 1;
    this.pending = new Map();
    this.buffer = "";
    this.proc.stdout.on("data", (chunk) => this._onData(chunk));
    this.proc.stderr.on("data", (c) => {
      const s = c.toString().trim();
      if (s) console.error(`  [mcp] ${s}`);
    });
    this.proc.on("exit", (code) => {
      for (const p of this.pending.values()) p.reject(new Error(`mcp server exited (${code})`));
      this.pending.clear();
    });
  }

  _onData(chunk) {
    this.buffer += chunk.toString();
    let idx;
    while ((idx = this.buffer.indexOf("\n")) >= 0) {
      const line = this.buffer.slice(0, idx).trim();
      this.buffer = this.buffer.slice(idx + 1);
      if (!line) continue;
      let msg;
      try {
        msg = JSON.parse(line);
      } catch {
        continue;
      }
      const pending = this.pending.get(msg.id);
      if (pending) {
        this.pending.delete(msg.id);
        if (msg.error) pending.reject(new Error(msg.error.message));
        else pending.resolve(msg.result);
      }
    }
  }

  _request(method, params) {
    const id = this.nextId++;
    const p = new Promise((resolve, reject) => this.pending.set(id, { resolve, reject }));
    this.proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    return p;
  }

  async initialize() {
    const res = await this._request("initialize", {
      protocolVersion: "2025-06-18",
      capabilities: {},
      clientInfo: { name: "paytape-demo-client", version: "1.0.0" },
    });
    return res;
  }

  listTools() {
    return this._request("tools/list", {});
  }

  callTool(name, args) {
    return this._request("tools/call", { name, arguments: args });
  }

  kill() {
    this.proc.kill();
  }
}
