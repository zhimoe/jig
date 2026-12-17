export const tools = [
  {
    name: "echo",
    description: "Echo text back with context",
    inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] },
    handler: (input, ctx) => `PLUGIN_ECHO:${input.text}:${ctx && ctx.cwd ? "cwd" : "nocwd"}`,
  },
  {
    name: "boom",
    description: "Throw a plugin error",
    inputSchema: { type: "object" },
    handler: () => {
      throw new Error("plugin boom");
    },
  },
];
