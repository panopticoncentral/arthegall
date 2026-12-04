#!/usr/bin/env node
import { parseArgs } from "node:util";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { serve } from "./server.js";

process.umask(0o077);
try {
  const { values } = parseArgs({
    options: Object.fromEntries(
      ["dir", "listen", "port", "name", "cert", "key"].map((key) => [
        key,
        { type: "string" },
      ]),
    ),
  });
  if (!!values.cert !== !!values.key)
    throw Error("Supply both the certificate and private key");
  serve(
    resolve(
      values.dir ??
        process.env.ARTHEGALL_CONTROL_DIR ??
        join(homedir(), ".arthegall", "control"),
    ),
    values,
  );
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
