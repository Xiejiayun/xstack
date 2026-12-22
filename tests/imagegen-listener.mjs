import { once } from "node:events";
import { renameSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { join } from "node:path";

// Bind the service first so the OS cannot assign its port to the offline probe.
export async function startImageMock(server, stateDir) {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const probe = createServer();
  probe.listen(0, "127.0.0.1");
  await once(probe, "listening");
  const closedPort = probe.address().port;
  await new Promise(resolve => probe.close(resolve));

  // Readers see both complete ports only after the probe has closed.
  const ready = join(stateDir, "ports.txt");
  writeFileSync(ready + ".tmp", `${server.address().port} ${closedPort}\n`);
  renameSync(ready + ".tmp", ready);
}
