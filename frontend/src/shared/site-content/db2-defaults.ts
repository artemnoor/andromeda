import defaults from "./defaults.json";
import copy from "./db2.json";

export const db2Defaults = { ...defaults, footer: { ...defaults.footer, ...copy.footer } };
