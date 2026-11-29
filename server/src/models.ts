// What the models cost, in US dollars per million tokens, as Cloudflare lists them
// (developers.cloudflare.com/ai/models; the GPT models' short-context prices). The server chooses the
// model (MODEL in cloudflare.config.ts: one model, or an AI Gateway dynamic route that picks one), and
// a request is charged at the prices of the model that answered. A model missing here is charged at the
// dearest prices here, so nothing is ever given away: add a line when the route can pick a new one.

export interface Price {
  input: number;
  /** Reading what the prompt cache holds. */
  cachedInput: number;
  /** Writing to the prompt cache. */
  cacheWrite: number;
  output: number;
}

export const PRICES = new Map<string, Price>([
  ["anthropic/claude-sonnet-5.5", { input: 2, cachedInput: 0.1, cacheWrite: 2.5, output: 10 }],
  ["anthropic/claude-opus-5.5", { input: 4, cachedInput: 0.2, cacheWrite: 5, output: 20 }],
  ["anthropic/claude-haiku-5.5", { input: 0.1, cachedInput: 0.01, cacheWrite: 0.125, output: 0.5 }],
  ["openai/gpt-6.2-sol", { input: 2, cachedInput: 0.1, cacheWrite: 2.5, output: 10 }],
  ["openai/gpt-6.1-terra", { input: 1, cachedInput: 0.05, cacheWrite: 1.25, output: 5 }],
  ["openai/gpt-6-luna", { input: 0.1, cachedInput: 0.01, cacheWrite: 0.125, output: 0.5 }],
]);

/** A model's name without its provider and with dashes for dots: "openai/gpt-6.2-sol" and "gpt-6-2-sol" are one model. */
const plain = (name: string) => (name.toLowerCase().split("/").pop() ?? "").replace(/\./g, "-");

const dearest = () => [...PRICES.entries()].reduce((a, b) => (b[1].output > a[1].output ? b : a));

/** The prices for the model that answered, however its name is written (a dated version is its model). */
export function priceOf(model: string): { model: string; price: Price; known: boolean } {
  const wanted = plain(model);
  let found: [string, Price] | undefined;
  for (const entry of PRICES) {
    const name = plain(entry[0]);
    if ((wanted === name || wanted.startsWith(`${name}-`)) && (!found || name.length > plain(found[0]).length)) found = entry;
  }
  const [name, price] = found ?? dearest();
  return { model: name, price, known: found !== undefined };
}

/** The token counts a Chat Completions answer reports, in OpenAI's sense: the prompt's count includes what the cache held. */
export interface Usage {
  prompt_tokens?: number;
  completion_tokens?: number;
  prompt_tokens_details?: { cached_tokens?: number; cache_write_tokens?: number };
}

const count = (value: unknown) => (typeof value === "number" && Number.isFinite(value) && value > 0 ? value : 0);

/** What a request cost, in millionths of a US dollar, rounded up: tokens times dollars per million tokens. */
export function cost(price: Price, usage: Usage): number {
  const prompt = count(usage.prompt_tokens);
  const cached = Math.min(prompt, count(usage.prompt_tokens_details?.cached_tokens));
  const written = Math.min(prompt - cached, count(usage.prompt_tokens_details?.cache_write_tokens));
  return Math.ceil((prompt - cached - written) * price.input + cached * price.cachedInput + written * price.cacheWrite + count(usage.completion_tokens) * price.output);
}
