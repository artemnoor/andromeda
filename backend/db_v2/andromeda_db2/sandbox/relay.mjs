// Transparent local TCP relay. A connection stays on one Uvicorn instance.
import net from "node:net";

const [port, ...targets] = process.argv.slice(2).map(Number);
const host = "127.0.0.1";
if (![2, 4].includes(targets.length) ||
    new Set([port, ...targets]).size !== targets.length + 1 ||
    ![port, ...targets].every(v => Number.isInteger(v) && v >= 1024 && v <= 65535)) {
  throw new Error("Expected distinct unprivileged ports on loopback");
}
let next = 0;
const server = net.createServer({ noDelay: true }, client => {
  const upstream = net.createConnection({ host, port: targets[next], noDelay: true });
  next = (next + 1) % targets.length;
  const close = () => { client.destroy(); upstream.destroy(); };
  for (const socket of [client, upstream]) {
    socket.once("error", close);
    socket.once("close", close);
  }
  client.pipe(upstream).pipe(client);
});
server.listen({ host, port, exclusive: true, backlog: 128 });
