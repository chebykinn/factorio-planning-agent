// Ad-hoc RCON command runner for testing:
//   bun scripts/rcon-cli.ts '/silent-command rcon.print(game.tick)'
import { Rcon } from "../daemon/rcon.ts";

const HOST = process.env.RCON_HOST ?? "127.0.0.1";
const PORT = Number(process.env.RCON_PORT ?? 27015);
const PASS = process.env.RCON_PASS ?? "caludeagent";

const cmd = process.argv[2];
if (!cmd) {
  console.error("usage: bun scripts/rcon-cli.ts '<command>'");
  process.exit(1);
}

const rcon = new Rcon();
await rcon.connect(HOST, PORT, PASS);
console.log(await rcon.exec(cmd));
rcon.close();
