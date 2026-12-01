import { anthropic } from "./anthropic.ts";
import { openai } from "./openai.ts";
import type { Adapter, ProviderId } from "./types.ts";

/** One adapter per provider the person may choose (task 255). Each calls one fixed host. */
export const ADAPTERS: Record<ProviderId, Adapter> = { anthropic, openai };
