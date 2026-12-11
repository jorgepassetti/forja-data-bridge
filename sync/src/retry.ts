// Reintentos con espera exponencial para errores transitorios (red, 429, 5xx).

export class HttpError extends Error {
  constructor(
    public readonly status: number,
    public readonly body: string,
  ) {
    super(`HTTP ${status}: ${body.slice(0, 500)}`);
  }
}

const RETRYABLE_STATUS = new Set([408, 429, 500, 502, 503, 504]);

export function isRetryable(e: unknown): boolean {
  if (e instanceof HttpError) return RETRYABLE_STATUS.has(e.status);
  const err = e as any;
  // Errores de red de undici/fetch y timeouts.
  return (
    err?.name === 'TimeoutError' ||
    err?.name === 'AbortError' ||
    err?.message === 'fetch failed' ||
    ['ECONNRESET', 'ETIMEDOUT', 'ECONNREFUSED', 'EAI_AGAIN', 'ENOTFOUND', 'EPIPE'].includes(err?.code ?? err?.cause?.code)
  );
}

export async function withRetry<T>(
  fn: () => Promise<T>,
  { attempts = 4, baseMs = 1000, sleep = (ms: number) => new Promise((r) => setTimeout(r, ms)) } = {},
): Promise<T> {
  let last: unknown;
  for (let i = 0; i < attempts; i++) {
    try {
      return await fn();
    } catch (e) {
      last = e;
      if (i === attempts - 1 || !isRetryable(e)) break;
      await sleep(baseMs * 2 ** i + Math.floor(Math.random() * 250));
    }
  }
  throw last;
}
