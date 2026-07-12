// Minimal Source-RCON client for Factorio.
//
// Commands are serialized, one in flight at a time. Factorio replies with
// exactly one response packet per command regardless of size (verified up to
// 100KB), so exec() resolves on the single packet matching the command id.
// Never write two command packets back-to-back: if they coalesce into one TCP
// segment, Factorio misparses the stream and truncates the first command.

import net from "node:net";

const TYPE_AUTH = 3;
const TYPE_EXEC = 2;

function encode(id: number, type: number, body: string): Buffer {
  const payload = Buffer.from(body, "utf8");
  const buf = Buffer.alloc(14 + payload.length);
  buf.writeInt32LE(10 + payload.length, 0);
  buf.writeInt32LE(id, 4);
  buf.writeInt32LE(type, 8);
  payload.copy(buf, 12);
  return buf;
}

interface Packet {
  id: number;
  type: number;
  body: string;
}

export class Rcon {
  private sock: net.Socket | null = null;
  private buf = Buffer.alloc(0);
  private nextId = 1;
  private queue: Promise<unknown> = Promise.resolve();
  private onPacket: ((p: Packet) => void) | null = null;
  private closed = false;
  onClose: (() => void) | null = null;

  async connect(host: string, port: number, password: string): Promise<void> {
    const sock = new net.Socket();
    // reset per-connection state: a failed earlier attempt (retry loops reuse
    // the instance) must not leave the fresh connection marked closed
    this.sock = sock;
    this.closed = false;
    this.buf = Buffer.alloc(0);
    sock.on("data", (chunk: Buffer) => {
      if (this.sock !== sock) return;
      this.buf = Buffer.concat([this.buf, chunk]);
      for (;;) {
        if (this.buf.length < 4) return;
        const size = this.buf.readInt32LE(0);
        if (this.buf.length < 4 + size) return;
        const id = this.buf.readInt32LE(4);
        const type = this.buf.readInt32LE(8);
        const body = this.buf.subarray(12, 4 + size - 2).toString("utf8");
        this.buf = this.buf.subarray(4 + size);
        this.onPacket?.({ id, type, body });
      }
    });
    sock.on("close", () => {
      if (this.sock !== sock) return; // stale socket from a superseded attempt
      this.closed = true;
      this.onClose?.();
    });
    sock.on("error", () => {});

    await new Promise<void>((resolve, reject) => {
      sock.once("error", reject);
      sock.connect(port, host, () => {
        sock.removeListener("error", reject);
        resolve();
      });
    });

    const authId = this.nextId++;
    const ok = await new Promise<boolean>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("rcon auth timeout")), 5000);
      this.onPacket = (p) => {
        if (p.type !== TYPE_EXEC && p.type !== 0) return;
        if (p.type === 0) return; // Source servers send an empty RESPONSE_VALUE first
        clearTimeout(timer);
        resolve(p.id === authId);
      };
      sock.write(encode(authId, TYPE_AUTH, password));
    });
    this.onPacket = null;
    if (!ok) throw new Error("rcon auth failed (bad password)");
  }

  /** Execute a console command, resolving with the full response body. */
  exec(cmd: string): Promise<string> {
    const run = async (): Promise<string> => {
      if (this.closed || !this.sock) throw new Error("rcon closed");
      const id = this.nextId++;
      return await new Promise<string>((resolve, reject) => {
        const timer = setTimeout(() => {
          this.onPacket = null;
          reject(new Error("rcon exec timeout"));
        }, 15000);
        this.onPacket = (p) => {
          if (p.id !== id) return;
          clearTimeout(timer);
          this.onPacket = null;
          resolve(p.body);
        };
        this.sock!.write(encode(id, TYPE_EXEC, cmd));
      });
    };
    const p = this.queue.then(run, run);
    this.queue = p.catch(() => {});
    return p;
  }

  close(): void {
    this.closed = true;
    this.sock?.destroy();
  }
}

/** Quote a string as a Lua long-bracket literal, picking a bracket level not present in the payload. */
export function luaString(s: string): string {
  let level = 1;
  while (s.includes("]" + "=".repeat(level) + "]")) level++;
  const eq = "=".repeat(level);
  return `[${eq}[${s}]${eq}]`;
}
