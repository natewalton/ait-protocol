#!/bin/bash
# Grok supplies the current chat ID in the native PreToolUse event.
set -euo pipefail

exec node -e '
  const fs = require("node:fs");
  const bound = process.env.AIT_CURSOR_SESSION_ID;
  if (!bound || bound.length !== 36 || !/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(bound)) {
    console.log(JSON.stringify({ decision: "deny", reason: "Open this chat with ait cursor or ait resume." }));
    process.exit(2);
  }
  let event;
  try {
    event = JSON.parse(fs.readFileSync(0, "utf8"));
  } catch {
    process.exit(2);
  }
  if (event?.sessionId !== bound) {
    console.log(JSON.stringify({ decision: "deny", reason: "This Grok chat is not the AIT chat selected at launch." }));
    process.exit(2);
  }
'
