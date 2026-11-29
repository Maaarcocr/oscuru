// The models the assistant may use, and what they cost: Anthropic's prices, in US dollars per
// million tokens. Requests for any other model are refused, so nothing is used that is not priced
// here. The first model is the app's default.

export interface Model {
  id: string;
  name: string;
  /** Tokens a request can hold. */
  contextWindow: number;
  /** Tokens one answer can hold. */
  maxOutput: number;
  input: number;
  output: number;
  /** Reading what the prompt cache holds. Writing to it costs 1.25 times `input` for five minutes, twice for an hour. */
  cacheRead: number;
}

export const MODELS: Model[] = [
  { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", contextWindow: 1_000_000, maxOutput: 128_000, input: 2, output: 10, cacheRead: 0.1 },
  { id: "claude-opus-5-5", name: "Claude Opus 5.5", contextWindow: 1_000_000, maxOutput: 128_000, input: 4, output: 20, cacheRead: 0.2 },
];

/** The token counts Anthropic reports for a request. */
export interface Usage {
  input_tokens?: number;
  output_tokens?: number;
  cache_creation_input_tokens?: number;
  cache_read_input_tokens?: number;
  cache_creation?: { ephemeral_5m_input_tokens?: number; ephemeral_1h_input_tokens?: number };
}

const count = (value: unknown) => (typeof value === "number" && Number.isFinite(value) && value > 0 ? value : 0);

/** What a request cost, in millionths of a US dollar, rounded up: tokens times dollars per million tokens. */
export function cost(model: Model, usage: Usage): number {
  const written = count(usage.cache_creation_input_tokens);
  const forAnHour = Math.min(written, count(usage.cache_creation?.ephemeral_1h_input_tokens));
  const forFiveMinutes = written - forAnHour;
  return Math.ceil(
    count(usage.input_tokens) * model.input +
      forFiveMinutes * model.input * 1.25 +
      forAnHour * model.input * 2 +
      count(usage.cache_read_input_tokens) * model.cacheRead +
      count(usage.output_tokens) * model.output,
  );
}

/** The model list the app shows. */
export const publicModels = () =>
  MODELS.map((model) => ({
    id: model.id,
    name: model.name,
    context_window: model.contextWindow,
    max_output: model.maxOutput,
    price: { input: model.input, output: model.output },
  }));
